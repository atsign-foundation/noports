import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:noports_core/commands.dart';
import 'package:noports_core/src/commands/utils/enrolling_posture.dart';
import 'package:noports_core/utils.dart';
import 'package:path/path.dart' as path;

import 'fake_atserver.dart';

/// What the child writes on stderr just before it runs at_activate.
const String approveChildStarting = 'approve child: starting at_activate';

/// Files an enrollment request on an atServer in this process, runs
/// `at_activate approve` for it from a keyfile written into the directory its
/// first argument names, prints the status the atServer holds for the request
/// as the last line on stdout, and exits with at_activate's exit code, as
/// NoPorts' at_activate does.
///
/// The command names an atDirectory on this machine that refuses
/// connections, so nothing it does can reach at_client_cli's default one,
/// and its client keeps the store at_activate gives it.
Future<void> main(List<String> arguments) async {
  const atSign = '@alice';
  const passcode = 'ABC123';
  final server = FakeAtServer();
  final fake = server.addAtSign(atSign)..passcodes.add(passcode);
  final approverKeyfile = path.join(arguments.first, 'approver.atKeys');
  await FileAtKeysIo(
    filePath: (_) => approverKeyfile,
  ).write(atSign, fake.firstEnrollment.keys);

  final pending =
      await ActivateFlows(
        lookUps: server.lookUps,
        atDirectory: (_) => server.addressFinder,
      ).enroll(
        Atsign(atSign),
        otp: passcode,
        app: 'noports',
        device: 'pump',
        namespaces: {'sshnp': 'rw'},
        keys: FileAtKeysIo(
          filePath: (_) => path.join(arguments.first, 'requester.atKeys'),
        ),
        preference: AtClientPreference(
          posture: withKems(
            defaultEnrollingPosture,
            PostQuantumOptions.defaultKems,
          ),
        )..rootDomain = 'localhost:1',
      );

  final requestId = pending.enrollmentId;
  stderr.writeln(approveChildStarting);
  final code = await runAtActivate(
    [
      'approve',
      '-a',
      atSign,
      '-k',
      approverKeyfile,
      '-r',
      'localhost:1',
      '-i',
      requestId,
    ],
    program: 'atsc.at_activate',
    programVersion: 'test',
    connections: AtActivateConnections(
      lookUps: server.lookUps,
      atDirectory: server.addressFinder,
    ),
  );
  stdout.writeln('request ${fake.enrollments[requestId]!.status}');
  exit(code);
}
