import 'dart:io';

import 'package:sshnoports/src/commands/npt.dart';
import 'package:test/test.dart';

void main() {
  test('a per-session storage name holds the time and this process id', () {
    expect(perSessionStorageId(), matches(RegExp('^[0-9]+_$pid\$')));
  });
}
