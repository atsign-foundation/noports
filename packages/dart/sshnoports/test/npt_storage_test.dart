import 'dart:io';

import 'package:sshnoports/src/commands/npt.dart';
import 'package:test/test.dart';

void main() {
  test('a per-session storage name holds the time and the process id', () {
    final at = DateTime.fromMillisecondsSinceEpoch(1765280000123);

    expect(perSessionStorageId(now: at, processId: 4242), '1765280000123_4242');
  });

  test('two processes started in the same millisecond get different names', () {
    final at = DateTime.fromMillisecondsSinceEpoch(1765280000123);

    expect(
      perSessionStorageId(now: at, processId: 100),
      isNot(perSessionStorageId(now: at, processId: 101)),
    );
  });

  test('by default the name ends with this process id', () {
    expect(perSessionStorageId(), endsWith('_$pid'));
  });
}
