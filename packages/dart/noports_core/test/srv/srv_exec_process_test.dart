@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// The ids of the children of process [parent] that have ended and not been
/// collected: read from `/proc` on Linux, from `ps` on macOS.
Set<int> defunctChildrenOf(int parent) {
  final Set<int> defunct = {};
  if (Platform.isLinux) {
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
      if (fields[0] == 'Z' && int.parse(fields[1]) == parent) {
        defunct.add(child);
      }
    }
    return defunct;
  }
  final ProcessResult listing =
      Process.runSync('ps', ['-A', '-o', 'pid=,ppid=,stat=']);
  expect(listing.exitCode, 0, reason: '${listing.stderr}');
  for (final line in const LineSplitter().convert(listing.stdout as String)) {
    final List<String> fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length == 3 &&
        int.parse(fields[1]) == parent &&
        fields[2].startsWith('Z')) {
      defunct.add(int.parse(fields[0]));
    }
  }
  return defunct;
}

void main() {
  group('Given a program that has started an srv process', () {
    test('when that srv process ends, then the program has collected it',
        () async {
      final Process program = await Process.start(
        Platform.resolvedExecutable,
        [path.join('test', 'srv', 'start_srv_and_hold.dart')],
      );
      addTearDown(() async {
        program.kill();
        await program.exitCode;
      });
      final stderrLines = <String>[];
      program.stderr
          .transform(utf8.decoder)
          .listen((text) => stderrLines.add(text));
      final srvExited = Completer<int>();
      program.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (line.startsWith('exited ') && !srvExited.isCompleted) {
          srvExited.complete(int.parse(line.substring('exited '.length)));
        }
      });
      unawaited(program.exitCode.then((code) {
        if (!srvExited.isCompleted) {
          srvExited.completeError('the program exited with $code before its'
              ' srv process ended: $stderrLines');
        }
      }));

      final int srvPid = await srvExited.future.timeout(
        const Duration(seconds: 60),
      );

      expect(
        Process.killPid(srvPid, ProcessSignal.sigcont),
        isFalse,
        reason: 'the srv process is still listed, so it was not collected',
      );
      expect(defunctChildrenOf(program.pid), isEmpty);

      await program.stdin.close();
      expect(await program.exitCode.timeout(const Duration(seconds: 30)), 0,
          reason: '$stderrLines');
    });
  });
}
