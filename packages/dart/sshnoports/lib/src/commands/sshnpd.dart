import 'dart:async';
import 'dart:io';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';
import 'package:sshnoports/src/print_version.dart';
import 'package:sshnoports/src/version.dart';

const String _description =
    'NoPorts SSH daemon: accepts SSH sessions from authorized NoPorts'
    ' clients without this device having any open ports.';

/// sysexits' EX_CONFIG: the exit status of a daemon whose options and
/// configuration file do not resolve, and of an `atsc services tunnel` that
/// cannot use that file or has no tunnel to run. The systemd units do not
/// restart either at once.
const int configurationExitStatus = 78;

/// The exit status for a daemon that refused to start with [error].
int sshnpdExitStatus(ArgumentError error) =>
    error is SshnpdConfigurationError ? configurationExitStatus : 1;

/// What is printed for a daemon that refused to start with [error].
String sshnpdRefusal(ArgumentError error) =>
    error.name == null && error.message != null ? '${error.message}' : '$error';

/// Runs sshnpd with the command-line arguments [args].
Future<void> main(List<String> args) async {
  AtSignLogger.root_level = 'SEVERE';
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();
  late final Sshnpd sshnpd;

  try {
    sshnpd = await Sshnpd.fromCommandLineArgs(
      args,
      atClientGenerator: (SshnpdParams p) => createAtClientCli(
        atsign: p.deviceAtsign,
        atKeysFilePath: p.atKeysFilePath,
        passPhrase: p.passPhrase,
        rootDomain: p.rootDomain,
        storagePath: p.storagePath,
        namespace: DefaultArgs.namespace,
        appName: 'atsc.sshnpd',
        postQuantum: p.postQuantum,
        atServiceFactory: ServiceFactoryWithNoOpSyncService(),
      ),
      helpCallback: () {
        stdout.write(formatCliHelp(
            description: _description, optionsUsage: SshnpdOption.usage));
        exit(0);
      },
      versionCallback: () {
        printVersion();
        exit(0);
      },
      doctorCallback: () async {
        await SshnpdDoctor().run(args, packageVersion: packageVersion);
        exit(0);
      },
      version: packageVersion,
    );
  } on ArgumentError catch (e) {
    stderr.writeln(sshnpdRefusal(e));
    stderr.writeln('Run sshnpd --help for usage.');
    exit(sshnpdExitStatus(e));
  } on AtException catch (e) {
    stderr.writeln('Error: ${e.message}');
    exit(1);
  } catch (e, s) {
    print("Unknown Error, please contact support: $e\n$s");
    exit(1);
  }

  await runZonedGuarded(
    () async {
      await sshnpd.init();
      await sshnpd.run();
    },
    (Object error, StackTrace stackTrace) async {
      if (error is! StartRefusedException) {
        stderr.writeln('Error: ${error.toString()}');
        stderr.writeln('Stack Trace: ${stackTrace.toString()}');
      }
      await stderr.flush().timeout(Duration(milliseconds: 100));
      exit(1);
    },
  );
}
