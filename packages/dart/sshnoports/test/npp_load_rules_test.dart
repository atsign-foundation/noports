import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:noports_core/npp.dart';
import 'package:sshnoports/src/commands/npp.dart' show loadRulesOrExit;
import 'package:test/test.dart';

class _Exited implements Exception {
  final int code;

  _Exited(this.code);
}

Never _exitWith(int code) => throw _Exited(code);

void main() {
  late Directory policyDirectory;

  setUp(() async {
    policyDirectory = await Directory.systemTemp.createTemp('npp_load_rules');
  });

  tearDown(() async {
    await Process.run('chmod', ['-R', 'u+rw', policyDirectory.path]);
    await policyDirectory.delete(recursive: true);
  });

  test('5. The policy service does not start on a load that fails', () async {
    final File locked = File('${policyDirectory.path}/locked_client_group.json')
      ..writeAsStringSync(jsonEncode({'id': 'locked', 'name': 'L'}));
    await Process.run('chmod', ['000', locked.path]);
    try {
      await locked.readAsBytes();
      markTestSkipped('this user can read a file with no permissions');
      return;
    } on FileSystemException {
      // NOTE: the load's own read of this file fails the same way
    }
    final StreamController<List<int>> written = StreamController();
    final Future<String> printed = written.stream
        .transform(utf8.decoder)
        .join();
    final IOSink err = IOSink(written.sink);
    bool served = false;

    await expectLater(
      () async {
        await loadRulesOrExit(
          () => nppCacheFromFiles(policyDirectory: policyDirectory),
          err: err,
          exitWith: _exitWith,
        );
        served = true;
      }(),
      throwsA(isA<_Exited>().having((e) => e.code, 'code', 1)),
    );
    await err.close();

    expect(
      await printed,
      matches(RegExp('${RegExp.escape(locked.path)}: (?!no value).+')),
      reason: 'it prints the rule and why it could not be read',
    );
    expect(served, isFalse, reason: 'it answers no policy request');
  });

  test('A load with every rule readable gives its cache and does not exit',
      () async {
    File('${policyDirectory.path}/g1_client_group.json')
        .writeAsStringSync(jsonEncode({'id': 'g1', 'name': 'G'}));

    final NppCache cache = await loadRulesOrExit(
      () => nppCacheFromFiles(policyDirectory: policyDirectory),
      exitWith: _exitWith,
    );

    expect(cache.clientGroups.map((g) => g.id), ['g1']);
  });
}
