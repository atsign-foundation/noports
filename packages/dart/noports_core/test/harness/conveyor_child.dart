import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:at_client_cli/src/commands/auth_cli.dart' as auth_cli;
import 'package:noports_core/commands.dart';
import 'package:path/path.dart' as path;

import 'fake_atserver.dart';

/// Runs `at_activate conveyor` for an Atsign on an atServer in this process,
/// from a keyfile written into the directory its first argument names, and
/// exits with its exit code, as NoPorts' at_activate does.
///
/// The conveyor names an atDirectory on this machine that refuses
/// connections, so nothing it does can reach at_client_cli's default one.
Future<void> main(List<String> arguments) async {
  const atSign = '@alice';
  final server = FakeAtServer();
  final fake = server.addAtSign(atSign);
  final keyfile = path.join(arguments.single, 'conveyor_child.atKeys');
  await FileAtKeysIo(
    filePath: (_) => keyfile,
  ).write(atSign, fake.firstEnrollment.keys);

  Future<AtClient> openOnFake({
    required String atSign,
    String? atKeysFilePath,
    String? rootDomain,
    String? passPhrase,
    PqPosture? posture,
    bool waitForPqStartup = true,
    int maxConnectAttempts = 5,
    String? appName,
    String? appVersion,
  }) async {
    final client = await Atsign(atSign).open(
      keys: CliKeys.fileFor(atSign, path: atKeysFilePath),
      preference: AuthCliArgs.preferenceUnder(posture)
        ..namespace = auth_cli.commandNamespace
        ..rootDomain = 'fake.atserver.test'
        ..notificationReplay = const NotificationReplay.connect(),
      storage: InMemoryAtClientStorage(atSign: atSign),
      lookUps: server.lookUps,
      secondaryAddressFinder: server.addressFinder,
      serviceFactory: server.serviceFactory,
    );
    if (waitForPqStartup) await auth_cli.awaitStartupTail(client);
    return client;
  }

  exit(
    await runAtActivate(
      ['conveyor', '-a', atSign, '-k', keyfile, '-r', 'localhost:1'],
      program: 'atsc.at_activate',
      programVersion: 'test',
      openClient: openOnFake,
    ),
  );
}
