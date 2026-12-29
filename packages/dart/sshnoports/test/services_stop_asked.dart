import 'dart:io';

import 'package:sshnoports/src/commands/services.dart';

/// Prints "waiting" once it is listening for a request to stop, then
/// "stopping" when one comes, and exits 0.
Future<void> main() async {
  final Future<void> asked = askedToStop();
  stdout.writeln('waiting');
  await stdout.flush();
  await asked;
  stdout.writeln('stopping');
  await stdout.flush();
  exit(0);
}
