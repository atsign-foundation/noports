/// Catalogue: features/sshnpd/settings_file_errors.feature
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String atsc;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('sshnpd_usage_test');
    atsc = path.join(dir.path, 'atsc.dill');
    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      ['compile', 'kernel', path.join('bin', 'atsc.dart'), '-o', atsc],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });

  tearDownAll(() => dir.deleteSync(recursive: true));

  String write(String content) =>
      (File(path.join(dir.path, 'sshnpd.yaml'))..writeAsStringSync(content))
          .path;

  Future<ProcessResult> sshnpd(List<String> args, {bool home = true}) =>
      Process.run(
        Platform.resolvedExecutable,
        [atsc, 'sshnpd', ...args],
        environment: home ? {'HOME': dir.path} : const {},
        includeParentEnvironment: home,
      );

  group('Scenario Outline: sshnpd prints what stopped it, not its usage text',
      () {
    test('a settings file sshnpd cannot use', () async {
      final String file = write("atsign:\n  atsign: '@daemon'\n");

      final ProcessResult result = await sshnpd(['--config', file]);

      expect(result.exitCode, 78);
      expect(result.stdout, isEmpty);
      expect(
        const LineSplitter().convert('${result.stderr}'),
        [
          'At least one of --managers and --policy-manager'
              ' options must be supplied.',
          'Run sshnpd --help for usage.',
        ],
      );
    });

    test('a mistake on the command line', () async {
      final String file = write(
        "atsign:\n  atsign: '@daemon'\naccess:\n  managers: ['@manager']\n",
      );

      final ProcessResult result =
          await sshnpd(['--config', file, '--device', 'not/valid']);

      expect(result.exitCode, 78);
      expect(result.stdout, isEmpty);
      final List<String> lines =
          const LineSplitter().convert('${result.stderr}');
      expect(lines, hasLength(2));
      expect(lines.first, startsWith('--device: '));
      expect(lines.last, 'Run sshnpd --help for usage.');
    });
  });

  group('Scenario: HOME is not set', () {
    test('sshnpd says so, whatever paths it is given', () async {
      final String file = write(
        "atsign:\n  atsign: '@daemon'\naccess:\n  managers: ['@manager']\n",
      );

      for (final List<String> paths in [
        <String>[],
        ['--key-file', '/absent/k.atKeys', '--storage-path', '/absent/store'],
      ]) {
        final ProcessResult result =
            await sshnpd(['--config', file, ...paths], home: false);

        expect(result.exitCode, 78);
        expect(result.stdout, isEmpty);
        expect(const LineSplitter().convert('${result.stderr}'), [
          'HOME is not set',
          'Run sshnpd --help for usage.',
        ]);
      }
    });
  }, testOn: '!windows');

  test('--help prints the usage text', () async {
    final ProcessResult result = await sshnpd(['--help']);

    expect(result.exitCode, 0);
    expect('${result.stdout}', contains('Usage: sshnpd'));
  });
}
