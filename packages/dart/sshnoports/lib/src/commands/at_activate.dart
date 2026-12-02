import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart' show AtActivate;
import 'package:sshnoports/src/version.dart';

/// Runs at_activate with the command-line arguments [args], naming
/// atsc.at_activate at this release's version as the app.
Future<void> main(List<String> args) async {
  try {
    exit(await AtActivate.main(args,
        program: 'atsc.at_activate', programVersion: packageVersion));
  } catch (e) {
    stdout.writeln(e.toString());
    exit(1);
  }
}
