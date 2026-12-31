import 'package:at_client/at_client.dart';
import 'package:noports_core/npp.dart'
    show
        Client,
        NPPCLIParamsDefaults,
        NppCache,
        NppClient,
        NppService,
        NppServiceDefaults;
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

  group('Given npp for a manager and a policy service holding a client', () {
    late NppCache cache;
    late NppClient npp;

    setUp(() async {
      final harness = NoPortsHarness.create(atSigns: {policy});
      cache = NppCache()
        ..putClient(Client(
          id: 'c1',
          name: 'Alice',
          atSign: '@alice',
          label: 'Old label',
          tags: ['old'],
        ));
      final service = NppService(
        atClient: await harness.openClient(
          policy,
          namespace: NppServiceDefaults.baseNamespace,
        ),
        nppCache: cache,
        managerAllowList: {policy},
        binariesVersion: '1.2.3',
        persistenceMethod: 'none',
        homeDirectory: harness.home.path,
      )..init();
      await service.start();
      // NOTE: its own enrollment, as the service holds the policy Atsign's
      // first client
      final enrolled = harness.server[policy].enroll(
        appName: 'npp',
        deviceName: 'laptop',
        namespaces: {'sshnp': 'rw'},
      );
      npp = NppClient(
        atClient: await harness.openClient(
          policy,
          namespace: NppServiceDefaults.baseNamespace,
          enrollment: enrolled,
        ),
        serverAtSign: policy,
        baseNameSpace: NppServiceDefaults.baseNamespace,
        domainNameSpace: NppServiceDefaults.domainNamespace,
      );
    });

    test('when it edits the client, then it reports success and the client'
        ' has the new label and tags', () async {
      final edited = await npp.edit(
        target: 'Client',
        id: 'c1',
        label: 'Build farm, rack 4',
        tags: ['prod'],
      );

      expect(edited, isTrue);
      expect(cache.clients.single.label, 'Build farm, rack 4');
      expect(cache.clients.single.tags, ['prod']);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('when it edits only the tags, then the client keeps its label',
        () async {
      await npp.edit(target: 'Client', id: 'c1', tags: ['prod']);

      expect(cache.clients.single.label, 'Old label');
      expect(cache.clients.single.tags, ['prod']);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('when it clears the label, then the client keeps its tags', () async {
      await npp.edit(target: 'Client', id: 'c1', clearLabel: true);

      expect(cache.clients.single.label, isNull);
      expect(cache.clients.single.tags, ['old']);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('when it gives empty tags, then the client keeps its label and has no'
        ' tags', () async {
      await npp.edit(target: 'Client', id: 'c1', tags: []);

      expect(cache.clients.single.label, 'Old label');
      expect(cache.clients.single.tags, isNull);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('when it both gives and clears the label, then it throws and the'
        ' client is unchanged', () async {
      await expectLater(
        npp.edit(target: 'Client', id: 'c1', label: 'New', clearLabel: true),
        throwsArgumentError,
      );
      expect(cache.clients.single.label, 'Old label');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('when its edit is refused, then it reports the refusal', () async {
      await expectLater(
        npp.edit(target: 'Client', id: 'nobody', label: 'New'),
        throwsA(contains('No Client with id nobody')),
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
