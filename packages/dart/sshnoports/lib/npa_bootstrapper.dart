import 'dart:async';
import 'dart:io';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';

/// Runs a policy service answering with [handler], configured by
/// [commandLineArgs], whose client names [appName] as its app.
Future<void> run(
  NPARequestHandler handler,
  List<String> commandLineArgs, {
  required String appName,
}) async {
  AtSignLogger.root_level = 'SHOUT';
  AtSignLogger.defaultLoggingHandler = StdErrLoggingHandler();
  late final NPA sshnpa;

  try {
    sshnpa = await NPA.fromCommandLineArgs(
      commandLineArgs,
      handler: handler,
      atClientGenerator: (NPAParams p) async {
        final AtClient atClient = await createAtClientCli(
          atsign: p.policyAtsign,
          atKeysFilePath: p.atKeysFilePath,
          rootDomain: p.rootDomain,
          atServiceFactory: ServiceFactoryWithNoOpSyncService(),
          namespace: DefaultArgs.namespace,
          appName: appName,
          postQuantum: p.postQuantum,
          storagePath: standardAtClientStoragePath(
              baseDir: p.homeDirectory,
              atSign: p.policyAtsign,
              progName: '.${DefaultArgs.namespace}',
              uniqueID: 'single'),
        );
        await completePostQuantumStartUp(
          atClient,
          program: 'policy service',
          publishes: policyServicePostQuantumNamespaces,
        );
        return atClient;
      },
      usageCallback: (e, s) {
        stderr.write(formatCliHelp(
            description: 'NoPorts policy service.',
            optionsUsage: NPAParams.parser.usage));
        stderr.writeln('\n$e');
      },
    );
  } on ArgumentError catch (_) {
    exit(1);
  } on AtException catch (e) {
    stderr.writeln('Error: ${e.message}');
    exit(1);
  } catch (e, s) {
    stderr.writeln('Error: $e\n$s');
    exit(1);
  }

  await runZonedGuarded(() async {
    await sshnpa.run();
  }, (Object error, StackTrace stackTrace) async {
    if (error is! StartRefusedException) {
      stderr.writeln('Error: ${error.toString()}');
      stderr.writeln('Stack Trace: ${stackTrace.toString()}');
    }
    await stderr.flush().timeout(Duration(milliseconds: 100));
    exit(1);
  });
}
