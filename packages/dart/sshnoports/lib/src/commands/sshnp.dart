// dart core packages
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

// other packages
import 'package:at_client_cli/at_client_cli.dart';
import 'package:chalkdart/chalk.dart';
import 'package:dartssh2/dartssh2.dart';

// atPlatform packages

// local packages
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/extended_arg_parser.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';
import 'package:sshnoports/src/print_devices.dart';
import 'package:sshnoports/src/print_version.dart';
import 'package:sshnoports/src/create_sshnp.dart';

const String _description =
    'NoPorts SSH client: opens an SSH session to a remote device which has'
    ' no open ports.';

/// Runs sshnp with the command-line arguments [args].
Future<void> main(List<String> args) async {
  AtSignLogger.root_level = 'SHOUT';
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();

  ExtendedArgParser parser = ExtendedArgParser(
    usageLineLength: stdout.hasTerminal ? stdout.terminalColumns : null,
  );

  // Create the printUsage closure
  void printUsage({Object? error}) {
    stderr.write(
        formatCliHelp(description: _description, optionsUsage: parser.usage));
    if (error != null) {
      stderr.writeln('\n$error');
    }
  }

  dynamic terminalError;
  bool originalLineMode = true;
  try {
    originalLineMode = stdin.lineMode;
  } catch (e) {
    terminalError = e;
  }
  bool originalEchoMode = true;
  try {
    originalEchoMode = stdin.echoMode;
  } catch (e) {
    terminalError ??= e;
  }

  bool shouldResetTerminal = false;

  void configureRemoteShell() {
    shouldResetTerminal = true;
    // echo only what is sent back from the other side
    stdin.echoMode = false;
    // don't wait for a newline before sending to remote stdin
    stdin.lineMode = false;
  }

  void resetShell() {
    stdin.lineMode = originalLineMode;
    stdin.echoMode = originalEchoMode;
  }

  Directory? storageDir;

  void deleteStorage() {
    // Windows will not let us delete files that are open
    // so will will ignore this step and leave them in %localappdata%\Temp
    if (!Platform.isWindows) {
      if (storageDir != null) {
        if (storageDir!.existsSync()) {
          // stderr.writeln('${DateTime.now()} : Cleaning up temporary files');
          storageDir!.deleteSync(recursive: true);
        }
      }
    }
  }

  void exitProgram({int exitCode = 0}) {
    if (shouldResetTerminal) resetShell();
    deleteStorage();
    exit(exitCode);
  }

  // Manually check if the version flag is set and print version
  if (args.contains('--version')) {
    printVersion();
    exitProgram();
  }

  // Manually check if the help flag is set and print usage
  Set<String> helpSet = SshnpArg.fromName('help').aliasList.toSet();
  if (args.toSet().intersection(helpSet).isNotEmpty) {
    stdout.write(
        formatCliHelp(description: _description, optionsUsage: parser.usage));
    exitProgram();
  }

  await runZonedGuarded(() async {
    final String homeDirectory = getHomeDirectory()!;
    SshnpParams? params;
    try {
      // Parse Args
      final argResults = parser.parse(args);
      final coreArgs = parser.extractCoreArgs(args);
      final postQuantum = PostQuantumOptions.fromArgResults(argResults);

      params = SshnpParams.fromPartial(
        SshnpPartialParams.fromArgList(
          coreArgs,
          parserType: ParserType.commandLine,
        ),
      );

      if (!argResults.wasParsed(SshnpArg.deviceArg.name)) {
        stderr.write(chalk.red('Warning: '));
        stderr.writeln('Using default value of "${params.device}"'
            ' for optional arg "--${SshnpArg.deviceArg.name}".'
            ' Note that the --${SshnpArg.deviceArg.name} arg'
            ' will be mandatory in future releases.');
      }

      // Windows will not let us delete files in use so
      // We will point storage to temp directory and let OS clean up
      if (Platform.isWindows) {
        storageDir = Directory(standardAtClientStoragePath(
          baseDir: Platform.environment['TEMP']!,
          atSign: params.clientAtSign,
          progName: '.sshnp',
          uniqueID: '${DateTime.now().millisecondsSinceEpoch}',
        ));
      } else {
        storageDir = Directory(standardAtClientStoragePath(
          baseDir: homeDirectory,
          atSign: params.clientAtSign,
          progName: '.sshnp',
          uniqueID: '${DateTime.now().millisecondsSinceEpoch}',
        ));
      }
      storageDir!.createSync(recursive: true);
      final sigintListener = ProcessSignal.sigint.watch().listen((signal) {
        exitProgram(exitCode: 1);
      });
      if (!Platform.isWindows) {
        ProcessSignal.sigterm.watch().listen((signal) {
          exitProgram(exitCode: 1);
        });
      }

      // A listen progress listener for the CLI
      // Will only log if verbose is false, since if verbose is true
      // there will already be a boatload of log messages.
      // However, will NOT log if the quiet flag has been set.
      void logProgress(String s) {
        if (params?.verbose == false && argResults[quietFlag] == false) {
          stderr.writeln('${DateTime.now()} : $s');
        }
      }

      // Create Sshnp Instance
      final sshnp = await createSshnp(
        params,
        onProgress: logProgress,
        atClientGenerator: (SshnpParams params) async {
          final AtClient atClient = await createAtClientCli(
            atsign: params.clientAtSign,
            atKeysFilePath: params.atKeysFilePath ??
                getDefaultAtKeysFilePath(homeDirectory, params.clientAtSign),
            passPhrase: params.passPhrase,
            rootDomain: params.rootDomain,
            storagePath: storageDir!.path,
            namespace: DefaultArgs.namespace,
            appName: 'atsc.sshnp',
            postQuantum: postQuantum,
            atServiceFactory: ServiceFactoryWithNoOpSyncService(),
          );
          await completePostQuantumStartUp(
            atClient,
            program: 'client',
            publishes: clientPostQuantumNamespaces,
          );
          return atClient;
        },
        sshClient:
            SupportedSshClient.fromString(argResults['ssh-client'] as String),
      ).catchError((e) {
        if (e is SshnpError && e.stackTrace != null) {
          Error.throwWithStackTrace(e, e.stackTrace!);
        }
        throw e;
      });

      sshnp.progressStream?.listen((s) => logProgress(s));

      // Run List Devices Operation
      if (params.listDevices) {
        stderr.writeln('Searching for devices...');
        SshnpDeviceList deviceList = await sshnp.listDevices();
        printDevices(deviceList);
        exitProgram();
      }

      // Run Sshnp
      final res = await sshnp.run();

      if (res is SshnpError) {
        if (res.stackTrace != null) {
          Error.throwWithStackTrace(res, res.stackTrace!);
        }
        throw res;
      }
      if (res is SshnpNoOpSuccess) {
        stdout.write('$res\n');
        exitProgram();
      }
      if (res is SshnpCommand) {
        if (sshnp.canRunShell) {
          if (terminalError != null) {
            throw SshnpError(terminalError!);
          }
          SshnpRemoteProcess shell = await sshnp.runShell();
          configureRemoteShell();
          shell.stdout.listen(stdout.add);
          shell.stderr.listen(stderr.add);
          stdin.listen(shell.stdin.add);

          // Cancel the previous ctrl-c listener which would call exitProgram
          await sigintListener.cancel();

          // catch local ctrl-c's and forward to remote
          ProcessSignal.sigint.watch().listen((signal) {
            shell.stdin.add(Uint8List.fromList([3]));
          });

          await shell.done;
          exitProgram();
        } else if (argResults[outputExecutionCommandFlag] as bool) {
          stdout.write('$res\n');
          exitProgram();
        } else {
          if (terminalError != null) {
            throw SshnpError(terminalError!);
          }
          logProgress('Starting user session');
          Process process = await Process.start(
            res.command,
            res.args,
            mode: ProcessStartMode.inheritStdio,
          );

          exitProgram(exitCode: await process.exitCode);
        }
      }
    } on ArgumentError catch (error) {
      printUsage(error: error);
      exitProgram(exitCode: 1);
    } on FormatException catch (error) {
      printUsage(error: error);
      exitProgram(exitCode: 1);
    } on TimeoutException catch (error) {
      stderr.writeln('\nError : $error');
      exitProgram(exitCode: 1);
    } on StartRefusedException {
      exitProgram(exitCode: 1);
    } on SshnpError catch (error, stackTrace) {
      stderr.writeln('\nError : $error');
      if (params?.verbose ?? true) {
        stderr.writeln('\nStack Trace: $stackTrace');
      }
      exitProgram(exitCode: 1);
    } catch (error, stackTrace) {
      stderr.writeln('\nError : $error');
      stderr.writeln('\nStack Trace: $stackTrace');
      exitProgram(exitCode: 1);
    }
  }, (Object error, StackTrace stackTrace) async {
    if (error is SSHError || error is SshnpError) {
      stderr.writeln('\nError: $error');
    } else {
      stderr.writeln('\nError: $error');
      stderr.writeln('\nStack Trace: $stackTrace');
    }
    exitProgram(exitCode: 1);
  });
}
