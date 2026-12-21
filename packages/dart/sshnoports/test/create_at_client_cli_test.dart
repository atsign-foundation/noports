import 'dart:io';

import 'package:at_auth/at_auth.dart' show retrofitSerializer;
import 'package:at_auth/at_auth_io.dart' show fileRetrofitSerializer;
import 'package:at_client/at_client.dart';
import 'package:at_client_cli/at_client_cli.dart'
    show ServiceFactoryWithNoOpSyncService;
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/utils.dart';
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/create_at_client_cli.dart';
import 'package:sshnoports/src/version.dart';
import 'package:test/test.dart';

class _MockAtClient extends Mock implements AtClient {}

_MockAtClient _clientWhoseAttempts(AtConnectionState Function() answer) {
  final client = _MockAtClient();
  final connection = AtConnection(
    atSign: '@alice',
    attempt: (_) async => answer(),
  );
  when(() => client.connection).thenReturn(connection);
  when(() => client.stop()).thenAnswer((_) async {});
  return client;
}

void main() {
  group('createAtClientCli', () {
    late Directory scratch;
    setUp(() {
      scratch = Directory.systemTemp.createTempSync('create_at_client_cli');
      retrofitSerializer = null;
    });
    tearDown(() {
      retrofitSerializer = null;
      scratch.deleteSync(recursive: true);
    });

    test('opens its keyfile so that programs sharing it retrofit it one at a'
        ' time', () async {
      await expectLater(
        createAtClientCli(
          atsign: '@alice',
          atKeysFilePath: path.join(scratch.path, 'no_such_key.atKeys'),
          atServiceFactory: ServiceFactoryWithNoOpSyncService(),
          storagePath: path.join(scratch.path, 'storage'),
          namespace: 'sshnp',
          appName: 'atsc.test',
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
          rootDomain: 'root.invalid',
        ),
        throwsA(anything),
        reason: 'there is no keyfile to open',
      );

      expect(
        retrofitSerializer,
        same(fileRetrofitSerializer),
        reason: 'the keyfile store is the one that serialises a retrofit',
      );
    });
  });

  group('cliPreference', () {
    test('names the app it is given, at this release\'s version', () {
      final preference = cliPreference(
        namespace: 'sshnp',
        rootDomain: 'root.example:1234',
        appName: 'atsc.sshnp',
        postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
      );

      expect(preference.atClientParticulars.appName, 'atsc.sshnp');
      expect(preference.atClientParticulars.appVersion, packageVersion);
      expect(
        preference.notificationReplay,
        const NotificationReplay.connect(),
        reason: 'nothing sent before the client connects is replayed',
      );
      expect(preference.namespace, 'sshnp');
      expect(preference.rootDomain, 'root.example');
      expect(preference.rootPort, 1234);
    });

    test('runs at the posture and with the KEMs its post-quantum options'
        ' give', () {
      for (final options in [
        PostQuantumOptions(allowLegacyEncryption: false),
        PostQuantumOptions(
          allowLegacyEncryption: true,
          kems: ['x-wing', 'ml-kem-1024'],
        ),
      ]) {
        final preference = cliPreference(
          namespace: 'sshnp',
          rootDomain: 'root.example',
          appName: 'atsc.sshnp',
          postQuantum: options,
        );
        final made = options.preference();

        expect(preference.posture.writesPqByDefault, isTrue);
        expect(preference.disallowLegacyEncryption,
            !options.allowLegacyEncryption);
        expect(preference.allowLegacyCryptoFallback,
            options.allowLegacyEncryption);
        expect(preference.keyEstablishmentAlgorithms, options.kems);
        expect(preference.sealsToKeyAlgorithms, options.kems);
        expect(preference.rolloutDifferencesFrom(made), isEmpty);
      }
    });
  });

  group('cliParticulars', () {
    test('names the app it is given, at this release\'s version', () {
      final particulars = cliParticulars('atsc.npt');

      expect(particulars.appName, 'atsc.npt');
      expect(particulars.appVersion, packageVersion);
    });
  });

  group('onlineOrThrow', () {
    test('returns once the client is online', () async {
      final client = _clientWhoseAttempts(() => AtConnectionState.online());
      await onlineOrThrow(
        client,
        '@alice',
        const Duration(seconds: 1),
        rootDomain: 'root.example',
      );
      verifyNever(() => client.stop());
    });

    test(
        'a refusal on a device that has been online before is an '
        'authentication failure carrying the atServer\'s reason', () async {
      final client = _clientWhoseAttempts(
        () => AtConnectionState.refused(
          AtConnectionCause.revoked,
          error: 'AT0027: enrollment_id is revoked',
        ),
      );
      await expectLater(
        onlineOrThrow(
          client,
          '@alice',
          const Duration(seconds: 15),
          rootDomain: 'root.example',
        ),
        throwsA(
          isA<UnAuthenticatedException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('refused it (revoked)'),
              contains('AT0027: enrollment_id is revoked'),
            ),
          ),
        ),
      );
      verify(() => client.stop()).called(1);
    });

    test('still offline after the budget is a connectivity failure', () async {
      final client = _clientWhoseAttempts(
        () => AtConnectionState.offline(
          AtConnectionCause.unreachable,
          error: 'Connection refused',
        ),
      );
      await expectLater(
        onlineOrThrow(
          client,
          '@alice',
          const Duration(seconds: 1),
          rootDomain: 'root.example',
        ),
        throwsA(
          isA<SecondaryServerConnectivityException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('within 1 seconds'),
              contains('offline (unreachable): Connection refused'),
            ),
          ),
        ),
      );
      verify(() => client.stop()).called(1);
    });

    test(
        'An atSign with no atServer in the atDirectory is reported as not'
        ' found: when the atDirectory has no atServer for an atSign this'
        ' device has opened before, then it is reported as not found, not'
        ' as unreachable', () async {
      final client = _clientWhoseAttempts(
        () => AtConnectionState.offline(AtConnectionCause.noAtServer),
      );
      await expectLater(
        onlineOrThrow(
          client,
          '@alice',
          const Duration(seconds: 15),
          rootDomain: 'root.example',
        ),
        throwsA(
          isA<SecondaryNotFoundException>().having(
            (e) => e.message,
            'message',
            '@alice is not in the atDirectory at root.example: check the'
                ' atSign, and that it has been activated',
          ),
        ),
      );
      verify(() => client.stop()).called(1);
    });
  });
}
