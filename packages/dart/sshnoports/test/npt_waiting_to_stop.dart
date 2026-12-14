import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:sshnoports/src/commands/npt.dart' as npt;

/// What this program prints on stdout once npt has installed its signal
/// handlers, straight after the path of npt's per-session storage directory.
const String handlersInstalled = 'npt has installed its signal handlers';

/// Runs npt's command on a client that never opens, so that npt waits, with
/// its signal handlers installed, until it is sent a signal.
Future<void> main(List<String> args) {
  npt.openNptClient = (cliBase) {
    stdout.writeln(cliBase.storageDir);
    stdout.writeln(handlersInstalled);
    return Completer<AtClient>().future;
  };
  return npt.main(args);
}
