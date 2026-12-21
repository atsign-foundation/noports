import 'package:at_client/at_client.dart';
import 'package:noports_core/npp.dart' show NPPCLIParamsDefaults, NppClient;
import 'package:test/test.dart';

import 'noports_harness.dart';

void main() {
  const policy = '@policy';
  const manager = '@manager';

  group('Given npp for a manager whose atServer refuses its requests to the'
      ' policy service', () {
    test('when it asks for the clients, then it reports the refusal and'
        ' returns', () async {
      final harness = NoPortsHarness.create(atSigns: {policy, manager});
      final enrolled = harness.server[manager].enroll(
        appName: 'npp',
        deviceName: 'laptop',
        namespaces: {'sshnp': 'rw'},
      );
      final atClient = await harness.openClient(
        manager,
        namespace: NPPCLIParamsDefaults.baseNamespace,
        enrollment: enrolled,
      );
      // NOTE: makes the shared key now, so the refusal below is the
      // request's own.
      await atClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'hello'
            ..sharedWith = policy
            ..namespace = NPPCLIParamsDefaults.baseNamespace,
          value: 'hello',
        ),
      );
      enrolled.namespaces['sshnp'] = 'r';
      final npp = NppClient(
        atClient: atClient,
        serverAtSign: policy,
        baseNameSpace: NPPCLIParamsDefaults.baseNamespace,
        domainNameSpace: NPPCLIParamsDefaults.domainNamespace,
      );

      await expectLater(
        npp.getAllClients().timeout(
          const Duration(seconds: 15),
          onTimeout: () => fail('npp is still waiting after 15 seconds'),
        ),
        throwsA(
          predicate(
            (e) =>
                '$e'.contains('is not authorized to notify key: $policy:') &&
                '$e'.contains('.npp.__rpcs.sshnp$manager'),
            'the atServer\'s refusal of the request',
          ),
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
