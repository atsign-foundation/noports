import 'dart:io';

import 'package:noports_core/srv.dart';
import 'package:noports_core/src/srv/srv_impl.dart';
import 'package:path/path.dart' as path;

/// Starts a stand-in srv that prints [Srv.startedString] and ends a second
/// later, waits until [SrvImplExec.exited] completes, prints
/// `exited <srv process id>`, then waits for its stdin to close.
Future<void> main() async {
  final Directory bin = Directory.systemTemp.createTempSync('srv_stand_in');
  try {
    final srvScript = File(path.join(bin.path, 'srv'))
      ..writeAsStringSync(
        '#!/bin/sh\n'
        "echo '${Srv.startedString}'\n"
        'sleep 1\n',
      );
    Process.runSync('chmod', ['+x', srvScript.path]);
    Srv.localBinaryPathOverride = srvScript.path;

    final srv = SrvImplExec(
      '127.0.0.1',
      1,
      localPort: 2,
      relayAuthenticator: null,
      multi: false,
      timeout: const Duration(seconds: 60),
    );
    final Process process = await srv.run();
    await srv.exited;
    stdout.writeln('exited ${process.pid}');
    await stdout.flush();

    await stdin.drain<void>();
  } finally {
    bin.deleteSync(recursive: true);
  }
}
