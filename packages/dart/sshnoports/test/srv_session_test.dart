@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:noports_core/srv.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

final int Function(int) _getsid = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32), int Function(int)>('getsid');

void main() {
  group('Given a program that starts srv', () {
    late ServerSocket held;
    final List<Socket> accepted = [];

    setUp(() async {
      held = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(held.close);
      held.listen(accepted.add);
      addTearDown(() {
        for (final socket in accepted) {
          socket.destroy();
        }
      });
    });

    test(
        'when srv starts, then srv leads a new POSIX session: its session id'
        " is its own process id, and differs from the program's", () async {
      final srv = await Process.start(Platform.resolvedExecutable, [
        path.join('bin', 'srv.dart'),
        '--host',
        '127.0.0.1',
        '--port',
        '${held.port}',
        '--local-host',
        '127.0.0.1',
        '--local-port',
        '${held.port}',
      ]);
      addTearDown(() async {
        srv.kill();
        await srv.exitCode;
        final log = File('/tmp/srv.${srv.pid}.log');
        if (log.existsSync()) log.deleteSync();
      });
      unawaited(srv.stdout.drain<void>());
      final started = Completer<void>();
      final stderrLines = <String>[];
      srv.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        stderrLines.add(line);
        if (line.contains(Srv.startedString) && !started.isCompleted) {
          started.complete();
        }
      });
      unawaited(srv.exitCode.then((code) {
        if (!started.isCompleted) {
          started.completeError(
              'srv exited with $code before it started: $stderrLines');
        }
      }));

      await started.future.timeout(const Duration(seconds: 60));

      expect(_getsid(srv.pid), srv.pid);
      expect(_getsid(srv.pid), isNot(_getsid(0)));
    });
  });
}
