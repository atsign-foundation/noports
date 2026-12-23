import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:config/config.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/utils.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart' show loadYaml;

import 'default_settings_file.dart';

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
  const String managed = "${daemon}access:\n  managers: ['@manager']\n";
  const String rootAllows =
      '/atsign/root must be a host, host:port or proxy:host:port';
  const String kemsAllows =
      '/runtime/kems must be one comma-separated text holding ml-kem-1024 and,'
      ' optionally, x-wing (or xwing)';
  const String permitOpenAllows =
      '/access/permitopen must be host:port or unix:<path> entries, <path>'
      ' being the exact absolute path of a socket';

  List<String> printedBy(void Function() body) {
    final List<String> printed = [];
    runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => printed.add(line),
      ),
    );
    return printed;
  }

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
        ('  passphrase: @$marker', 'line 3, column 15'),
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

    test('a line the YAML parser warns about is not printed, and does not stop'
        ' a file', () async {
      final String valid = write(
        '%example text\n---\n$managed',
        name: 'a.yaml',
      );
      final String broken = write(
        '%example text\n---\n$daemon  passphrase: !!$marker\n',
        name: 'b.yaml',
      );
      expect(printedBy(() => loadYaml(File(valid).readAsStringSync())), [
        contains('%example text'),
      ], reason: 'the control: the parser prints the line');

      final List<String> printed = [];
      await runZoned(
        () async {
          final SshnpdParams p = await SshnpdParams.fromArgs([
            '--config',
            valid,
          ]);
          expect(p.managerAtsigns, ['@manager']);
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(printed, isEmpty);

      await expectRefused(
        ['--config', broken],
        '$broken is not valid YAML at line 5, column 15',
        absent: '%example',
      );
    });

    test('a file is read once, so a later change does not show', () {
      final String file = write(daemon);
      final SshnpdConfigBroker broker = SshnpdConfigBroker();
      final Configuration<SshnpdOption> c =
          Configuration<SshnpdOption>.resolveNoExcept(
            options: SshnpdOption.values,
            parsedArgs: SshnpdOption.parseArgs(['--config', file]),
            configBroker: broker,
          );
      write("atsign:\n  atsign: '@later'\n");

      expect(broker.valueOrNull('/atsign/atsign', c), '@daemon');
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
              '$file is not valid YAML at line 1, column 13',
            ),
          ),
        );
      }
    });
  });

  group('Scenario Outline: A settings file of a kind sshnpd does not take', () {
    test('a .json file which is not valid JSON names the character', () async {
      final String file = write('{"passphrase": $marker}', name: 'a.json');

      await expectRefused([
        '--config',
        file,
      ], '$file is not valid at character 16');
    });

    test('a file with another ending names the endings it takes', () async {
      final String file = write('passphrase: $marker', name: 'sshnpd.conf');

      await expectRefused([
        '--config',
        file,
      ], '$file must end in .yaml, .yml or .json');
    });

    test('a tag the parser cannot decode is named by its character', () async {
      final String file = write('passphrase: !<%ff> $marker\n');

      await expectRefused([
        '--config',
        file,
      ], '$file is not valid at character 1');
    });
  });

  group('Scenario Outline: A setting whose value is of the wrong type or is'
      ' not allowed', () {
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
        '/access/managers must be a list of text, or comma-separated text',
        marker,
      ),
      (
        '/access/managers is a list holding a number',
        "${daemon}access:\n  managers: ['$marker', 12]\n",
        '/access/managers must be a list of text, or comma-separated text',
        marker,
      ),
      (
        '/atsign/root is a list',
        '$daemon  root: [$marker]\n',
        rootAllows,
        marker,
      ),
      (
        '/runtime/kems is a list',
        '${managed}runtime:\n  kems: [$marker]\n',
        kemsAllows,
        marker,
      ),
      (
        '/atsign/root is not a host or host:port',
        '$daemon  root: localhost:$marker\n'
            "access:\n  managers: ['@manager']\n",
        rootAllows,
        marker,
      ),
      (
        '/runtime/kems names an unknown KEM',
        '${managed}runtime:\n  kems: $marker\n',
        kemsAllows,
        marker,
      ),
      (
        '/runtime/kems without the required one',
        '${managed}runtime:\n  kems: x-wing,x-wing\n',
        kemsAllows,
        'x-wing,x-wing',
      ),
      (
        '/access/permitopen',
        "$managed  permitopen: ['http://$marker:80']\n",
        permitOpenAllows,
        marker,
      ),
      (
        '/access/permitopen holds a URL after a comma',
        "$managed  permitopen: 'localhost:22, http://$marker'\n",
        permitOpenAllows,
        marker,
      ),
      (
        '/access/permitopen holds a socket path not exact, after a comma',
        "$managed  permitopen: 'localhost:22, unix:/run/$marker/../b'\n",
        permitOpenAllows,
        marker,
      ),
      (
        '/atsign/atsign is not an Atsign',
        "atsign:\n  atsign: '$marker example'\n"
            "access:\n  managers: ['@manager']\n",
        '/atsign/atsign: invalid @sign: Cannot Contain whitespace characters',
        marker,
      ),
      (
        '/access/managers holds an entry which is not an Atsign',
        "${daemon}access:\n  managers: ['@manager', '$marker example']\n",
        '/access/managers: entry 2: invalid @sign: Cannot Contain whitespace'
            ' characters',
        marker,
      ),
      (
        '/access/policy is not an Atsign',
        "${daemon}access:\n  policy: '$marker example'\n",
        '/access/policy: invalid @sign: Cannot Contain whitespace characters',
        marker,
      ),
      (
        '/device/name',
        '${managed}device:\n  name: $marker/x\n',
        '/device/name: $invalidDeviceNameMsg',
        marker,
      ),
      (
        '/ssh/publickey-permissions',
        '${managed}ssh:\n  publickey-permissions: ["$marker\\nb"]\n',
        '/ssh/publickey-permissions: $invalidSshKeyPermissionsMsg',
        marker,
      ),
      (
        '/ssh/ephemeral-permissions',
        '${managed}ssh:\n  ephemeral-permissions: ["$marker\\nb"]\n',
        '/ssh/ephemeral-permissions: $invalidSshKeyPermissionsMsg',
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
        '/runtime/storage-path must be a directory; '
        '/runtime/verbose must be true or false',
      );
    });

    test('every setting in the file is named, with the file named once and'
        ' with what it allows', () async {
      final Map<String, Map<String, Object>> settings = {};
      final List<String> keys = [
        for (final SshnpdOption o in SshnpdOption.values)
          if (o.option.configKey case final String key) key,
      ];
      for (final String key in keys) {
        final [_, String section, String name] = key.split('/');
        (settings[section] ??= {})[name] = {marker: 1};
      }
      final String file = write(jsonEncode(settings));

      await expectLater(
        SshnpdParams.fromArgs(['--config', file]),
        throwsA(
          isA<SshnpdConfigurationError>().having(
            (e) => '${e.message}',
            'message',
            allOf([
              startsWith('$file: '),
              predicate((String m) => m.split(file).length == 2),
              for (final String key in keys) contains('$key must be '),
              isNot(contains('null')),
              isNot(contains(marker)),
            ]),
          ),
        ),
      );
    });

    test('a setting the file must hold and does not is named', () async {
      final String file = write('atsign:\n  atsign:\n');

      await expectRefused([
        '--config',
        file,
      ], '$file: /atsign/atsign must be set');
    });

    test('a file with no manager and no policy is refused', () async {
      final String file = write(daemon);

      await expectRefused(
        ['--config', file],
        'At least one of --managers and --policy-manager options must be supplied.',
      );
    });
  });

  group('Scenario: A settings file with an empty managers list names no'
      ' manager', () {
    const String none = '${daemon}access:\n  managers: []\n';

    test('with no policy Atsign it is refused', () async {
      final String file = write(none);

      await expectRefused(
        ['--config', file],
        'At least one of --managers and --policy-manager options must be supplied.',
      );
    });

    test('with a policy Atsign it is taken', () async {
      final SshnpdParams p = await SshnpdParams.fromArgs([
        '--config',
        write("$none  policy: '@policy'\n"),
      ]);
      expect(p.managerAtsigns, isEmpty);
      expect(p.policyManagerAtsign, '@policy');
    });
  });

  group('Given the environment', () {
    test('no option names a variable of it, as sshnpd reads none', () {
      expect([
        for (final SshnpdOption o in SshnpdOption.values)
          if (o.option.envName != null) o.option.argName,
      ], isEmpty);
    });
  });

  group('Given a value from the command line', () {
    test(
      'it is named by its flag, with a settings file and without one',
      () async {
        const String manager = '@manager';
        for (final List<String> config in [
          ['--config', write(managed)],
          <String>[],
        ]) {
          for (final (List<String> args, String says) in [
            (
              ['-a', 'an example', '-m', manager],
              '--atsign: invalid @sign: Cannot Contain whitespace characters',
            ),
            (
              ['-a', '@daemon', '-m', 'an example'],
              '--managers: entry 1: invalid @sign: Cannot Contain whitespace'
                  ' characters',
            ),
            (
              ['-a', '@daemon', '-m', manager, '-p', 'an example'],
              '--policy-manager: invalid @sign: Cannot Contain whitespace'
                  ' characters',
            ),
            (
              ['-a', '@daemon', '-m', manager, '-d', 'not/valid'],
              '--device: $invalidDeviceNameMsg',
            ),
            (
              ['-a', '@daemon', '-m', manager, '--root-server', 'h:notaport'],
              '--root-server: notaport is not a valid integer for root port',
            ),
            (
              ['-a', '@daemon', '-m', manager, '-S', 'a\nb'],
              '--sshpublickey-permissions: $invalidSshKeyPermissionsMsg',
            ),
            (
              ['-a', '@daemon', '-m', manager, '--po', 'ftp://h:21'],
              'Invalid --permit-open entry ftp://h:21 : "ftp:" endpoints are not'
                  ' supported, only host:port and unix:<absolute path>',
            ),
            (
              ['-a', '@daemon', '-m', manager, '--kems', 'example'],
              '--kems: "example" is not a KEM this release knows; it accepts'
                  ' ml-kem-1024, x-wing, xwing',
            ),
          ]) {
            await withDefaultSettingsFile(
              '${dir.path}/absent.yaml',
              () => expectRefused([...config, ...args], says),
            );
          }
        }
      },
    );

    test('with no settings file, no manager and no policy is refused', () async {
      await withDefaultSettingsFile(
        '${dir.path}/absent.yaml',
        () => expectRefused(
          ['-a', '@daemon'],
          'At least one of --managers and --policy-manager options must be supplied.',
        ),
      );
    });
  });

  group('Scenario: A --config that names no file', () {
    test('it is refused, naming --config and the path', () async {
      final String absent = '${dir.path}/absent.yaml';

      for (final List<String> args in [
        <String>[],
        ['-a', '@daemon', '-m', '@manager'],
      ]) {
        await expectRefused([
          '--config',
          absent,
          ...args,
        ], '--config: there is no file at $absent');
      }
    });
  });

  group('Given every setting of the file on the command line', () {
    List<String> everySetting() => [
      for (final SshnpdOption o in SshnpdOption.values)
        if (o.option.configKey != null)
          if (o.option is FlagOption)
            '--${o.option.argName}'
          else ...[
            '--${o.option.argName}',
            switch (o) {
              SshnpdOption.atsign => '@daemon',
              SshnpdOption.managers => '@manager',
              SshnpdOption.policyManager => '@policy',
              SshnpdOption.localSshdPort => '22',
              SshnpdOption.clientKeyCheckSecs => '0',
              SshnpdOption.sshClient => 'openssh',
              SshnpdOption.sshAlgorithm => 'ed25519',
              SshnpdOption.kems => 'ml-kem-1024',
              SshnpdOption.rootServer => 'localhost',
              SshnpdOption.permitOpen => 'localhost:22',
              SshnpdOption.storagePath => dir.path,
              _ => 'example',
            },
          ],
    ];

    test('a --config that is there is not said to be missing', () async {
      final SshnpdParams p = await SshnpdParams.fromArgs([
        '--config',
        write(managed),
        ...everySetting(),
      ]);
      expect(p.deviceAtsign, '@daemon');
    });

    test('a --config that names no file is still refused', () async {
      final String absent = '${dir.path}/absent.yaml';

      await expectRefused([
        '--config',
        absent,
        ...everySetting(),
      ], '--config: there is no file at $absent');
    });
  });

  group('Scenario: sshnpd needs no settings file at its default path', () {
    test('with no file there it takes the command line alone', () async {
      final SshnpdParams p = await withDefaultSettingsFile(
        '${dir.path}/absent.yaml',
        () => SshnpdParams.fromArgs(['-a', '@daemon', '-m', '@manager']),
      );
      expect(p.managerAtsigns, ['@manager']);
    });

    test('a file there is read', () async {
      final SshnpdParams p = await withDefaultSettingsFile(
        write(managed),
        () => SshnpdParams.fromArgs([]),
      );
      expect(p.managerAtsigns, ['@manager']);
    });
  });

  String overLineEnd(String file, int line) =>
      '$file: text in quotes must end on the line it starts on (line $line)';

  group('Scenario Outline: Text in quotes runs past the end of its line', () {
    test('/atsign/keys, read by sshnpd', () async {
      final String file = write(
        "atsign:\n  atsign: '@daemon'\n  keys: \"${dir.path}/absent\n"
        "  passphrase: $marker\"\n"
        "access:\n  managers: ['@manager']\n",
      );

      await expectRefused(['--config', file], overLineEnd(file, 3));
    });

    test(
      '/runtime/storage-path: refused before any storage is opened',
      () async {
        final String keys = write('{}', name: 'k.atKeys');
        final String file = write(
          "runtime:\n  storage-path: '${dir.path}/store\n"
          "atsign:\n  passphrase: $marker'\n",
        );
        int opened = 0;

        await expectLater(
          Sshnpd.fromCommandLineArgs(
            [
              '--config',
              file,
              ...['-a', '@daemon', '-m', '@manager', '-k', keys],
            ],
            atClientGenerator: (_) {
              opened++;
              throw StateError('storage is opened here');
            },
            version: 'test',
          ),
          throwsA(
            isA<SshnpdConfigurationError>().having(
              (e) => '${e.message}',
              'message',
              overLineEnd(file, 2),
            ),
          ),
        );
        expect(opened, 0);
      },
    );

    for (final (String row, String yaml, int line) in [
      (
        'an entry of a list',
        "$daemon"
            "access:\n  managers: ['@manager', '@other\n    $marker']\n",
        4,
      ),
      (
        'an entry of a block list',
        "$managed  permitopen:\n    - localhost:22\n"
            "    - \"localhost:1\n    $marker\"\n",
        7,
      ),
      ('a key', "$managed? \"a\n  $marker\"\n: 1\n", 5),
      (
        'a value in a map in a list',
        "$managed"
            "other:\n  - name: 'a\n\n      $marker'\n",
        6,
      ),
    ]) {
      test(row, () async {
        final String file = write(yaml);

        await expectRefused(['--config', file], overLineEnd(file, line));
      });
    }

    test('quoted text on one line is taken, whatever its line ends', () async {
      for (final String end in ['\n', '\r\n', '\r']) {
        final SshnpdParams p = await SshnpdParams.fromArgs([
          '--config',
          write(
            [
              'atsign:',
              '  atsign: "@daemon" # "a comment',
              '  passphrase: \'it\'\'s one line\'',
              'access:',
              '  managers: ["@manager"]',
              'ssh:',
              '  publickey-permissions: "no-pty"',
            ].join(end),
          ),
        ]);
        expect(p.passPhrase, "it's one line", reason: end.codeUnits.toString());
        expect(p.sshPublicKeyPermissions, 'no-pty');
      }
    });
  });

  group('Scenario: Text without quotes, or in a block, may run over lines', () {
    for (final (String row, String yaml) in [
      ('plain text', 'publickey-permissions: no-pty,\n    no-agent-forwarding'),
      (
        'a literal block',
        'publickey-permissions: |\n    no-pty, no-agent-forwarding',
      ),
      (
        'a folded block',
        'publickey-permissions: >-\n    no-pty,\n    no-agent-forwarding',
      ),
    ]) {
      test(row, () async {
        final SshnpdParams p = await SshnpdParams.fromArgs([
          '--config',
          write('${managed}ssh:\n  $yaml\n'),
        ]);

        expect(p.sshPublicKeyPermissions, 'no-pty,no-agent-forwarding');
      });
    }
  });

  group('Scenario: Spaces and newlines around a value are not part of it', () {
    test('the root server, the managers and the permit-open entries', () async {
      final SshnpdParams p = await SshnpdParams.fromArgs([
        '--config',
        write(
          '$daemon  root: " my.root.example "\n'
          "access:\n  managers: '@manager, @other'\n"
          "  permitopen: 'localhost:22, localhost:3389'\n",
        ),
      ]);
      expect(p.rootDomain, 'my.root.example');
      expect(p.managerAtsigns, ['@manager', '@other']);
      expect(p.permitOpen.split(',').map((e) => e.trim()), [
        'localhost:22',
        'localhost:3389',
      ]);
    });

    test('a proxy root server with a space before it', () async {
      final SshnpdParams p = await SshnpdParams.fromArgs([
        '--config',
        write(
          '$daemon  root: " proxy:my.proxy:64"\n'
          "access:\n  managers: ['@manager']\n",
        ),
      ]);
      expect(p.rootDomain, 'proxy:my.proxy:64');
    });

    test('the key permissions, written as a block', () async {
      final SshnpdParams p = await SshnpdParams.fromArgs([
        '--config',
        write(
          '${managed}ssh:\n'
          '  publickey-permissions: |\n    no-pty\n'
          '  ephemeral-permissions: |\n    PermitOpen="localhost:80"\n',
        ),
      ]);
      expect(p.sshPublicKeyPermissions, 'no-pty');
      expect(p.ephemeralPermissions, 'PermitOpen="localhost:80"');
    });
  });

  group('Given a space inside a value', () {
    test('a socket path with a space is taken from the file', () async {
      final SshnpdParams p = await SshnpdParams.fromArgs([
        '--config',
        write("$managed  permitopen: ['unix:/run/a b.sock']\n"),
      ]);
      expect(p.permitOpen, 'unix:/run/a b.sock');
    });
  });

  group('Scenario: The keys file the settings file names is not there', () {
    test('the error gives the path as the file writes it', () async {
      for (final String keys in [
        '${dir.path}/absent.atKeys',
        '~/absent.atKeys',
      ]) {
        final String file = write(
          "atsign:\n  atsign: '@daemon'\n  keys: $keys\n"
          "access:\n  managers: ['@manager']\n",
        );

        await expectLater(
          Sshnpd.fromCommandLineArgs(
            ['--config', file],
            atClientGenerator: (_) => throw StateError('no client is made'),
            version: 'test',
          ),
          throwsA(
            isA<ArgumentError>()
                .having(
                  (e) => e,
                  'error',
                  isNot(isA<SshnpdConfigurationError>()),
                )
                .having(
                  (e) => '${e.message}',
                  'message',
                  'Unable to find .atKeys file: $keys',
                ),
          ),
        );
      }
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
      await withDefaultSettingsFile(
        '${dir.path}/absent.yaml',
        () => expectRefused([], 'option "--atsign" is mandatory'),
      );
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
