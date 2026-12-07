// dart core packages
import 'dart:async';
import 'dart:io';

// other packages
import 'package:args/args.dart';

// atPlatform packages
import 'package:at_client_cli/at_client_cli.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';

// local packages
import 'package:sshnoports/src/create_at_client_cli.dart' show cliParticulars;
import 'package:sshnoports/src/print_version.dart';

const String _description =
    'NoPorts session events listener: listens for NoPorts session events'
    ' and writes them to stdout as JSON.';

/// Minimal implementation of a NoPorts session events listener.
///
/// Listens for NoPorts session events, writes to stdout
Future<void> main(List<String> args) async {
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();

  ArgParser parser = CLIBase.createArgsParser(namespace: DefaultArgs.namespace);
  parser.addFlag('version', negatable: false, help: 'Print version');
  parser.addFlag('debug', help: 'maximum debug verbosity ');
  parser.addOption('logging-atsigns',
      abbr: 'A',
      help: 'Comma-separated list of atSigns with whom to share logging config',
      mandatory: true);
  PostQuantumOptions.addTo(parser);

  void printUsage({Object? error}) {
    stderr.write(
        formatCliHelp(description: _description, optionsUsage: parser.usage));
    if (error != null) {
      stderr.writeln('\n$error');
    }
  }

  void exitProgram({int exitCode = 0}) {
    // deleteStorage();
    exit(exitCode);
  }

  // After parsing, this gets set to whatever the command-line specifies
  bool verboseLogging = false;
  bool debugLogging = false;

  await runZonedGuarded(() async {
    try {
      // Parse Args
      ArgResults parsedArgs = parser.parse(args);

      if (parsedArgs['help'] == true) {
        stdout.write(formatCliHelp(
            description: _description, optionsUsage: parser.usage));
        exit(0);
      }

      if (parsedArgs['version'] == true) {
        printVersion();
        exit(0);
      }

      verboseLogging = parsedArgs['verbose'];
      debugLogging = parsedArgs['debug'];
      final postQuantum = PostQuantumOptions.fromArgResults(parsedArgs);

      if (debugLogging) {
        AtSignLogger.root_level = 'FINEST';
      } else if (verboseLogging) {
        AtSignLogger.root_level = 'INFO';
      } else {
        AtSignLogger.root_level = 'SHOUT';
      }

      ProcessSignal.sigint.watch().listen((signal) {
        exitProgram(exitCode: 1);
      });
      if (!Platform.isWindows) {
        ProcessSignal.sigterm.watch().listen((signal) {
          exitProgram(exitCode: 1);
        });
      }

      List<Atsign> loggingAtsigns = parsedArgs['logging-atsigns']!
          .toString()
          .split(',')
          .map((s) => s.toAtsign())
          .toList();
      CLIBase cliBase = await CLIBase.fromCommandLineArgs(
        args,
        parser: parser,
        preference: postQuantum.preference()
          ..atClientParticulars = cliParticulars('atsc.npevents'),
      );
      await completePostQuantumStartUp(
        cliBase.atClient,
        program: 'events receiver',
        publishes: const [],
      );

      AtEventListenerService svc =
          AtEventListenerService(atClient: cliBase.atClient);
      final elc = await svc.getOrCreateConfig(
          namespace: DefaultArgs.eventLoggingNamespace, ttln: 60 * 60 * 1000);
      await svc.shareEventLoggingConfigWithAtsigns(
          config: elc,
          atSigns: loggingAtsigns,
          namespace: DefaultArgs.eventLoggingNamespace);
      svc.logger.shout('Shared AtEventLogger config $elc with $loggingAtsigns');

      while (true) {
        await for (final String json in svc.getJsonStream(elc)) {
          stdout.writeln(json);
        }
        await Future.delayed(Duration(milliseconds: 100));
      }
    } on ArgumentError catch (error) {
      printUsage(error: error);
      exitProgram(exitCode: 1);
    } on FormatException catch (error) {
      printUsage(error: error);
      exitProgram(exitCode: 1);
    } on StartRefusedException {
      exitProgram(exitCode: 1);
    } on SshnpException catch (error, stackTrace) {
      stderr.writeln('\nError : $error');
      if (verboseLogging) {
        stderr.writeln('\nStack Trace: $stackTrace');
      }
      exitProgram(exitCode: 1);
    } on AtKeysUnusableException {
      // NOTE CLIBase.init has already said why on stderr
      exitProgram(exitCode: 1);
    } catch (error, stackTrace) {
      stderr.writeln('\nError : $error');
      stderr.writeln('\nStack Trace: $stackTrace');
      exitProgram(exitCode: 1);
    }
  }, (Object error, StackTrace stackTrace) async {
    if (error is SshnpError) {
      stderr.writeln('\nError: $error');
    } else {
      stderr.writeln('\nError: $error');
      stderr.writeln('\nStack Trace: $stackTrace');
    }
    exitProgram(exitCode: 1);
  });
}
