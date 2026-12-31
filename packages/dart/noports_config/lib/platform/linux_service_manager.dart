import 'dart:io';

import 'package:noports_config/platform/privileged_runner.dart';
import 'package:noports_config/platform/service_manager.dart';

/// A POSIX account: numeric uid and the name systemd's `User=` wants.
typedef PosixUser = ({int uid, String name, String group});

/// systemd control for the sshnpd unit installed by universal.sh or the
/// deb/rpm packages.
class LinuxServiceManager extends ServiceManager {
  LinuxServiceManager({
    this.serviceName = 'sshnpd',
    PrivilegedRunner? runner,
    String? dropInDir,
    PosixUser? appUser,
    int? Function()? unitUid,
  }) : _runner = runner,
       _dropInDir = dropInDir,
       _appUser = appUser,
       _unitUid = unitUid;

  @override
  final String serviceName;
  final PrivilegedRunner? _runner;
  final String? _dropInDir;
  final PosixUser? _appUser;
  final int? Function()? _unitUid;
  PrivilegedRunner get runner => _runner ?? PrivilegedRunner.instance;

  /// Where `systemctl edit sshnpd` keeps its override, and where the
  /// noports package ships `override.conf` with `User=1000`.
  String get dropInDir =>
      _dropInDir ?? '/etc/systemd/system/$serviceName.service.d';

  /// The person using this app, seeing through sudo.
  PosixUser get appUser => _appUser ?? currentUser();

  /// The uid the unit runs as now: null when systemd cannot be asked.
  int? unitUid() => _unitUid != null ? _unitUid() : _unitUidOf(serviceName);

  @override
  String get logSourceDescription => 'journalctl -u $serviceName';

  @override
  Future<ServiceStatus> status() async {
    final result = await Process.run('systemctl', [
      'show',
      serviceName,
      '-p',
      'LoadState,ActiveState,SubState,MainPID,ExecMainStatus,UnitFileState',
    ]);
    final props = <String, String>{};
    for (final line in result.stdout.toString().split('\n')) {
      final i = line.indexOf('=');
      if (i > 0) props[line.substring(0, i)] = line.substring(i + 1).trim();
    }
    if (result.exitCode != 0 || props['LoadState'] == 'not-found') {
      return const ServiceStatus.notInstalled();
    }
    final active = props['ActiveState'];
    final state = switch (active) {
      'active' => ServiceState.running,
      'activating' || 'reloading' => ServiceState.starting,
      'deactivating' => ServiceState.stopping,
      'inactive' || 'failed' => ServiceState.stopped,
      _ => ServiceState.unknown,
    };
    final pid = int.tryParse(props['MainPID'] ?? '');
    final exit = int.tryParse(props['ExecMainStatus'] ?? '');
    return ServiceStatus(
      state: state,
      startType: props['UnitFileState'],
      pid: pid == 0 ? null : pid,
      exitCode: exit == 0 ? null : exit,
      detail: '$active (${props['SubState']})',
    );
  }

  @override
  Future<void> start({bool adoptUser = false}) async {
    await runner.runShell(
      _withAdoption('systemctl start $serviceName', adoptUser),
    );
    final s = await waitFor((s) => !s.isTransitioning);
    if (!s.isRunning) {
      throw ServiceException(
        'Unit did not become active (${s.detail}). Check the log below.',
      );
    }
  }

  @override
  Future<void> stop() async {
    await runner.runShell('systemctl stop $serviceName');
    await waitFor((s) => s.state == ServiceState.stopped);
  }

  @override
  Future<void> restart({bool adoptUser = false}) async {
    await runner.runShell(privilegedRestartScript(adoptUser: adoptUser));
    final s = await waitFor((s) => !s.isTransitioning);
    if (!s.isRunning) {
      throw ServiceException(
        'Unit did not come back up (${s.detail}). Check the log below.',
      );
    }
  }

  /// `systemctl restart` starts a stopped unit too, so one line covers
  /// both the first start and later restarts. With `adoptUser: true` (the
  /// user's own answer, see [ServiceManager.adoptedUser]) the same call
  /// first makes a unit that runs as another account run as this user.
  @override
  String privilegedRestartScript({bool adoptUser = false}) =>
      _withAdoption('systemctl restart $serviceName', adoptUser);

  /// The daemon runs as its unit's `User=`, and that account is the one
  /// whose `~/.atsign/keys` it reads and whose `~/.ssh/authorized_keys` it
  /// adds session keys to, so for keys enrolled here it has to be this
  /// user. The noports package ships `User=1000` as a placeholder;
  /// universal.sh replaces it with the user who ran the install, and the
  /// app offers the same switch — but only offers: the unit may belong to
  /// another account on purpose, so the UI asks and passes the answer as
  /// `adoptUser`. Null when the unit already runs as this user or systemd
  /// cannot be asked.
  @override
  String? get adoptedUser {
    final unit = unitUid();
    if (unit == null || unit == appUser.uid) return null;
    return appUser.name;
  }

  /// The script the noports deb and rpm ship to name the account sshnpd,
  /// the npt tunnels and atsc run as: it also rewrites their drop-ins, the
  /// polkit rule and the state directory's owner, which editing one
  /// override.conf would leave behind.
  static const setServicesUserScript = '/usr/lib/noports/set-services-user.sh';

  /// Shell that makes the daemon run as [appUser]: the package's
  /// [setServicesUserScript] where a 6.x install shipped it, else setting
  /// `User=` in `override.conf` under [dropInDir] by hand (editing an
  /// existing `User=` line in place, as universal.sh does, or adding one).
  /// Empty when there is nothing to change.
  String adoptUserScript() {
    if (adoptedUser == null) return '';
    final dir = PrivilegedRunner.q(dropInDir);
    final file = PrivilegedRunner.q('$dropInDir/override.conf');
    // The uid, never the name: every systemd version accepts a uid in
    // User= (a dotted name is refused before v245), and a number carries
    // no ambiguity (an account NAMED "1000" is not uid 1000). The
    // package's script does the same; only its polkit rule takes the name.
    final user = '${appUser.uid}';
    // By-hand edit of the unit's override.conf. No `sed -i`: GNU and BSD
    // differ, and writing through `cat >` keeps the file's owner and mode.
    final byHand =
        'mkdir -p $dir && '
        "if [ -f $file ] && grep -q '^User=' $file; then "
        'tmp=\$(mktemp) && '
        "sed 's/^User=.*/User=$user/' $file > \"\$tmp\" && "
        'cat "\$tmp" > $file && rm -f "\$tmp"; else '
        "printf '[Service]\\nUser=%s\\n' '$user' >> $file; fi";
    // The script works on the real /etc paths only, and insists on an
    // override.conf with a User= line, as the package installs it; the
    // by-hand branch covers a test directory and everything else.
    if (_dropInDir != null) return byHand;
    // The script refuses a name its polkit rule cannot carry; the by-hand
    // uid edit still adopts the account then (without the rule, as before
    // the script existed).
    if (!ruleSafeName(appUser.name)) return byHand;
    final script = PrivilegedRunner.q(setServicesUserScript);
    // The script takes the NAME and resolves the uid itself: `id` reads a
    // numeric argument as a name first, so handing it the uid would pick
    // the wrong account exactly when one is named like a number.
    final scriptArg = PrivilegedRunner.q(appUser.name);
    // `|| byHand`: an installed script can be older than this app and
    // refuse a name the new rules accept (dots, capitals); it changes no
    // file before refusing, so the by-hand uid edit still adopts then.
    return "if [ -x $script ] && [ -f $file ] && grep -q '^User=' $file; "
        'then $script $scriptArg || { $byHand; }; else $byHand; fi';
  }

  String _withAdoption(String command, bool adoptUser) {
    if (!adoptUser) return command;
    final adopt = adoptUserScript();
    if (adopt.isEmpty) return command;
    return '$adopt && systemctl daemon-reload && $command';
  }

  /// Whether set-services-user.sh will take [name] (its polkit rule
  /// carries the name through sed inside double quotes, so whitespace,
  /// quotes, slashes, `&` and `\` are out; dots, capitals and digits are
  /// fine). Kept in step with the script's own check. Visible for tests.
  static bool ruleSafeName(String name) =>
      RegExp(r'^[a-zA-Z0-9_.][a-zA-Z0-9_.-]{0,31}\$?$').hasMatch(name);

  /// The account running this process, or the one behind sudo.
  static PosixUser currentUser() {
    final env = Platform.environment;
    final sudo = env['SUDO_USER'];
    if (sudo != null && sudo.isNotEmpty && sudo != 'root') {
      final uid = int.tryParse(env['SUDO_UID'] ?? '') ?? _uidOf(sudo);
      if (uid != null) {
        return (uid: uid, name: sudo, group: _out('id', ['-gn', sudo]) ?? sudo);
      }
    }
    final name = _out('id', ['-un']) ?? env['USER'] ?? 'root';
    final uid = int.tryParse(_out('id', ['-u']) ?? '') ?? 0;
    final group = _out('id', ['-gn']) ?? (uid == 0 ? 'root' : name);
    return (uid: uid, name: name, group: group);
  }

  /// The account the unit runs as now, to name it when asking the user
  /// whether to change it: null when systemd cannot be asked.
  @override
  String? get serviceAccountName {
    final uid = unitUid();
    if (uid == null) return null;
    if (uid == 0) return 'root';
    if (uid == appUser.uid) return appUser.name;
    final line = _out('getent', ['passwd', '$uid']);
    final name = line?.split(':').first;
    return name == null || name.isEmpty ? 'uid $uid' : name;
  }

  /// The primary group of the account the [unit] runs as, which is the
  /// group the config file must be readable through: null when there is
  /// no unit to ask or the account has no passwd entry.
  static String? unitGroup(String unit) {
    final uid = _unitUidOf(unit);
    if (uid == null) return null;
    return _out('id', ['-gn', '$uid']);
  }

  /// The unit's `User=` as a uid: root when unset, null when systemctl is
  /// not there to ask or the unit is not installed (nothing to adopt).
  static int? _unitUidOf(String unit) {
    final out = _out('systemctl', ['show', unit, '-p', 'LoadState,User']);
    if (out == null || out.contains('LoadState=not-found')) return null;
    final user =
        RegExp(
          r'^User=(.*)$',
          multiLine: true,
        ).firstMatch(out)?.group(1)?.trim() ??
        '';
    if (user.isEmpty || user == 'root') return 0;
    return int.tryParse(user) ?? _uidOf(user);
  }

  static int? _uidOf(String name) {
    final line = _out('getent', ['passwd', name]);
    final parts = line?.split(':');
    return parts != null && parts.length > 2 ? int.tryParse(parts[2]) : null;
  }

  static String? _out(String exe, List<String> args) {
    try {
      final r = Process.runSync(exe, args);
      if (r.exitCode != 0) return null;
      return r.stdout.toString().trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String> recentLogs({int lines = 200}) async {
    final result = await Process.run('journalctl', [
      '-u',
      serviceName,
      '-n',
      '$lines',
      '--no-pager',
      '-o',
      'short-iso',
    ]);
    final out = result.stdout.toString().trim();
    if (result.exitCode != 0) {
      final err = result.stderr.toString().trim();
      return 'Could not read the journal${err.isEmpty ? '' : ': $err'}.\n'
          'Add yourself to the systemd-journal group, or run: journalctl -u $serviceName';
    }
    return out.isEmpty ? 'No journal entries for $serviceName.' : out;
  }

  @override
  Future<bool> isElevated() => runner.isAvailable();
}
