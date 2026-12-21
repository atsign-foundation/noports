@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory scratch;
  late String atsc;

  setUpAll(() async {
    scratch = Directory.systemTemp.createTempSync('unusable_keys');
    atsc = path.join(scratch.path, 'atsc.dill');
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      'bin/atsc.dart',
      '-o',
      atsc,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  tearDownAll(() => scratch.deleteSync(recursive: true));

  for (final (String program, List<String> args) in [
    (
      'npt',
      ['-f', '@alice', '-t', '@bob', '-d', 'dev', '-r', '@relay', '-p', '22']
    ),
    ('npevents', ['-a', '@alice', '--logging-atsigns', '@bob']),
    ('np_admin', ['-a', '@alice']),
  ]) {
    test('$program says only why it cannot use a missing keyfile', () async {
      final String keyfile =
          path.join(scratch.path, 'missing', 'no_such_key.atKeys');

      final result = await Process.run(Platform.resolvedExecutable, [
        atsc,
        program,
        ...args,
        '-k',
        keyfile,
        '--root-server',
        'root.invalid',
      ]);

      expect(result.exitCode, 1);
      expect(result.stderr, contains('No keys for @alice at $keyfile'));
      expect(
        result.stderr,
        isNot(anyOf(contains('Exception'), contains('Stack Trace'))),
        reason: 'the keyfile report is the whole message',
      );
    });
  }
}
