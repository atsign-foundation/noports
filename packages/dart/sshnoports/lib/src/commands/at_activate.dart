import 'dart:io';

import 'package:noports_core/commands.dart' show runAtActivate;
import 'package:sshnoports/src/version.dart';

/// Runs at_activate with the command-line arguments [args], naming
/// atsc.at_activate at this release's version as the app, at the
/// post-quantum posture unless `--posture` names another.
Future<void> main(List<String> args) async {
  try {
    exit(await runAtActivate(args,
        program: 'atsc.at_activate', programVersion: packageVersion));
  } catch (e) {
    stdout.writeln(e.toString());
    exit(1);
  }
}
