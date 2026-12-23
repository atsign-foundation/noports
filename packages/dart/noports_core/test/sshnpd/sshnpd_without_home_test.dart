/// Catalogue: features/sshnpd/settings_file_errors.feature
@TestOn('!windows')
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String program;
  late String config;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('sshnpd_without_home');
    program = '${dir.path}/sshnpd_without_home.dill';
    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      [
        'compile',
        'kernel',
        'test/sshnpd/sshnpd_without_home.dart',
        '-o',
        program,
      ],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    config = '${dir.path}/sshnpd.yaml';
    File(config).writeAsStringSync(
      "atsign:\n  atsign: '@daemon'\naccess:\n  managers: ['@manager']\n",
    );
  });

  tearDownAll(() => dir.deleteSync(recursive: true));

  Future<String> withoutHome(List<String> args, {String? home}) async {
    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      [program, ...args],
      environment: {'USER': 'example', 'HOME': ?home},
      includeParentEnvironment: false,
    );
    return '${result.stdout}'.trim();
  }

  group('Scenario: HOME is not set', () {
    test('sshnpd says so, whatever paths it is given', () async {
      for (final List<String> args in [
        <String>[],
        ['--key-file', '/absent/k.atKeys', '--storage-path', '/absent/store'],
      ]) {
        expect(
          await withoutHome(['--config', config, ...args]),
          'SshnpdConfigurationError: HOME is not set',
        );
      }
    });

    test('an empty HOME counts as not set', () async {
      expect(
        await withoutHome(['--config', config], home: ''),
        'SshnpdConfigurationError: HOME is not set',
      );
    });
  });
}
