import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:at_client_cli/at_client_cli.dart'
    show AtSignLogger, StdErrLoggingHandler;
import 'package:noports_core/utils.dart';
import 'package:noports_services/noports_services.dart';
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/npt.dart' as npt;
import 'package:sshnoports/src/commands/sshnpd.dart'
    show configurationExitStatus;
import 'package:sshnoports/src/services/clock.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/install_note.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:sshnoports/src/services/status_report.dart';
import 'package:sshnoports/src/services/tunnel_args.dart';
import 'package:sshnoports/src/version.dart' as binaries;

/// What `atsc services` works on: the daemon's settings file, the state
/// directory, systemd and the atServer. Only a test replaces them.
final class ServicesHost {
  /// The daemon's settings file.
  final String settingsPath;

  /// The state directory.
  final String stateDir;

  /// The endpoint's systemd units.
  final ServiceManager services;

  /// The time, and the waits of a run.
  final Clock clock;

  /// The record store whose client keeps its files in the given directory.
  final RecordStore Function(String storagePath) records;

  /// Where the output goes.
  final StringSink out;

  /// Where errors go.
  final StringSink err;

  /// Runs npt with the given arguments.
  final Future<void> Function(List<String> args) npt;

  /// Whether this process runs as root, or null when it cannot tell.
  final bool? Function() root;

  /// The version of the NoPorts package this program belongs to.
  final String packageVersion;

  /// When the NoPorts package was last installed, or null when not known.
  final DateTime? Function() installedAt;

  /// Gives a future that completes when the process is asked to stop.
  final Future<void> Function() stopAsked;

  /// Creates a host.
  ServicesHost({
    this.settingsPath = defaultDaemonSettingsPath,
    this.stateDir = defaultStateDir,
    this.services = const SystemctlServiceManager(),
    this.clock = const SystemClock(),
    this.records = _atServerRecords,
    this.npt = _npt,
    this.root = runningAsRoot,
    this.packageVersion = binaries.packageVersion,
    this.installedAt = readInstallTime,
    this.stopAsked = askedToStop,
    StringSink? out,
    StringSink? err,
  })  : out = out ?? stdout,
        err = err ?? stderr;
}

/// Completes at the first SIGTERM or SIGINT the process gets from this call on.
/// That one does not end the process; the same signal sent again does.
Future<void> askedToStop() => Future.any([
      for (final ProcessSignal signal in [
        ProcessSignal.sigterm,
        ProcessSignal.sigint,
      ])
        signal.watch().first,
    ]);

RecordStore _atServerRecords(String storagePath) =>
    AtServerRecordStore(storagePath: storagePath);

Future<void> _npt(List<String> args) {
  binaryName = 'npt';
  return npt.main(args);
}

/// Runs `atsc services` with [args] on [host], and answers the exit code.
Future<int> runServices(List<String> args, ServicesHost host) async {
  try {
    return await _Runner(host).run(args) ?? 0;
  } on UsageException catch (e) {
    host.err
      ..writeln(e.message)
      ..writeln()
      ..writeln(e.usage);
    return 1;
  }
}

/// Runs `atsc services` with the command-line arguments [args].
Future<void> main(List<String> args) async {
  AtSignLogger.root_level = 'WARNING';
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();
  exit(await runServices(args, ServicesHost()));
}

final class _Runner extends CommandRunner<int> {
  final ServicesHost host;

  _Runner(this.host)
      : super(
          'atsc services',
          "Runs the services an endpoint's configuration lists.",
        ) {
    addCommand(_Apply(host));
    addCommand(_Records(host));
    addCommand(_Status(host));
    addCommand(_Tunnel(host));
  }

  @override
  String get usageFooter =>
      '\nExit codes: 0 when the command did its job, whatever state the'
      ' services are in (the status says that); 1 when it could not run,'
      ' such as when apply cannot use the settings file;'
      ' $configurationExitStatus when tunnel cannot use it or has no tunnel to'
      ' run.';

  @override
  void printUsage() => host.out.writeln(usage);
}

abstract class _ServicesCommand extends Command<int> {
  final ServicesHost host;

  _ServicesCommand(this.host);

  @override
  void printUsage() => host.out.writeln(usage);

  /// The arguments after the options, refused unless there are [count].
  List<String> rest(int count) {
    final List<String> rest = argResults!.rest;
    if (rest.length != count) {
      usageException('$name takes $count argument${count == 1 ? '' : 's'},'
          ' found ${rest.length}');
    }
    return rest;
  }

  /// What `status` prints. A user other than the state directory's owner
  /// can read only the status, so the saved configuration is optional. When
  /// the settings file cannot be used, says why on [ServicesHost.err].
  Future<String> describe() async {
    final StateDir state = FileStateDir(host.stateDir);
    String? applied;
    try {
      applied = await state.read(appliedFile);
    } on FileSystemException {
      applied = null;
    }
    DaemonSettings? settings;
    try {
      settings = readDaemonSettings(host.settingsPath);
    } on SettingsException catch (e) {
      host.err.writeln(e.message);
    }
    return describeServices(
      appliedText: applied,
      statusText: await state.read(statusFile),
      settings: settings,
    );
  }
}

final class _Apply extends _ServicesCommand {
  _Apply(super.host);

  @override
  final String name = 'apply';

  @override
  final String description = 'Starts and stops the daemon and the tunnels to'
      " match the configuration the endpoint's config Atsign shares with it,"
      ' and shares the status with the config Atsign when it has changed, or'
      ' when the last one shared is four hours old. A run then sends the config'
      ' Atsign a heartbeat. A run exits 1 at the first of its own files it'
      ' cannot write, so it may already have shared its status or sent its'
      ' heartbeat. A run goes on doing all of this as things change, until ten'
      ' minutes after its start or until the settings file changes, unless the'
      ' settings file says "stay: false" under "services:". Run it as the user'
      ' sshnpd runs as.';

  @override
  Future<int> run() async {
    rest(0);
    final String? problem =
        await prepareStateDir(host.stateDir, root: host.root());
    if (problem != null) {
      host.err.writeln(problem);
      return 1;
    }
    final RecordStore records =
        host.records(path.join(host.stateDir, storageDir));
    try {
      final String? error = await Reconciler(
        services: host.services,
        records: records,
        state: FileStateDir(host.stateDir),
        clock: host.clock,
        settings: () => readDaemonSettings(host.settingsPath),
        settingsBytes: () => readSettingsBytes(host.settingsPath),
        packageVersion: host.packageVersion,
        installedAt: host.installedAt,
        stopAsked: host.stopAsked,
      ).apply();
      if (error != null) {
        host.err.writeln(error);
        return 1;
      }
      host.out.write(await describe());
      return 0;
    } on FileSystemException catch (e) {
      host.err.writeln('${e.path ?? host.stateDir}: ${e.osError ?? e}');
      return 1;
    } catch (e) {
      host.err.writeln('$name failed: $e');
      return 1;
    }
  }
}

final class _Records extends _ServicesCommand {
  _Records(super.host);

  @override
  final String name = 'records';

  @override
  final String description = 'Prints one line, "<role> <key>", for each record'
      ' this NoPorts reads or writes, with <device>, <atsign> and <config>'
      ' (the config Atsign) left as placeholders; it reads no settings and'
      ' needs no network. A role word is stable and lines may be added, so a'
      ' script should match each line it depends on exactly.';

  @override
  Future<int> run() async {
    rest(0);
    for (final String line in recordLines()) {
      host.out.writeln(line);
    }
    return 0;
  }
}

final class _Status extends _ServicesCommand {
  _Status(super.host);

  @override
  final String name = 'status';

  @override
  final String description = 'Prints the configuration in force and what'
      ' each service was doing at the last run. Needs no network.';

  @override
  Future<int> run() async {
    rest(0);
    try {
      host.out.write(await describe());
      return 0;
    } on FileSystemException catch (e) {
      host.err.writeln('${e.path ?? host.stateDir} could not be read'
          ' (${e.osError ?? e})');
      return 1;
    }
  }
}

final class _Tunnel extends _ServicesCommand {
  _Tunnel(super.host);

  @override
  final String name = 'tunnel';

  @override
  final String invocation = 'atsc services tunnel <name>';

  @override
  final String description = 'Runs the tunnel <name> of the configuration in'
      ' force. Run only by the npt@<name> systemd unit.';

  @override
  Future<int> run() async {
    final String tunnel = rest(1).single;
    final String? problem =
        await prepareStateDir(host.stateDir, root: host.root());
    if (problem != null) {
      host.err.writeln(problem);
      return 1;
    }
    final StateDir state = FileStateDir(host.stateDir);
    final List<String> args;
    final String? passPhrase;
    try {
      final DaemonSettings settings = readDaemonSettings(host.settingsPath);
      passPhrase = settings.passPhrase;
      args = tunnelNptArgs(
        appliedText: await state.read(appliedFile),
        settings: settings,
        name: tunnel,
      );
      await state.write(startedFile(tunnel), jsonEncode(args));
    } on SettingsException catch (e) {
      host.err.writeln(e.message);
      return configurationExitStatus;
    } on FileSystemException catch (e) {
      host.err.writeln('${e.path ?? host.stateDir}: ${e.osError ?? e}');
      return 1;
    } catch (e) {
      host.err.writeln('$name failed: $e');
      return 1;
    }
    await host.npt([
      ...args,
      if (passPhrase != null) '--passPhrase=$passPhrase',
    ]);
    return 0;
  }
}
