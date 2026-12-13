import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/admin.dart';
import 'package:test/test.dart';

import '../harness/noports_harness.dart';
import '../sshnp/sshnp_mocks.dart';

void main() {
  group('Given a policy store whose atSign is @policy', () {
    const policy = '@policy';

    late Map<String, StreamController<AtNotification>> subscriptions;
    late PolicyServiceWithAtClient store;
    late List<Object> uncaught;
    late List<Map> events;

    /// Delivers [n] to every subscription whose regex matches its key, as
    /// at_client does.
    Future<void> deliver(AtNotification n) async {
      for (final MapEntry(key: regex, value: subscription)
          in subscriptions.entries) {
        if (RegExp(regex).hasMatch(n.key)) subscription.add(n);
      }
      await pumpEventQueue();
    }

    AtNotification groupChange(String id, UserGroup? group,
            {String from = policy, String operation = 'update'}) =>
        AtNotification(
          'group-$id',
          '$policy:$id.groups.policy.sshnp$from',
          from,
          policy,
          1,
          'key',
          true,
          value: group == null ? null : jsonEncode(group),
          operation: operation,
        );

    AtNotification groupValue(String id, String? value) => AtNotification(
          'group-$id',
          '$policy:$id.groups.policy.sshnp$policy',
          policy,
          policy,
          1,
          'key',
          true,
          value: value,
          operation: 'update',
        );

    AtNotification log(String? value, {String from = policy}) =>
        AtNotification(
          'log',
          '$policy:123.logs.policy.sshnp$from',
          from,
          policy,
          2,
          'key',
          true,
          value: value,
        );

    AtNotification heartbeat(String? value,
            {String from = '@daemon', String key = 'dev1.devices.policy.sshnp'}) =>
        AtNotification(
          'heartbeat',
          '$policy:$key$from',
          from,
          policy,
          3,
          'key',
          true,
          value: value,
        );

    UserGroup admins(String id) => UserGroup(
          id: id,
          name: 'admins',
          description: 'may reach dev1',
          userAtSigns: ['@alice'],
          daemonAtSigns: ['@daemon'],
          devices: [
            Device(name: 'dev1', permitOpens: ['localhost:22']),
          ],
          deviceGroups: [],
        );

    String policyLog(String clientAtsign) => jsonEncode({
          'daemon': '@daemon',
          'timestamp': 2,
          'payload': {
            'request': {
              'payload': {
                'daemonDeviceName': 'dev1',
                'daemonDeviceGroupName': '',
                'clientAtsign': clientAtsign,
              },
            },
            'response': {
              'payload': {
                'authorized': true,
                'message': 'ok',
                'permitOpen': ['localhost:22'],
              },
            },
          },
        });

    setUp(() async {
      registerFallbackValue(AtKey());
      subscriptions = {};
      uncaught = [];
      events = [];
      final atClient = MockAtClient();
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference());
      final notificationService = MockNotificationService();
      when(() => atClient.getCurrentAtSign()).thenReturn(policy);
      when(() => atClient.notificationService)
          .thenReturn(notificationService);
      when(
        () => notificationService.subscribe(
          regex: any(named: 'regex'),
          shouldDecrypt: any(named: 'shouldDecrypt'),
        ),
      ).thenAnswer(
        (invocation) => subscriptions
            .putIfAbsent(
              invocation.namedArguments[#regex] as String,
              () => StreamController<AtNotification>.broadcast(),
            )
            .stream,
      );
      when(
        () => atClient.getAtKeys(
          regex: any(named: 'regex'),
          sharedBy: any(named: 'sharedBy'),
        ),
      ).thenAnswer((_) async => []);

      store = PolicyServiceWithAtClient(atClient: atClient);
      final started = Completer<void>();
      unawaited(runZonedGuarded(() async {
        await store.init();
        store.eventStream.listen((e) => events.add(jsonDecode(e)));
        started.complete();
      }, (e, _) => uncaught.add(e)));
      await started.future;
    });

    test('when @policy notifies a group change, then the store holds the group',
        () async {
      await deliver(groupChange('7', admins('7')));

      expect(store.groups.keys, ['7']);
      expect(await store.getGroupsForUser('@alice'), hasLength(1));
      expect(uncaught, isEmpty);
    });

    test(
        'when another atSign notifies a group change, then the store is '
        'unchanged', () async {
      await deliver(groupChange('7', admins('7'), from: '@carol'));

      expect(store.groups, isEmpty);
      expect(await store.getGroupsForUser('@alice'), isEmpty);
      expect(uncaught, isEmpty);
    });

    test('when another atSign notifies a group delete, then the group stays',
        () async {
      await deliver(groupChange('7', admins('7')));
      expect(store.groups.keys, ['7'], reason: 'control: @policy added it');

      await deliver(
        groupChange('7', null, from: '@carol', operation: 'delete'),
      );

      expect(store.groups.keys, ['7']);
      expect(uncaught, isEmpty);
    });

    test(
        "when @policy notifies a change whose value isn't a group, then the "
        'store is unchanged and still takes the next change', () async {
      for (final value in [null, 'not json', '[]', '{"name": "admins"}']) {
        await deliver(groupValue('7', value));
      }

      expect(store.groups, isEmpty);
      await deliver(groupChange('8', admins('8')));
      expect(store.groups.keys, ['8']);
      expect(uncaught, isEmpty);
    });

    test(
        'when another atSign notifies a policy log, then no log event is '
        'raised', () async {
      await deliver(log(policyLog('@carol'), from: '@carol'));

      expect(events, isEmpty);
      expect(store.logEvents, isEmpty);

      await deliver(log(policyLog('@alice')));
      expect(events.map((e) => e['type']), ['PolicyCheck'],
          reason: "control: @policy's own log raises one");
      expect(uncaught, isEmpty);
    });

    test(
        'when a log or device heartbeat arrives with no value, a value that '
        "isn't JSON, or JSON missing what it should hold, then the store "
        'still takes the next group change', () async {
      for (final value in [null, 'not json', '[]', '{}', '{"payload": 1}']) {
        await deliver(log(value));
        await deliver(heartbeat(value));
      }

      await deliver(groupChange('7', admins('7')));
      expect(store.groups.keys, ['7']);
      expect(store.logEvents, isEmpty);
      expect(uncaught, isEmpty);
    });

    test(
        'when another atSign sends a device heartbeat, then a daemon event '
        'naming it is raised', () async {
      await deliver(
        heartbeat(jsonEncode({'devicename': 'dev1', 'deviceGroupName': ''})),
      );

      expect(events, hasLength(1));
      expect(events.single['type'], 'DaemonHeartbeat');
      expect(events.single['daemon'], '@daemon');
      expect(uncaught, isEmpty);
    });

    test("25 np_admin names a heartbeat's device from its key", () async {
      String names(String device) =>
          jsonEncode({'devicename': device, 'deviceGroupName': ''});
      const report = 'report.pump.devices.policy.sshnp';

      await deliver(heartbeat(names('Pump'), key: report));
      await deliver(heartbeat(names('valve'), key: report));
      await deliver(heartbeat(names('valve'), key: 'Pump.devices.policy.sshnp'));
      await deliver(
        heartbeat(names('pump'), key: 'report.valve.devices.policy.sshnp'),
      );

      expect(
        events.map((e) => e['deviceName']),
        ['pump', 'pump', 'pump', 'valve'],
      );
      expect(uncaught, isEmpty);
    });

    test(
        "when a heartbeat's key names no device, then its daemon event names"
        ' none, whatever its payload says', () async {
      await deliver(
        heartbeat(
          jsonEncode({'devicename': 'valve', 'deviceGroupName': ''}),
          key: '.devices.policy.sshnp',
        ),
      );

      expect(events, hasLength(1), reason: 'the subscription took the key');
      expect(events.single['deviceName'], isNull);
      expect(uncaught, isEmpty);
    });
  });

  group("Given the policy atSign's atServer holds a `cached:`, `public:` or"
      " shared key in the admin policy service's groups namespace", () {
    test('when PolicyServiceWithAtClient loads its groups, then it loads only'
        ' keys the policy atSign owns, unshared, and skips the rest with a'
        ' warning', () async {
      const policy = '@policy';
      const other = '@other';
      final harness = NoPortsHarness.create(atSigns: {policy, other});
      final policyClient = await harness.openClient(policy, namespace: 'sshnp');
      final otherClient = await harness.openClient(other, namespace: 'sshnp');
      String group(String id) => jsonEncode(UserGroup.empty(
            id: id,
            name: 'g$id',
            description: '',
          ));
      final remote = PutRequestOptions()..useRemoteAtServer = true;

      await policyClient.put(
        AtKey()
          ..key = '1'
          ..namespace = 'groups.policy.sshnp'
          ..sharedBy = policy,
        group('1'),
        putRequestOptions: remote,
      );
      final cached = await otherClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = '7'
            ..namespace = 'groups.policy.sshnp'
            ..sharedWith = policy
            ..sharedBy = other
            ..metadata = (Metadata()..ttr = 3600),
          value: group('7'),
        ),
        encryptValue: false,
      );
      expect(
        cached.notificationStatusEnum,
        NotificationStatusEnum.delivered,
        reason: 'notifying 7',
      );
      expect(
        await policyClient.put(
          AtKey.public('8', namespace: 'groups.policy.sshnp', sharedBy: policy)
              .build(),
          group('8'),
          putRequestOptions: remote,
        ),
        isTrue,
        reason: 'saving a public key',
      );
      expect(
        await policyClient.put(
          AtKey()
            ..key = '9'
            ..namespace = 'groups.policy.sshnp'
            ..sharedBy = policy
            ..sharedWith = other,
          group('9'),
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = false
            ..useRemoteAtServer = true,
        ),
        isTrue,
        reason: 'saving a shared key',
      );
      harness.server[policy].storeAsIs(
        '4.groups.policy.sshnp@other',
        group('4'),
      );

      final store = PolicyServiceWithAtClient(atClient: policyClient);
      final warnings = <String>[];
      store.logger.logger.level = Level.ALL;
      final subscription = store.logger.logger.onRecord
          .where((r) => r.level == Level.WARNING)
          .listen((r) => warnings.add(r.message));
      try {
        await store.init();
      } finally {
        await subscription.cancel();
      }

      expect(store.groups.keys, ['1']);
      for (final skipped in [
        'cached:@policy:7.groups.policy.sshnp@other',
        'public:8.groups.policy.sshnp@policy',
        '@other:9.groups.policy.sshnp@policy',
        '4.groups.policy.sshnp@other',
      ]) {
        expect(
          warnings.where(
            (w) => w.contains(skipped) && w.contains('owns, unshared'),
          ),
          isNotEmpty,
          reason: 'a warning naming $skipped',
        );
      }
    });
  });

  group('Given a policy store whose group-change notifications are refused',
      () {
    const policy = '@policy';
    late PolicyServiceWithAtClient store;
    late List<LogRecord> said;

    setUp(() {
      registerFallbackValue(AtKey());
      registerFallbackValue(
          NotificationParams.forDelete(AtKey.fromString('$policy:x$policy')));
      final atClient = MockAtClient();
      final notificationService = MockNotificationService();
      when(() => atClient.getCurrentAtSign()).thenReturn(policy);
      when(() => atClient.getPreferences()).thenReturn(AtClientPreference());
      when(() => atClient.notificationService).thenReturn(notificationService);
      when(() => atClient.put(any(), any(),
              putRequestOptions: any(named: 'putRequestOptions')))
          .thenAnswer((_) async => true);
      when(() => atClient.delete(any(),
              deleteRequestOptions: any(named: 'deleteRequestOptions')))
          .thenAnswer((_) async => true);
      when(() => notificationService.notify(any())).thenAnswer((_) async =>
          NotificationResult()
            ..atClientException =
                NamespaceKeyUnavailableException(policy, 'sshnp'));
      store = PolicyServiceWithAtClient(atClient: atClient);
      said = [];
      store.logger.logger.level = Level.ALL;
      final subscription = store.logger.logger.onRecord.listen(said.add);
      addTearDown(subscription.cancel);
    });

    const String why = '$policy has no post-quantum key, so nothing was sent'
        ' to it; this program does not allow legacy encryption'
        ' (--no-allow-legacy-encryption), so it does not send'
        ' with the encryption earlier releases use';

    test('when a group is created, changed and deleted, then each change says'
        ' at SHOUT that it was not sent, and why', () async {
      final group = await store
          .createUserGroup(UserGroup.empty(name: 'admins', description: ''));
      await store.updateUserGroup(group);
      await store.deleteUserGroup(group.id!);

      expect(
        [
          for (final r in said)
            if (r.level >= Level.WARNING) (r.level, r.message)
        ],
        [
          for (var i = 0; i < 3; i++)
            (
              Level.SHOUT,
              'Did not send $policy:1.groups.policy.sshnp$policy: $why',
            ),
        ],
      );
    });
  });
}
