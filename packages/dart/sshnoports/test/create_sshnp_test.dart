import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:sshnoports/src/create_sshnp.dart';
import 'package:test/test.dart';

class MockAtClient extends Mock implements AtClient {}

void main() {
  late MockAtClient atClient;

  setUp(() {
    atClient = MockAtClient();
    when(() => atClient.enrollmentId).thenReturn('e1');
    when(() => atClient.getLocalSecondary())
        .thenThrow(StateError('no local secondary here'));
    final loggingHandler = AtSignLogger.defaultLoggingHandler;
    addTearDown(() => AtSignLogger.defaultLoggingHandler = loggingHandler);
  });

  SshnpParams paramsNaming(String relays) => SshnpParams(
        clientAtSign: '@alice',
        sshnpdAtSign: '@bob',
        srvdAtSign: relays,
      );

  group(
      '20 A client choosing among several relays uses relays.sshnp only when'
      ' the chosen relay lists it', () {
    test('a client whose user names one relay does not read its grants',
        () async {
      final sshnp = await createSshnp(
        paramsNaming('@relay'),
        atClient: atClient,
      );

      expect(sshnp.params.srvdAtSign, '@relay');
      expect(sshnp.params.relayNamespace, 'sshrvd');
      verifyNever(() => atClient.getLocalSecondary());
      verifyNever(() => atClient.enrollmentId);
    });

    test('a client choosing among several relays reads its grants first',
        () async {
      await expectLater(
        createSshnp(paramsNaming('@relay1,@relay2'), atClient: atClient),
        throwsA(
          isA<SshnpException>().having(
            (e) => '$e',
            'message',
            startsWith("Could not learn this client's grants: "),
          ),
        ),
      );
      verify(() => atClient.getLocalSecondary()).called(1);
    });
  });
}
