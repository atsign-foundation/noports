import 'dart:async';
import 'dart:io';

import 'package:config/config.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart' show loadYaml;

/// Stands for anything a settings file holds that no message repeats.
const String marker = 'DUMMY-MARKER';

/// Thrown by a callback where sshnpd's own callback ends the program.
class _Exited implements Exception {
  final String option;
  _Exited(this.option);
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('sshnpd_settings'));
  tearDown(() => dir.deleteSync(recursive: true));

  String write(String content, {String name = 'sshnpd.yaml'}) =>
      (File('${dir.path}/$name')..writeAsStringSync(content)).path;

  const String daemon = "atsign:\n  atsign: '@daemon'\n";

  /// Starts sshnpd with [args] and expects it to refuse its configuration
  /// with [message], throwing and printing nothing that holds [absent].
  Future<void> expectRefused(
    List<String> args,
    String message, {
    String absent = marker,
  }) async {
    final List<String> shown = [];
    Object? thrown;
    await runZoned(
      () async {
        try {
          await Sshnpd.fromCommandLineArgs(
            args,
            atClientGenerator: (_) => throw StateError('no client is made'),
            usageCallback: (e, s) => shown.add('$e'),
            version: 'test',
          );
        } catch (e) {
          thrown = e;
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => shown.add(line),
      ),
    );
    expect(
      thrown,
      isA<SshnpdConfigurationError>().having(
        (e) => e.message,
        'message',
        message,
      ),
    );
    expect('$thrown', isNot(contains(absent)));
    expect(shown.join('\n'), contains(message));
    expect(shown.join('\n'), isNot(contains(absent)));
  }

  group('Scenario: A settings file that is not valid YAML', () {
    test('the error names the file, line and column', () async {
      for (final (String line, String says) in [
        (
          '  passphrase: @$marker',
          'line 3, column 15: quote a value that starts with @',
        ),
        ('  passphrase: *$marker', 'line 3, column 15'),
        ('  passphrase: !!$marker', 'line 3, column 15'),
      ]) {
        final String content = '$daemon$line\n';
        expect(
          () => loadYaml(content),
          throwsA(predicate((e) => '$e'.contains(marker))),
          reason: 'the control: the parser quotes the line',
        );
        final String file = write(content);

        await expectRefused([
          '--config',
          file,
        ], '$file is not valid YAML at $says');
      }
    });

    test('a file that cannot be read is named with the reason', () async {
      final File file = File('${dir.path}/sshnpd.yaml')
        ..writeAsBytesSync([...'passphrase: $marker'.codeUnits, 0xff]);

      await expectRefused(
        ['--config', file.path],
        "${file.path} could not be read: Failed to decode data using encoding"
        " 'utf-8'",
      );
    });

    test('a file the reader does not take is named with the type of the'
        ' error', () async {
      for (final (String name, String type) in [
        ('sshnpd.json', 'FormatException'),
        ('sshnpd.conf', 'UnsupportedError'),
      ]) {
        final String file = write('{"passphrase": $marker}', name: name);

        await expectRefused([
          '--config',
          file,
        ], '$file could not be read ($type)');
      }
    });

    test('the file is read once, and what stopped the read is thrown to every'
        ' later lookup', () {
      final String file = write('passphrase: @$marker\n');
      final SshnpdConfigBroker broker = SshnpdConfigBroker();
      final Configuration<SshnpdOption> c =
          Configuration<SshnpdOption>.resolveNoExcept(
            options: SshnpdOption.values,
            parsedArgs: SshnpdOption.parseArgs(['--config', file]),
            configBroker: broker,
          );
      write(daemon);

      for (int i = 0; i < 2; i++) {
        expect(
          () => broker.valueOrNull('/atsign/atsign', c),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'text',
              '$file is not valid YAML at line 1, column 13: quote a value'
                  ' that starts with @',
            ),
          ),
        );
      }
    });
  });

  group('Scenario Outline: A setting whose value is of the wrong type', () {
    for (final (String row, String yaml, String says, String value) in [
      (
        '/atsign/passphrase is a number',
        '$daemon  passphrase: 1234567890\n',
        '/atsign/passphrase must be text in quotes',
        '1234567890',
      ),
      (
        '/atsign/passphrase is true',
        '$daemon  passphrase: true\n',
        '/atsign/passphrase must be text in quotes',
        'true',
      ),
      (
        '/atsign/passphrase is a list',
        '$daemon  passphrase: [$marker]\n',
        '/atsign/passphrase must be text in quotes',
        marker,
      ),
      (
        '/ssh/sshd-port is text',
        '${daemon}ssh:\n  sshd-port: $marker\n',
        '/ssh/sshd-port must be a whole number from 1 to 65535',
        marker,
      ),
      (
        '/access/managers is a map',
        "${daemon}access:\n  managers:\n    $marker: '@manager'\n",
        '/access/managers must be a list of text',
        marker,
      ),
    ]) {
      test(row, () async {
        final String file = write(yaml);

        await expectRefused(['--config', file], '$file: $says', absent: value);
      });
    }

    test('every bad setting is named in one message', () async {
      final String notDirectory = write('', name: marker);
      final String file = write(
        '${daemon}ssh:\n  algorithm: $marker\n'
        'runtime:\n  storage-path: $notDirectory\n  verbose: $marker\n',
      );

      await expectRefused(
        ['--config', file],
        '$file: /ssh/algorithm must be one of ed25519|rsa; '
        '$file: /runtime/storage-path must be a directory; '
        '$file: /runtime/verbose must be true or false',
      );
    });

    test('a setting the file must hold and does not is named', () async {
      final String file = write('atsign:\n  atsign:\n');

      await expectRefused([
        '--config',
        file,
      ], '$file: /atsign/atsign must be text in quotes');
    });
  });

  group('Given options that are not from a settings file', () {
    test('when one is given on the command line, then its own message is'
        ' kept', () async {
      final String file = write('$daemon  passphrase: 1234567890\n');

      await expectRefused(
        ['--config', file, '--local-sshd-port', 'twentytwo'],
        '$file: /atsign/passphrase must be text in quotes; '
        'Invalid value for option "--local-sshd-port" <integer>: '
        '"twentytwo" is not an integer',
        absent: '1234567890',
      );
    });

    test('when there is no settings file and no --atsign, then no file is'
        ' named', () async {
      await expectRefused([
        '--config',
        '${dir.path}/absent.yaml',
      ], 'option "--atsign" is mandatory');
    });

    test('when --config is not a file, then only that is said', () async {
      await expectRefused(
        ['--config', dir.path],
        'Invalid value for option "--config": Path "${dir.path}" is not a file',
      );
    });

    test('when an argument belongs to no option, then it is refused', () async {
      final String file = write("${daemon}access:\n  managers: ['@manager']\n");

      await expectRefused([
        '--config',
        file,
        'stray',
      ], "Unexpected positional argument(s): 'stray'");
    });
  });

  group('Scenario Outline: A broken settings file does not stop the options'
      ' that need none', () {
    for (final String option in ['--help', '--version', '--doctor']) {
      test(option, () async {
        for (final String file in [
          write("${daemon}access:\n  managers: ['@manager']\n", name: 'a.yaml'),
          write('passphrase: @$marker\n', name: 'b.yaml'),
        ]) {
          await expectLater(
            SshnpdParams.fromArgs(
              ['--config', file, option],
              helpCallback: () => throw _Exited('--help'),
              versionCallback: () => throw _Exited('--version'),
              doctorCallback: () async => throw _Exited('--doctor'),
            ),
            throwsA(isA<_Exited>().having((e) => e.option, 'option', option)),
            reason: file,
          );
        }
      });
    }
  });
}
