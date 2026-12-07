@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  late Directory home;
  setUp(() {
    home = Directory.systemTemp.createTempSync('at_activate_cli');
    addTearDown(() => home.deleteSync(recursive: true));
  });

  /// Runs at_activate with [args] under a home of its own, its standard
  /// input closed at once, and answers its exit code and output, or null for
  /// the code when it has not exited within a minute.
  Future<(int?, String)> atActivate(List<String> args) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      ['lib/src/commands/at_activate.dart', ...args, '-r', 'localhost:1'],
      environment: {'HOME': home.path},
    );
    await process.stdin.close();
    final output = StringBuffer();
    final done = Future.wait([
      process.stdout.transform(utf8.decoder).forEach(output.write),
      process.stderr.transform(utf8.decoder).forEach(output.write),
    ]);
    final int? code = await process.exitCode
        .timeout(const Duration(minutes: 1))
        .then<int?>((c) => c, onError: (_) => null);
    if (code == null) {
      process.kill(ProcessSignal.sigkill);
    } else {
      await done;
    }
    return (code, output.toString());
  }

  test(
      'onboard stops, saying so, when its standard input ends before the'
      ' user answers the key warning', () async {
    final (code, said) = await atActivate(
      ['onboard', '-a', '@alice', '-g', 'localhost:1'],
    );
    expect(code, isNotNull, reason: 'it exits: $said');
    expect(code, isNot(0), reason: said);
    expect(
      said,
      contains('Onboarding cancelled: the input ended before Y or N was'
          ' entered.'),
    );
  });

  test(
      'enroll refuses a --namespaces item without an access level, naming'
      ' it', () async {
    final keys = File('${home.path}/alice.atKeys');
    final (code, said) = await atActivate([
      'enroll',
      '-a',
      '@alice',
      '-k',
      keys.path,
      '--app',
      'noports',
      '--device',
      'laptop',
      '--passcode',
      'ABC123',
      '--namespaces',
      'sshnp:rw,sshrvd',
    ]);
    expect(code, 1, reason: said);
    expect(
      said,
      contains('--namespaces item "sshrvd" names no access level; give each'
          ' item as namespace:access, such as sshrvd:rw'),
    );
    expect(said, isNot(contains('RangeError')));
  });
}
