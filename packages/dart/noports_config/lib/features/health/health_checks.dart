import 'dart:io';

import 'package:equatable/equatable.dart';
import 'package:noports_config/features/config/model/sshnpd_config_document.dart';
import 'package:noports_config/features/keys/keys_repository.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/privileged_runner.dart';
import 'package:noports_config/platform/install_hints.dart';
import 'package:noports_config/platform/service_manager.dart';
import 'package:noports_core/sshnpd.dart';

enum CheckLevel { pass, warn, fail }

/// Where a failed check can send the user to put things right.
enum HealthFix { none, configuration, keys }

class HealthResult extends Equatable {
  const HealthResult(
    this.title,
    this.level,
    this.message, {
    this.fix = HealthFix.none,
  });
  final String title;
  final CheckLevel level;
  final String message;
  final HealthFix fix;

  @override
  List<Object?> get props => [title, level, message, fix];
}

/// One diagnostic. Add a class here and register it in [HealthChecks.all]
/// to extend the Diagnostics tab.
abstract class HealthCheck {
  String get title;
  Future<HealthResult> run(HealthContext ctx);

  HealthResult pass(String m) => HealthResult(title, CheckLevel.pass, m);
  HealthResult warn(String m, {HealthFix fix = HealthFix.none}) =>
      HealthResult(title, CheckLevel.warn, m, fix: fix);
  HealthResult fail(String m, {HealthFix fix = HealthFix.none}) =>
      HealthResult(title, CheckLevel.fail, m, fix: fix);

  /// Appended to problems the user fixes by editing the configuration.
  static const String fixOnConfigTab =
      'Correct this on the Configuration tab, then use "Save and restart" '
      'so the daemon picks up the change.';
}

class HealthContext {
  HealthContext({
    required this.doc,
    required this.paths,
    required this.services,
    required this.keys,
    required this.configExists,
    this.configUnreadable = false,
  });
  final SshnpdConfigDocument? doc;
  final bool configExists;

  /// The file is there but this user's account cannot open it.
  final bool configUnreadable;
  final DaemonPaths paths;
  final ServiceManager services;
  final KeysRepository keys;
}

class ConfigFileCheck extends HealthCheck {
  @override
  String get title => 'Configuration file';

  static const String _resave =
      'Use "Save and restart" on the Configuration tab: saving sets the '
      'file to mode 640 with the group of the account the daemon runs as.';

  /// " (root:root, mode 640)", or nothing where stat cannot say.
  static String _owner(String path) {
    try {
      final r = Process.runSync('stat', ['-c', '%U:%G, mode %a', path]);
      final out = r.stdout.toString().trim();
      return r.exitCode == 0 && out.isNotEmpty ? ' ($out)' : '';
    } catch (_) {
      return '';
    }
  }

  @override
  Future<HealthResult> run(HealthContext ctx) async {
    final path = ctx.paths.configFile.path;
    if (!ctx.configExists) {
      return fail(
        '$path does not exist. Save the configuration to create it.',
        fix: HealthFix.configuration,
      );
    }
    if (ctx.configUnreadable) {
      return fail(
        'Your account cannot read $path${_owner(path)}. $_resave',
        fix: HealthFix.configuration,
      );
    }
    if (ctx.doc == null) {
      return fail(
        '$path could not be parsed as YAML. ${HealthCheck.fixOnConfigTab}',
        fix: HealthFix.configuration,
      );
    }
    // A file this user can open is no use if the daemon's account cannot.
    final uid = ctx.paths.serviceUid;
    if (uid != null &&
        DaemonPaths.accountCanRead(ctx.paths.configFile, uid) == false) {
      return fail(
        'The daemon runs as uid $uid and cannot read $path'
        '${_owner(path)}. $_resave',
        fix: HealthFix.configuration,
      );
    }
    final problems = ctx.doc!.validate();
    if (problems.isNotEmpty) {
      return fail(
        '${problems.map((p) => p.message).join('\n')}\n'
        '${HealthCheck.fixOnConfigTab}',
        fix: HealthFix.configuration,
      );
    }
    return pass('Found and valid at $path');
  }
}

class KeysFileCheck extends HealthCheck {
  @override
  String get title => 'Device atsign keys';
  @override
  Future<HealthResult> run(HealthContext ctx) async {
    final doc = ctx.doc;
    if (doc == null || doc.atsign == null) {
      return fail(
        'No device atsign configured. ${HealthCheck.fixOnConfigTab}',
        fix: HealthFix.configuration,
      );
    }
    final file = ctx.keys.resolve(doc.atsign, doc.keysFile);
    if (file == null) {
      return fail('Could not work out where the keys file should be.');
    }
    if (!file.existsSync()) {
      final serviceHome = ctx.paths.serviceHomeDir?.path;
      final hint = doc.keysFile == null
          ? ' No keys path is set, so the daemon looks in its own account\'s '
                '~/.atsign/keys${serviceHome == null ? '' : ' ($serviceHome)'}. '
                'Set the keys path explicitly (enrolling on the Keys tab does this).'
          : '';
      return fail('${file.path} not found.$hint', fix: HealthFix.keys);
    }
    // With no keys path in the config, the daemon looks in its own
    // account's ~/.atsign/keys; where that account's home is not this
    // user's (Windows, whose service runs as LocalSystem), a file here is
    // one the daemon never sees, however healthy it looks to this check.
    final serviceHome = ctx.paths.serviceHomeDir;
    if (doc.keysFile == null &&
        serviceHome != null &&
        serviceHome.path != ctx.paths.userHomeDir.path &&
        file.path == ctx.paths.keysFileFor(doc.atsign!).path) {
      // "Save and the app fills the path in" is only the remedy when the
      // daemon's account could then read the file (LocalSystem, uid null,
      // reads everything; a Linux unit on another account may not). Where
      // it could not, the daemon keeps to its own ~/.atsign/keys, which
      // may hold perfectly good keys this user cannot see: a working
      // daemon must not be failed over them.
      final uid = ctx.paths.serviceUid;
      if (uid == null || KeysRepository.readableBy(file, uid) == true) {
        return fail(
          '${file.path} exists, but the config names no keys path, so the '
          'daemon looks in ${serviceHome.path}'
          '${Platform.pathSeparator}.atsign and will not find it. '
          'Save the configuration: the app fills the keys path in.',
          fix: HealthFix.configuration,
        );
      }
      final sep = Platform.pathSeparator;
      final name = file.path.split(sep).last;
      final own = File('${serviceHome.path}$sep.atsign${sep}keys$sep$name');
      if (own.existsSync()) {
        return pass(
          'Keys for ${doc.atsign} at ${own.path} '
          "(the daemon's own account).",
        );
      }
      return warn(
        'The config names no keys path, so the daemon looks in '
        '${serviceHome.path}$sep.atsign${sep}keys, which this account '
        'cannot check. ${file.path} is not named in the config because '
        "the daemon's account (uid $uid) cannot read it; to use it, make "
        'it readable to that account and save again, or enroll as that '
        'account.',
      );
    }
    final passPhrase = doc.getOption(SshnpdOption.passPhrase)?.toString();
    final seen = await KeysRepository.inspect(file, passPhrase: passPhrase);
    switch (seen.status) {
      case KeysFileStatus.invalid:
        return fail(
          '${file.path} is not an .atKeys file at_auth can read.',
          fix: HealthFix.keys,
        );
      case KeysFileStatus.passphraseNeeded:
        return fail(
          '${file.path} is passphrase protected but no passphrase is set. '
          '${HealthCheck.fixOnConfigTab}',
          fix: HealthFix.configuration,
        );
      case KeysFileStatus.wrongPassphrase:
        return fail(
          '${file.path} could not be decrypted with the configured '
          'passphrase. ${HealthCheck.fixOnConfigTab}',
          fix: HealthFix.configuration,
        );
      case KeysFileStatus.absent:
      case KeysFileStatus.readable:
        break;
    }
    if (seen.atsign != null && seen.atsign != doc.atsign) {
      return warn(
        '${file.path} belongs to ${seen.atsign} but the device atsign is ${doc.atsign}.',
      );
    }
    // The daemon may run as another account (the Linux package's unit runs
    // as uid 1000): a file this user can open is no use if that account
    // cannot.
    final uid = ctx.paths.serviceUid;
    if (uid != null && KeysRepository.readableBy(file, uid) == false) {
      return fail(
        '${file.path} is owned by uid ${KeysRepository.ownerUid(file)} with '
        'a private mode, but the daemon runs as uid $uid and cannot read '
        'it. Enroll or import the keys as that user, or move the file into '
        'that account\'s ~/.atsign/keys.',
        fix: HealthFix.keys,
      );
    }
    // A snackbar at enrollment is the only other trace of a keyfile left
    // open; this check is where somebody looks later. Only the world bits
    // (0o007): a group bit can be the very channel a daemon on another
    // account reads through, and Windows ACLs are not readable through
    // File.statSync.
    if (!Platform.isWindows && file.statSync().mode & 0x7 != 0) {
      return warn(
        'Keys for ${doc.atsign} at ${file.path}, but the file is readable '
        'by every account on this machine. Tighten it: chmod o-rwx on the '
        'file.',
      );
    }
    return pass('Keys for ${doc.atsign} at ${file.path}');
  }
}

class AccessCheck extends HealthCheck {
  @override
  String get title => 'Access control';
  @override
  Future<HealthResult> run(HealthContext ctx) async {
    final doc = ctx.doc;
    if (doc == null) return fail('No configuration.');
    if (doc.managers.isEmpty && doc.policyManager == null) {
      return fail(
        'No manager atsigns and no policy atsign. Nobody can connect. '
        '${HealthCheck.fixOnConfigTab}',
        fix: HealthFix.configuration,
      );
    }
    final parts = <String>[];
    if (doc.managers.isNotEmpty) {
      parts.add('managers ${doc.managers.join(', ')}');
    }
    if (doc.policyManager != null) parts.add('policy ${doc.policyManager}');
    return pass(parts.join('; '));
  }
}

class BinaryCheck extends HealthCheck {
  @override
  String get title => 'sshnpd binary';
  @override
  Future<HealthResult> run(HealthContext ctx) async {
    final bin = ctx.paths.sshnpdBinary;
    if (!bin.existsSync()) {
      return fail('${bin.path} not found. ${InstallHints.installNoPorts}');
    }
    try {
      final r = await Process.run(bin.path, ['--version']);
      final v = (r.stdout.toString() + r.stderr.toString())
          .trim()
          .split('\n')
          .first;
      return pass('${bin.path} ($v)');
    } catch (e) {
      return warn('${bin.path} exists but could not be run: $e');
    }
  }
}

class RootServerCheck extends HealthCheck {
  @override
  String get title => 'atDirectory reachable';
  @override
  Future<HealthResult> run(HealthContext ctx) async {
    var root = ctx.doc?.rootDomain ?? 'root.atsign.org';
    var port = 64;
    if (root.startsWith('proxy:')) root = root.substring(6);
    final i = root.lastIndexOf(':');
    if (i > 0) {
      port = int.tryParse(root.substring(i + 1)) ?? port;
      root = root.substring(0, i);
    }
    try {
      final s = await Socket.connect(
        root,
        port,
        timeout: const Duration(seconds: 5),
      );
      s.destroy();
      return pass('$root:$port');
    } catch (e) {
      return fail(
        'Could not connect to $root:$port. Check network and firewall. ($e)',
      );
    }
  }
}

class ServiceCheck extends HealthCheck {
  @override
  String get title => 'Daemon service';
  @override
  Future<HealthResult> run(HealthContext ctx) async {
    final s = await ctx.services.status();
    switch (s.state) {
      case ServiceState.notInstalled:
        return fail(
          'Service ${ctx.services.serviceName} is not installed. '
          '${InstallHints.installService}',
        );
      case ServiceState.running:
        return pass(
          'Running${s.pid != null ? ' (pid ${s.pid})' : ''}, start mode ${s.startType ?? 'unknown'}',
        );
      case ServiceState.stopped:
        final exit = s.exitCode != null ? ' Last exit code ${s.exitCode}.' : '';
        return warn('Installed but not running.$exit');
      default:
        return warn('State: ${s.state.name}');
    }
  }
}

/// Windows runs this app elevated. When a standard user launches it and an
/// administrator types their own password at the UAC prompt, the process
/// runs as that administrator: keys enrolled here land in the
/// administrator's profile, not the signed-in user's.
class ElevatedUserCheck extends HealthCheck {
  ElevatedUserCheck({this.consoleUser});

  /// `DOMAIN\user` signed in at the console; looked up when null.
  final Future<String?> Function()? consoleUser;

  @override
  String get title => 'Signed-in user';

  static Future<String?> _lookupConsoleUser() async {
    final r = await Process.run(
      windowsSystemExe(r'WindowsPowerShell\v1.0\powershell.exe'),
      [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '(Get-CimInstance Win32_ComputerSystem).UserName',
      ],
    );
    final out = r.stdout.toString().trim();
    return r.exitCode == 0 && out.isNotEmpty ? out : null;
  }

  @override
  Future<HealthResult> run(HealthContext ctx) async {
    final env = Platform.environment;
    final me = env['USERNAME'];
    if (me == null || me.isEmpty) return pass('Not applicable.');
    final console = await (consoleUser ?? _lookupConsoleUser)();
    if (console == null) return pass('Running as $me.');
    final consoleName = console.split('\\').last;
    if (consoleName.toLowerCase() == me.toLowerCase()) {
      return pass('Running as $me, the signed-in user.');
    }
    return fail(
      'This app is running as $me, but $consoleName is signed in. Someone '
      'else\'s administrator credentials were used at the elevation '
      'prompt, so keys enrolled here would be stored in $me\'s profile and '
      'the daemon configured for the wrong account. Sign in as an '
      'administrator and run the app from that account, or make '
      '$consoleName an administrator.',
      fix: HealthFix.keys,
    );
  }
}

class HealthChecks {
  HealthChecks._();
  static List<HealthCheck> all() => [
    if (Platform.isWindows) ElevatedUserCheck(),
    ConfigFileCheck(),
    KeysFileCheck(),
    AccessCheck(),
    BinaryCheck(),
    RootServerCheck(),
    ServiceCheck(),
  ];
}
