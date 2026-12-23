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

  Future<String> withoutHome(List<String> args) async {
    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      [program, ...args],
      environment: {'USER': 'example'},
      includeParentEnvironment: false,
    );
    return '${result.stdout}'.trim();
  }

  group('Scenario: HOME is not set and a default path needs it', () {
    const String refused =
        'SshnpdConfigurationError: HOME is not set: set it, or give';

    test('the error names what to give instead', () async {
      final List<(List<String>, String)> cases = [
        ([], '--key-file and --storage-path'),
        (['--key-file', '/absent/k.atKeys'], '--storage-path'),
        (['--storage-path', '/absent/store'], '--key-file'),
      ];
      for (final (List<String> args, String needed) in cases) {
        expect(
          await withoutHome(['--config', config, ...args]),
          '$refused $needed',
        );
      }
    });
  });

  group('Scenario: HOME is not set and no default path needs it', () {
    test('sshnpd goes on to read its keys file', () async {
      expect(
        await withoutHome([
          '--config',
          config,
          '--key-file',
          '/absent/k.atKeys',
          '--storage-path',
          '/absent/store',
        ]),
        'ArgumentError: Unable to find .atKeys file: /absent/k.atKeys',
      );
    });

    test(
      'a session which needs the ssh directory says HOME is needed',
      () async {
        expect(
          await withoutHome([]),
          startsWith('Unable to determine your home directory'),
        );
      },
    );
  });
}
