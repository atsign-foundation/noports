import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client_cli/at_client_cli.dart'
    show AtSignLogger, StdErrLoggingHandler;
import 'package:noports_core/utils.dart';
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/npt.dart' as npt;
import 'package:sshnoports/src/services/clock.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:sshnoports/src/services/status_report.dart';
import 'package:sshnoports/src/services/tunnel_args.dart';

/// What `atsc services` was asked to do.
sealed class ServicesRequest {
  const ServicesRequest();
}

/// Print the usage.
final class ServicesHelp extends ServicesRequest {
  /// Creates the request.
  const ServicesHelp();
}

/// A request that reads the daemon's settings and the state directory.
sealed class ServicesRunRequest extends ServicesRequest {
  /// The daemon's settings file.
  final String config;

  /// The state directory.
  final String stateDir;

  const ServicesRunRequest({required this.config, required this.stateDir});
}

/// `atsc services apply`.
final class ApplyRequest extends ServicesRunRequest {
  /// The file to apply a configuration from; null to read the atServer.
  final String? file;

  /// Creates the request.
  const ApplyRequest({
    required super.config,
    required super.stateDir,
    this.file,
  });
}

/// `atsc services status`.
final class StatusRequest extends ServicesRunRequest {
  /// Creates the request.
  const StatusRequest({required super.config, required super.stateDir});
}

/// `atsc services tunnel <name>`.
final class TunnelRequest extends ServicesRunRequest {
  /// The tunnel's name.
  final String name;

  /// Creates the request.
  const TunnelRequest({
    required super.config,
    required super.stateDir,
    required this.name,
  });
}

/// The command line of `atsc services` was refused.
final class ServicesUsageException implements Exception {
  /// What is wrong with it.
  final String message;

  /// Creates the exception.
  const ServicesUsageException(this.message);

  @override
  String toString() => message;
}

const Map<String, String> _subcommands = {
  'apply': 'Starts and stops the daemon and tunnels to match the'
      " configuration on the endpoint's atServer, or in --file, and writes"
      ' the status.',
  'status': 'Prints the configuration in force and what each service is'
      ' doing, from the last run. Needs no network.',
  'tunnel': 'Runs the tunnel <name> of the configuration in force. Run only'
      ' by the npt@<name> systemd unit.',
};

ArgParser _commandParser({bool file = false}) {
  final ArgParser parser = ArgParser()
    ..addOption(
      'config',
      defaultsTo: defaultDaemonSettingsPath,
      help: "The daemon's settings file.",
    )
    ..addOption(
      'state-dir',
      defaultsTo: defaultStateDir,
      help: 'Where the saved configuration and the last status are kept.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Print this usage.');
  if (file) {
    parser.addOption(
      'file',
      help: 'apply only: apply the configuration in this file, for demos,'
          " instead of reading the endpoint's atServer.",
    );
  }
  return parser;
}

ArgParser _servicesParser() => ArgParser()
  ..addFlag('help', abbr: 'h', negatable: false, help: 'Print this usage.')
  ..addCommand('apply', _commandParser(file: true))
  ..addCommand('status', _commandParser())
  ..addCommand('tunnel', _commandParser());

/// The usage of `atsc services`, listing its subcommands.
String servicesUsage() {
  final StringBuffer out = StringBuffer()
    ..writeln('Usage: atsc services <subcommand> [options]')
    ..writeln()
    ..writeln("Runs the services an endpoint's configuration lists.")
    ..writeln()
    ..writeln('Subcommands:');
  for (final MapEntry(:key, :value) in _subcommands.entries) {
    out.writeln('  ${key == 'tunnel' ? 'tunnel <name>' : key}');
    out.writeln('      $value');
  }
  out
    ..writeln()
    ..writeln('Options of each subcommand:')
    ..writeln(_commandParser(file: true)
        .usage
        .split('\n')
        .map((line) => '  $line')
        .join('\n'));
  return out.toString();
}

/// Reads the command line of `atsc services`.
///
/// Throws [ServicesUsageException] when it is refused.
ServicesRequest parseServicesArgs(List<String> args) {
  final ArgResults results;
  try {
    results = _servicesParser().parse(args);
  } on FormatException catch (e) {
    throw ServicesUsageException(e.message);
  }
  final ArgResults? command = results.command;
  if (results['help'] == true || command?['help'] == true) {
    return const ServicesHelp();
  }
  if (command == null) {
    throw ServicesUsageException(
      results.rest.isEmpty
          ? 'Give a subcommand: ${_subcommands.keys.join(', ')}'
          : 'Unknown subcommand: ${results.rest.first}',
    );
  }
  final String config = command['config'];
  final String stateDir = command['state-dir'];
  switch (command.name) {
    case 'apply':
      _noRest(command);
      return ApplyRequest(
        config: config,
        stateDir: stateDir,
        file: command['file'],
      );
    case 'status':
      _noRest(command);
      return StatusRequest(config: config, stateDir: stateDir);
    default:
      if (command.rest.length != 1) {
        throw const ServicesUsageException(
          'tunnel takes exactly one argument: the name of the tunnel',
        );
      }
      return TunnelRequest(
        config: config,
        stateDir: stateDir,
        name: command.rest.single,
      );
  }
}

void _noRest(ArgResults command) {
  if (command.rest.isNotEmpty) {
    throw ServicesUsageException(
      '${command.name} takes no arguments; found ${command.rest.join(' ')}',
    );
  }
}

/// Runs `atsc services` with the command-line arguments [args].
Future<void> main(List<String> args) async {
  AtSignLogger.root_level = 'WARNING';
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();
  final ServicesRequest request;
  try {
    request = parseServicesArgs(args);
  } on ServicesUsageException catch (e) {
    stderr
      ..write(servicesUsage())
      ..writeln()
      ..writeln(e.message);
    exit(1);
  }
  switch (request) {
    case ServicesHelp():
      stdout.write(servicesUsage());
      exit(0);
    case ApplyRequest():
      exit(await _apply(request));
    case StatusRequest():
      stdout.write(await _status(request));
      exit(0);
    case TunnelRequest():
      await _tunnel(request);
  }
}

Future<int> _apply(ApplyRequest request) async {
  String? fileText;
  final String? file = request.file;
  if (file != null) {
    try {
      fileText = await File(file).readAsString();
    } on FileSystemException catch (e) {
      stderr.writeln('$file could not be read: ${e.osError?.message ?? e}');
      return 1;
    }
  }
  final StateDir state = FileStateDir(request.stateDir);
  final RecordStore records = AtServerRecordStore(
    storagePath: path.join(request.stateDir, 'storage'),
  );
  final ApplyResult result = await Reconciler(
    services: SystemctlServiceManager(),
    records: records,
    state: state,
    clock: const SystemClock(),
    settings: () => readDaemonSettings(request.config),
  ).apply(fileText: fileText);
  await records.close();
  final String? error = result.error;
  if (error != null) {
    stderr.writeln(error);
  } else {
    stdout.write(await _status(request));
  }
  return result.exitCode;
}

Future<String> _status(ServicesRunRequest request) async {
  final StateDir state = FileStateDir(request.stateDir);
  return describeServices(
    appliedText: await state.read(appliedFile),
    statusText: await state.read(statusFile),
  );
}

Future<void> _tunnel(TunnelRequest request) async {
  final List<String> args;
  try {
    args = tunnelNptArgs(
      appliedText: await FileStateDir(request.stateDir).read(appliedFile),
      settings: readDaemonSettings(request.config),
      name: request.name,
    );
  } on SettingsException catch (e) {
    stderr.writeln(e.message);
    exit(1);
  } on TunnelException catch (e) {
    stderr.writeln(e.message);
    exit(1);
  }
  binaryName = 'npt';
  await npt.main(args);
}
