import 'dart:io';

import 'package:noports_core/sshnpd.dart';
import 'package:test/test.dart';

import 'default_settings_file.dart';

void main() {
  Future<SshnpdParams> resolve(String yaml, [List<String> args = const []]) {
    final Directory dir = Directory.systemTemp.createTempSync('sshnpd_cfg');
    addTearDown(() => dir.deleteSync(recursive: true));
    final File config = File('${dir.path}/sshnpd.yaml')
      ..writeAsStringSync(yaml);
    return SshnpdParams.fromArgs(['--config', config.path, ...args]);
  }

  Matcher refusedAsConfiguration([String? text]) => throwsA(
    isA<SshnpdConfigurationError>().having(
      (e) => '${e.message}',
      'message',
      text == null ? isNotEmpty : contains(text),
    ),
  );

  group('Given /etc/noports/sshnpd.yaml that does not resolve', () {
    test(
      'when it names no Atsign, then the daemon refuses its configuration',
      () async {
        await expectLater(
          resolve('atsign:\n  atsign:\naccess:\n  managers: ["@bob"]\n'),
          refusedAsConfiguration(),
        );
      },
    );

    test('when it names an Atsign but no manager and no policy Atsign, then the'
        ' daemon refuses its configuration', () async {
      await expectLater(
        resolve('atsign:\n  atsign: "@daemon"\n'),
        refusedAsConfiguration(
          'At least one of --managers and --policy-manager'
          ' options must be supplied.',
        ),
      );
    });

    test(
      'when it is not valid YAML, then the daemon refuses its configuration',
      () async {
        await expectLater(
          resolve('atsign: [unclosed\n  atsign: "@daemon\n'),
          refusedAsConfiguration(),
        );
      },
    );
  });

  group('Given options that do not resolve', () {
    test('when an option it does not have is given, then it is refused as'
        ' configuration', () async {
      await expectLater(
        resolve('', '-a @daemon -m @bob --no-such-option'.split(' ')),
        refusedAsConfiguration('--no-such-option'),
      );
    });

    test(
      'when the device name is invalid, then it is refused as configuration',
      () async {
        await expectLater(
          resolve('', '-a @daemon -m @bob -d not/valid'.split(' ')),
          refusedAsConfiguration(),
        );
      },
    );

    test('when --sshpublickey-permissions holds a newline, then it is refused'
        ' as configuration', () async {
      await expectLater(
        resolve('', ['-a', '@daemon', '-m', '@bob', '-S', 'a\nb']),
        refusedAsConfiguration(),
      );
    });

    test('when --permit-open holds a rule that can never permit, then it is'
        ' refused as configuration', () async {
      for (final String rule in [
        'ftp://host:21',
        'unix:/run/a/../b',
        'unix:/run/*',
      ]) {
        await expectLater(
          resolve('', [
            ...['-a', '@daemon', '-m', '@bob'],
            ...['--permit-open', 'host:22,$rule'],
          ]),
          refusedAsConfiguration('Invalid --permit-open entry'),
          reason: rule,
        );
      }
    });

    test('when --permit-open holds only valid rules, then it resolves',
        () async {
      final SshnpdParams p = await resolve('', [
        ...['-a', '@daemon', '-m', '@bob'],
        ...['--permit-open', 'host:22,unix:/run/a.sock'],
      ]);
      expect(p.permitOpen, 'host:22,unix:/run/a.sock');
    });

    test('when --kems names no ml-kem-1024, then it is refused as'
        ' configuration', () async {
      await expectLater(
        resolve('', '-a @daemon -m @bob --kems x-wing'.split(' ')),
        refusedAsConfiguration('a list must hold ml-kem-1024'),
      );
    });
  });

  group('Given the daemon started from its command line', () {
    const String noKeys = '/no/such/dir/@daemon_key.atKeys';

    Future<Sshnpd> start(List<String> args) => withDefaultSettingsFile(
      noSettingsFile,
      () => Sshnpd.fromCommandLineArgs(
        [...args, '-k', noKeys],
        atClientGenerator: (_) => throw StateError('no client is made'),
        version: 'test',
      ),
    );

    Matcher refusedBeforeKeys(String text) => throwsA(
      isA<SshnpdConfigurationError>().having(
        (e) => '${e.message}',
        'message',
        allOf(contains(text), isNot(contains('Unable to find .atKeys'))),
      ),
    );

    test('when the device Atsign is invalid, then it is refused as'
        ' configuration before the keys file is looked for', () async {
      await expectLater(
        start(['-a', 'bad at sign', '-m', '@bob']),
        refusedBeforeKeys('invalid @sign'),
      );
    });

    test('when a manager Atsign is invalid, then it is refused as'
        ' configuration before the keys file is looked for', () async {
      await expectLater(
        start(['-a', '@daemon', '-m', 'bad manager']),
        refusedBeforeKeys('invalid @sign'),
      );
    });

    test('when the policy manager Atsign is invalid, then it is refused as'
        ' configuration before the keys file is looked for', () async {
      await expectLater(
        start(['-a', '@daemon', '-p', 'bad policy']),
        refusedBeforeKeys('invalid @sign'),
      );
    });

    test('when --root-server is invalid, then it is refused as configuration'
        ' before the keys file is looked for', () async {
      const Map<String, String> says = {
        'host:notaport': 'notaport is not a valid integer for root port',
        'host:0': '0 is not a valid integer for root port',
        'a:b:c:d': 'Invalid root domain: a:b:c:d',
        'a:b:c': 'expected proxy as the first',
      };
      for (final MapEntry(key: root, value: text) in says.entries) {
        await expectLater(
          start(['-a', '@daemon', '-m', '@bob', '--root-server', root]),
          refusedBeforeKeys(text),
          reason: root,
        );
      }
    });

    test('when --root-server is a host, a host and port or a proxy, then it'
        ' resolves', () async {
      for (final String root in ['root.atsign.wtf', 'vip.ve:64', 'proxy:h:64']) {
        final SshnpdParams p = await resolve('', [
          ...['-a', '@daemon', '-m', '@bob', '--root-server', root],
        ]);
        expect(p.rootDomain, root);
      }
    });

    test('when an error is already a configuration error, then it is not'
        ' wrapped again', () async {
      await expectLater(
        start(['-a', '@daemon', '-m', '@bob', '--no-such-option']),
        throwsA(
          isA<SshnpdConfigurationError>().having(
            (e) => '${e.message}',
            'message',
            allOf(contains('--no-such-option'), isNot(contains('Invalid arg'))),
          ),
        ),
      );
    });
  });

  group('Given a configuration that resolves', () {
    test('when the keys file it names does not exist, then the daemon refuses'
        ' with an ArgumentError that is not a configuration error', () async {
      await expectLater(
        withDefaultSettingsFile(
          noSettingsFile,
          () => Sshnpd.fromCommandLineArgs(
            '-a @daemon -m @bob -k /no/such/dir/@daemon_key.atKeys'.split(' '),
            atClientGenerator: (_) => throw StateError('no client is made'),
            version: 'test',
          ),
        ),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e, 'type', isNot(isA<SshnpdConfigurationError>()))
              .having(
                (e) => '${e.message}',
                'message',
                contains('Unable to find .atKeys file'),
              ),
        ),
      );
    });
  });
}
