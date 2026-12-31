import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:noports_core/commands.dart';
import 'package:path/path.dart' as path;

import 'fake_atserver.dart';

/// What the child writes on stderr just before it runs at_activate.
const String conveyorChildStarting = 'conveyor child: starting at_activate';

/// Runs `at_activate conveyor` for an Atsign on an atServer in this process,
/// from a keyfile written into the directory its first argument names, with
/// its other arguments as the conveyor's options, and exits with its exit
/// code, as NoPorts' at_activate does.
///
/// The conveyor names an atDirectory on this machine that refuses
/// connections, so nothing it does can reach at_client_cli's default one,
/// and its clients keep the store at_activate gives them.
Future<void> main(List<String> arguments) async {
  const atSign = '@alice';
  final server = FakeAtServer();
  final fake = server.addAtSign(atSign);
  final keyfile = path.join(arguments.first, 'conveyor_child.atKeys');
  await FileAtKeysIo(
    filePath: (_) => keyfile,
  ).write(atSign, fake.firstEnrollment.keys);

  stderr.writeln(conveyorChildStarting);
  exit(
    await runAtActivate(
      [
        'conveyor',
        '-a',
        atSign,
        '-k',
        keyfile,
        '-r',
        'localhost:1',
        ...arguments.skip(1),
      ],
      program: 'atsc.at_activate',
      programVersion: 'test',
      connections: AtActivateConnections(
        lookUps: server.lookUps,
        atDirectory: server.addressFinder,
      ),
    ),
  );
}
