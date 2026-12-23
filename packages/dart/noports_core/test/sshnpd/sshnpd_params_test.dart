import 'dart:io';

import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/common/validation_utils.dart';
import 'package:noports_core/src/sshnpd/sshnpd_params.dart';
import 'package:test/test.dart';

void main() {
  group('test sshnpd params defaults', () {
    test(
      'require at least one of managers and policyManager options',
      () async {
        List<String> args = '-a @daemon'.split(' ');
        await expectLater(
          () => SshnpdParams.fromArgs(args),
          throwsA(TypeMatcher<ArgumentError>()),
        );
      },
    );
    test('just managers option supplied', () async {
      List<String> args = '-a @daemon -m @bob'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.managerAtsigns, ['@bob']);
    });
    test('just policyManager option supplied', () async {
      List<String> args = '-a @daemon -p @bob'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.policyManagerAtsign, '@bob');
      expect(p.managerAtsigns, []);
    });
    test('both managers and policyManager options supplied', () async {
      List<String> args = '-a @daemon -m @bob,@chuck -p @policy'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.deviceAtsign, '@daemon');
      expect(p.policyManagerAtsign, '@policy');
      expect(p.managerAtsigns, ['@bob', '@chuck']);
    });
    test('test permitOpen default without policyManager', () async {
      List<String> args = '-a @daemon -m @bob'.split(' ');
      SshnpdParams p = await SshnpdParams.fromArgs(args);
      expect(p.permitOpen, DefaultSshnpdArgs.permitOpen);
    });
    test('test permitOpen default with policyManager', () async {
      List<String> args = '-a @daemon -p @policy'.split(' ');
      SshnpdParams p = await SshnpdParams.fromArgs(args);
      expect(p.permitOpen, '*:*');
    });
    test('test permitOpen provided without policyManager', () async {
      final po = 'host1.sub.net:12345,host2.sub.net:34567,localhost:3000';
      List<String> args = '-a @daemon -m @bob --permit-open $po'.split(' ');
      SshnpdParams p = await SshnpdParams.fromArgs(args);
      expect(p.permitOpen, po);
    });
    test('test permitOpen provided with policyManager', () async {
      final po = 'host1.sub.net:12345,host2.sub.net:34567,localhost:3000';
      List<String> args = '-a @daemon -p @policy --permit-open $po'.split(' ');
      SshnpdParams p = await SshnpdParams.fromArgs(args);
      expect(p.permitOpen, po);
    });
    test('test strict mode default true when using policy service', () async {
      List<String> args = '-a @daemon -p @policy'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.strict, true);
    });
    test('test strict mode explicitly false when would default to true', () async {
      List<String> args = '-a @daemon -p @policy --no-strict'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.strict, false);
    });
    test('test strict mode default false when not using policy service', () async {
      List<String> args = '-a @daemon -m @bob'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.strict, false);
    });
    test('checks client enrollments every 10 seconds by default, and does not'
        ' require enrollment signatures', () async {
      final p = await SshnpdParams.fromArgs('-a @daemon -m @bob'.split(' '));
      expect(p.clientKeyCheckSecs, 10);
      expect(p.requireEnrollmentSignature, isFalse);
    });
    test('takes --client-key-check-secs, with 0 turning the check off',
        () async {
      for (final secs in [0, 1, 30]) {
        final p = await SshnpdParams.fromArgs(
          '-a @daemon -m @bob --client-key-check-secs $secs'.split(' '),
        );
        expect(p.clientKeyCheckSecs, secs);
      }
    });
    test('refuses a negative --client-key-check-secs', () async {
      await expectLater(
        () => SshnpdParams.fromArgs(
          '-a @daemon -m @bob --client-key-check-secs -1'.split(' '),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
    test('leaves unix sockets off unless --unix-sockets is given', () async {
      final off = await SshnpdParams.fromArgs('-a @daemon -m @bob'.split(' '));
      expect(off.unixSockets, isFalse);
      final on = await SshnpdParams.fromArgs(
        '-a @daemon -m @bob --unix-sockets'.split(' '),
      );
      expect(on.unixSockets, isTrue);
    });
    test('takes --require-enrollment-signature', () async {
      final p = await SshnpdParams.fromArgs(
        '-a @daemon -m @bob --require-enrollment-signature'.split(' '),
      );
      expect(p.requireEnrollmentSignature, isTrue);
    });
    test('test strict mode explicitly true when would default to false', () async {
      List<String> args = '-a @daemon -m @manager --strict'.split(' ');
      final p = await SshnpdParams.fromArgs(args);
      expect(p.strict, true);
    });
    test('joins the --sshpublickey-permissions values with commas', () async {
      final p = await SshnpdParams.fromArgs([
        ...'-a @daemon -m @bob -S no-pty'.split(' '),
        ...['-S', 'command="echo hi" , , no-X11-forwarding,'],
      ]);
      expect(
        p.sshPublicKeyPermissions,
        'no-pty,command="echo hi",no-X11-forwarding',
      );
    });
    test('refuses a --sshpublickey-permissions value holding a newline',
        () async {
      for (final String permissions in ['no-pty\nssh-ed25519 x', 'a\rb']) {
        await expectLater(
          () => SshnpdParams.fromArgs(
            [...'-a @daemon -m @bob -S'.split(' '), permissions],
          ),
          throwsA(isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            '--sshpublickey-permissions: $invalidSshKeyPermissionsMsg',
          )),
          reason: permissions,
        );
      }
    });
    test('passes a from option in --sshpublickey-permissions on to sshnpd',
        () async {
      final p = await SshnpdParams.fromArgs(
        [...'-a @daemon -m @bob -S'.split(' '), 'no-pty,FROM="10.0.0.0/8"'],
      );
      expect(p.sshPublicKeyPermissions, 'no-pty,FROM="10.0.0.0/8"');
    });
    test(
        'passes a from option in the config file\'s publickey-permissions on to sshnpd',
        () async {
      final Directory dir = Directory.systemTemp.createTempSync('sshnpd_cfg');
      addTearDown(() => dir.deleteSync(recursive: true));
      final File config = File('${dir.path}/sshnpd.yaml')
        ..writeAsStringSync(
          'ssh:\n'
          '  publickey-permissions:\n'
          '    - no-pty\n'
          '    - from="10.0.0.0/8"\n',
        );

      final p = await SshnpdParams.fromArgs(
        ['-a', '@daemon', '-m', '@bob', '--config', config.path],
      );
      expect(p.sshPublicKeyPermissions, 'no-pty,from="10.0.0.0/8"');
    });
    // TODO add unit tests for other mildly complicated options
    // device
    // storage-path
    // key-file
    // local-sshd-port
    // sshpublickey-permissions
  });
  group('Given the Dart daemon\'s post-quantum options', () {
    test('2a. Every program allows legacy unless started strict: when neither'
        ' option is given, then the daemon allows legacy encryption and runs'
        ' with ML-KEM-1024, then X-Wing', () async {
      final p = await SshnpdParams.fromArgs('-a @daemon -m @bob'.split(' '));
      expect(p.postQuantum.allowLegacyEncryption, isTrue);
      expect(p.postQuantum.kems, ['ml-kem-1024', 'x-wing']);
    });
    test('2a. Every program allows legacy unless started strict: when'
        ' --no-allow-legacy-encryption is given, then the daemon is strict',
        () async {
      final p = await SshnpdParams.fromArgs(
        '-a @daemon -m @bob --no-allow-legacy-encryption'.split(' '),
      );
      expect(p.postQuantum.allowLegacyEncryption, isFalse);
    });
    test('when both are given on the command line, then it takes them',
        () async {
      final p = await SshnpdParams.fromArgs(
        '-a @daemon -m @bob --allow-legacy-encryption --kems ml-kem-1024'
            .split(' '),
      );
      expect(p.postQuantum.allowLegacyEncryption, isTrue);
      expect(p.postQuantum.kems, ['ml-kem-1024']);
    });
    test('when both are given in the config file, then it takes them',
        () async {
      final Directory dir = Directory.systemTemp.createTempSync('sshnpd_cfg');
      addTearDown(() => dir.deleteSync(recursive: true));
      final File config = File('${dir.path}/sshnpd.yaml')
        ..writeAsStringSync(
          'runtime:\n'
          '  allow-legacy-encryption: true\n'
          '  kems: "x-wing,ml-kem-1024"\n',
        );
      final p = await SshnpdParams.fromArgs(
        ['-a', '@daemon', '-m', '@bob', '--config', config.path],
      );
      expect(p.postQuantum.allowLegacyEncryption, isTrue);
      expect(p.postQuantum.kems, ['x-wing', 'ml-kem-1024']);
    });
    group('when the config file says allow-legacy-encryption', () {
      Future<SshnpdParams> withFile(String value, List<String> args) async {
        final Directory dir = Directory.systemTemp.createTempSync('sshnpd_cfg');
        addTearDown(() => dir.deleteSync(recursive: true));
        final File config = File('${dir.path}/sshnpd.yaml')
          ..writeAsStringSync('runtime:\n  allow-legacy-encryption: $value\n');
        return SshnpdParams.fromArgs(
          ['-a', '@daemon', '-m', '@bob', '--config', config.path, ...args],
        );
      }

      test('2a. Every program allows legacy unless started strict: false in'
          ' its file makes the daemon strict', () async {
        final p = await withFile('false', []);
        expect(p.postQuantum.allowLegacyEncryption, isFalse);
      });
      test('an argument beats the file: --allow-legacy-encryption over false',
          () async {
        final p = await withFile('false', ['--allow-legacy-encryption']);
        expect(p.postQuantum.allowLegacyEncryption, isTrue);
      });
      test('an argument beats the file: --no-allow-legacy-encryption over true',
          () async {
        final p = await withFile('true', ['--no-allow-legacy-encryption']);
        expect(p.postQuantum.allowLegacyEncryption, isFalse);
      });
    });
    test('when --kems names no ml-kem-1024, then it refuses to start',
        () async {
      await expectLater(
        () => SshnpdParams.fromArgs(
          '-a @daemon -m @bob --kems x-wing'.split(' '),
        ),
        throwsA(isA<ArgumentError>().having((e) => '${e.message}', 'message',
            contains('a list must hold ml-kem-1024'))),
      );
    });
  });
  group('Given the Dart daemon\'s options', () {
    test('when an option it does not have is given, then the error names that'
        ' option', () async {
      await expectLater(
        () => SshnpdParams.fromArgs(
          '-a @daemon -m @bob --no-such-option'.split(' '),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('--no-such-option'),
          ),
        ),
      );
    });

    test('when an option it does not have is given beside --version, then the'
        ' error names that option', () async {
      await expectLater(
        () => SshnpdParams.fromArgs(['--no-such-option', '--version']),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('--no-such-option'),
          ),
        ),
      );
    });

    test('when a short option has its value attached, then it takes the value',
        () async {
      final p = await SshnpdParams.fromArgs(['-a@daemon', '-m@bob', '-ddev1']);
      expect(p.deviceAtsign, '@daemon');
      expect(p.managerAtsigns, ['@bob']);
      expect(p.device, 'dev1');
    });

    test('when a flag is given twice, then it is on', () async {
      final p = await SshnpdParams.fromArgs(
        '-a @daemon -m @bob -v -v'.split(' '),
      );
      expect(p.verbose, isTrue);
    });

    test('when a flag is given and then negated, then it is off', () async {
      final p = await SshnpdParams.fromArgs(
        '-a @daemon -m @bob -v --no-verbose'.split(' '),
      );
      expect(p.verbose, isFalse);
    });

    test('when the command line ends in --, then the options before it are'
        ' taken', () async {
      final p = await SshnpdParams.fromArgs('-a @daemon -m @bob --'.split(' '));
      expect(p.deviceAtsign, '@daemon');
    });

    test('when a word that is no option comes before the options, then the'
        ' error names that word', () async {
      await expectLater(
        () => SshnpdParams.fromArgs('stray -a @daemon -m @bob'.split(' ')),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains("'stray'"),
          ),
        ),
      );
    });
  });
  group('--ssh-client', () {
    Future<SshnpdParams> parsed(List<String> args, String yaml) async {
      final Directory dir = Directory.systemTemp.createTempSync('sshnpd_cfg');
      addTearDown(() => dir.deleteSync(recursive: true));
      final File config = File('${dir.path}/sshnpd.yaml')
        ..writeAsStringSync(yaml);
      return SshnpdParams.fromArgs(
        ['-a', '@daemon', '-m', '@bob', '--config', config.path, ...args],
      );
    }

    test('is null when neither the command line nor the config file gives it',
        () async {
      final p = await parsed([], 'ssh:\n  sshd-port: 22\n');
      expect(p.sshClient, isNull);
    });

    test('is the value the command line gives', () async {
      final p = await parsed(
        ['--ssh-client', 'dart'],
        'ssh:\n  sshd-port: 22\n',
      );
      expect(p.sshClient, SupportedSshClient.dart);
    });

    test('is the value the config file gives', () async {
      final p = await parsed([], 'ssh:\n  ssh-client: openssh\n');
      expect(p.sshClient, SupportedSshClient.openssh);
    });
  });
}
