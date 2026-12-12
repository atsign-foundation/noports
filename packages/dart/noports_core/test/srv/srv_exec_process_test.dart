@TestOn('linux || mac-os')
library;

import 'dart:ffi';
import 'dart:io';

import 'package:noports_core/srv.dart';
import 'package:noports_core/src/srv/srv_impl.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// The ids of this process's children that have ended and not been
/// collected, read from `/proc` without starting a process.
Set<int> defunctChildren() {
  final Set<int> defunct = {};
  for (final entry in Directory('/proc').listSync(followLinks: false)) {
    final int? child = int.tryParse(path.basename(entry.path));
    if (child == null) continue;
    final String stat;
    try {
      stat = File(path.join(entry.path, 'stat')).readAsStringSync();
    } on FileSystemException {
      continue;
    }
    final List<String> fields =
        stat.substring(stat.lastIndexOf(')') + 2).split(' ');
    if (fields[0] == 'Z' && int.parse(fields[1]) == pid) defunct.add(child);
  }
  return defunct;
}

void main() {
  group('Given a program that has started an srv process', () {
    late Directory bin;

    setUp(() {
      bin = Directory.systemTemp.createTempSync('srv_stand_in');
      addTearDown(() => bin.deleteSync(recursive: true));
      addTearDown(() => Srv.localBinaryPathOverride = null);
      final srv = File(path.join(bin.path, 'srv'))
        ..writeAsStringSync(
          '#!/bin/sh\n'
          "echo '${Srv.startedString}'\n"
          'sleep 1\n',
        );
      Process.runSync('chmod', ['+x', srv.path]);
      Srv.localBinaryPathOverride = srv.path;
    });

    test('when that srv process ends, then the program has collected it',
        () async {
      final Set<int> defunctBefore =
          Platform.isLinux ? defunctChildren() : const {};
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

      expect(
        Process.killPid(process.pid, ProcessSignal.sigcont),
        isFalse,
        reason: 'the srv process is still listed, so it was not collected',
      );
      if (Platform.isLinux) {
        expect(defunctChildren().difference(defunctBefore), isEmpty);
      }
    });
  });

  group('Given a program that starts srv', () {
    test(
        'when srv starts, then srv leads a new POSIX session: its session id'
        " is its own process id, and differs from the program's", () async {
      final int ownSession = DynamicLibrary.process()
          .lookupFunction<Int32 Function(Int32), int Function(int)>(
              'getsid')(0);

      final ProcessResult started = await Process.run(
        Platform.resolvedExecutable,
        [path.join('test', 'srv', 'lead_new_posix_session.dart')],
      );

      expect(started.exitCode, 0, reason: '${started.stderr}');
      final List<String> printed = (started.stdout as String).trim().split(' ');
      final int startedPid = int.parse(printed[0]);
      expect(int.parse(printed[1]), ownSession,
          reason: 'it started in the session of the program that started it');
      expect(int.parse(printed[2]), startedPid);
      expect(int.parse(printed[2]), isNot(ownSession));
      expect(printed[3], 'true');
    });
  });
}
