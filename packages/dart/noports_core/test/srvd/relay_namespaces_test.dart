import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:at_client/at_client.dart';
// ignore: implementation_imports
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srvd/isolates/types.dart';
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:test/test.dart';

import '../sshnp/sshnp_mocks.dart';

class FakeNotificationParams extends Fake implements NotificationParams {}

class FakeVerbBuilder extends Fake implements VerbBuilder {}

class MockRemoteSecondary extends Mock implements RemoteSecondary {}

class MockEnrollmentService extends Mock implements EnrollmentService {}

const sessionId = '7e55e551-0000-4000-8000-000000000018';

/// The relay's atServer as far as session locks go: an immutable record,
/// once written, refuses every later write of the same key.
class FakeLockStore {
  final Set<String> written = {};

  Future<String> update(UpdateVerbBuilder lock) async {
    final key = lock.atKey.toString();
    if (!written.add(key)) {
      throw AtException('Immutable records may not be updated');
    }
    return 'data:-1';
  }
}

/// An srvd whose port pairs come from nowhere and whose every atSign has an
/// atServer, recording the notifications it sends.
class _Relay extends SrvdImpl {
  _Relay({required super.atClient})
    : super(
        atSign: '@relay'.toAtsign(),
        homeDirectory: Directory.current.path,
        atKeysFilePath: Directory.current.path,
        managerAtsign: 'open',
        ipAddress: '127.0.0.1',
        logTraffic: false,
        verbose: false,
        bind443: false,
        localBindPort443: 0,
        signingKeyCheckInterval: Duration.zero,
      );

  final ReceivePort portPair = ReceivePort();

  @override
  Future<(PortPair, Isolate, SendPort)> spawnNewPortPairIsolate(
    SrvdSessionParams sessionParams,
  ) async => ((40001, 40002), Isolate.current, portPair.sendPort);

  @override
  Future<bool> validAtsign(String? atSign) async => true;
}

void main() {
  setUpAll(() {
    registerFallbackValue(FakeNotificationParams());
    registerFallbackValue(FakeVerbBuilder());
  });

  late List<NotificationParams> sent;
  late List<String> subscribed;

  /// A relay whose atClient authenticates as enrollment `e1` holding
  /// [grants], whose session locks go to [locks], and which has read its
  /// grants when [learnt]. [listEnrollments], when given, answers the
  /// relay's `enroll:list` instead; [retryInterval] and [grantsTimeout]
  /// replace how long it waits to read unreadable grants again, and for a
  /// read to answer.
  Future<_Relay> relay({
    Map<String, dynamic> grants = const {'sshrvd': 'rw', 'relays.sshnp': 'rw'},
    FakeLockStore? locks,
    Future<List<Enrollment>> Function()? listEnrollments,
    Duration? retryInterval,
    Duration? grantsTimeout,
    bool learnt = true,
  }) async {
    final atClient = MockAtClient();
    final notificationService = MockNotificationService();
    final enrollments = MockEnrollmentService();
    final remote = MockRemoteSecondary();
    final lockStore = locks ?? FakeLockStore();
    when(() => atClient.notificationService).thenReturn(notificationService);
    when(() => atClient.getCurrentAtSign()).thenReturn('@relay');
    when(() => atClient.enrollmentId).thenReturn('e1');
    when(() => atClient.enrollmentService).thenReturn(enrollments);
    when(() => atClient.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.executeVerb(any())).thenAnswer((i) {
      final verb = i.positionalArguments.first;
      if (verb is! UpdateVerbBuilder) {
        throw AtException('the test atServer answers only session locks');
      }
      return lockStore.update(verb);
    });
    when(
      () => enrollments.fetchEnrollmentRequests(
        enrollmentListParams: any(named: 'enrollmentListParams'),
      ),
    ).thenAnswer(
      (_) =>
          listEnrollments?.call() ??
          Future.value([
            Enrollment()
              ..enrollmentId = 'e1'
              ..namespace = grants,
          ]),
    );
    when(
      () => notificationService.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'),
      ),
    ).thenAnswer((i) {
      subscribed.add(i.namedArguments[#regex] as String);
      return const Stream<AtNotification>.empty();
    });
    when(
      () => notificationService.notify(
        any(),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        onSentToSecondary: any(named: 'onSentToSecondary'),
      ),
    ).thenAnswer((i) async {
      sent.add(i.positionalArguments.first as NotificationParams);
      return NotificationResult()
        ..notificationStatusEnum = NotificationStatusEnum.delivered;
    });
    final srvd = _Relay(atClient: atClient);
    if (retryInterval != null) {
      srvd.servedNamespacesRetryInterval = retryInterval;
    }
    if (grantsTimeout != null) srvd.ownGrantsTimeout = grantsTimeout;
    await srvd.init();
    addTearDown(srvd.portPair.close);
    addTearDown(srvd.stop);
    if (learnt) await srvd.learnServedNamespaces();
    return srvd;
  }

  /// Completes once [condition] holds, failing after two seconds.
  Future<void> until(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out');
      await Future.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() {
    sent = [];
    subscribed = [];
  });

  AtNotification notification(String key, String from, String value) =>
      AtNotification(
        'notif-id',
        '@relay:$key$from',
        from,
        '@relay',
        DateTime.now().millisecondsSinceEpoch,
        'key',
        true,
        value: value,
      );

  /// A session request from @alice to @bob's device [device], sent in
  /// [namespace], with [changes] made to its fields; a null change removes
  /// the field.
  AtNotification requestPorts({
    String device = 'pump',
    String namespace = 'sshrvd',
    bool multipleAcksOk = true,
    Map<String, Object?> changes = const {},
  }) => notification(
    '${device.isEmpty ? '' : '$device.'}request_ports.$namespace',
    '@alice',
    jsonEncode(
      {
        'sessionId': sessionId,
        'atSignA': '@alice',
        'atSignB': '@bob',
        'clientNonce': 'client nonce',
        'authenticateSocketA': false,
        'authenticateSocketB': false,
        'relayAuthMode': RelayAuthMode.escr.name,
        'relayAuthAesKey': 'relay auth key',
        'only443': false,
        'multipleAcksOk': multipleAcksOk,
        ...changes,
      }..removeWhere((_, value) => value == null),
    ),
  );

  /// A logging config for the session from [from], naming [device].
  AtNotification logging(String from, String device) => notification(
    'logging.$sessionId.$device.sessions.relays.sshnp',
    from,
    jsonEncode({
      'atSign': '@events',
      'topic': 'abc.events.logging.sshnp',
      'ttln': 60000,
    }),
  );

  AtNotification discover(String namespace) => notification(
    'discover_request.$namespace',
    '@alice',
    jsonEncode({
      'items': ['namespaces'],
    }),
  );

  String keyOf(NotificationParams params) => params.atKey.toString();

  /// Expects [params] to name its key in full, with no namespace for
  /// at_client to fold into the relay's own.
  void expectNamedInFull(NotificationParams params) {
    expect(params.atKey.metadata.namespaceAware, isFalse);
    expect(params.atKey.namespace, isNull);
  }

  group('Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw",'
      ' and a session a client asked for in "sshrvd", whose port request'
      ' named the device "pump"',
      () {
    test("18 The relay takes a session's logging config only from that"
        " session's daemon", () async {
      final srvd = await relay();
      await srvd.notificationHandler(requestPorts());
      expect(srvd.sessions[sessionId]!.deviceName, 'pump');

      await srvd.notificationHandler(logging('@alice', 'pump'));
      await srvd.notificationHandler(logging('@bob', 'valve'));
      expect(
        srvd.sessions[sessionId]!.eventLoggingConfig,
        isNull,
        reason: 'another Atsign, or another device, is ignored',
      );

      await srvd.notificationHandler(logging('@bob', 'pump'));
      expect(srvd.sessions[sessionId]!.eventLoggingConfig?.atSign, '@events');
    });
  });

  group('Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw"', () {
    test("19 A relay's discovery answer lists the namespaces it serves",
        () async {
      final srvd = await relay();

      await srvd.notificationHandler(discover('sshrvd'));

      expect(keyOf(sent.single), '@alice:discover_response.sshrvd@relay');
      expect(jsonDecode(sent.single.value!), {
        'namespaces': ['sshrvd', 'relays.sshnp'],
      });
    });

    test(
      'it answers a request in the namespace the request arrived in',
      () async {
        final srvd = await relay();

        await srvd.notificationHandler(requestPorts(namespace: 'relays.sshnp'));

        expect(keyOf(sent.single), '@alice:$sessionId.relays.sshnp@relay');
        expectNamedInFull(sent.single);
      },
    );

    test('its port answer lists both, whichever namespace the request came'
        ' in', () async {
      for (final namespace in ['sshrvd', 'relays.sshnp']) {
        sent.clear();
        final srvd = await relay();

        await srvd.notificationHandler(
          requestPorts(
            namespace: namespace,
            changes: {'sendJsonResponse': true},
          ),
        );

        expect(
          jsonDecode(sent.single.value!)['namespaces'],
          ['sshrvd', 'relays.sshnp'],
          reason: 'a request in $namespace',
        );
      }
    });
  });

  group('Given a relay enrolled with only "sshrvd:rw"', () {
    test('a discover answer lists "sshrvd" alone', () async {
      final srvd = await relay(grants: {'sshrvd': 'rw'});

      await srvd.notificationHandler(discover('sshrvd'));

      expect(jsonDecode(sent.single.value!), {
        'namespaces': ['sshrvd'],
      });
    });

    test('its port answer lists "sshrvd" alone', () async {
      final srvd = await relay(grants: {'sshrvd': 'rw'});

      await srvd.notificationHandler(
        requestPorts(changes: {'sendJsonResponse': true}),
      );

      expect(jsonDecode(sent.single.value!)['namespaces'], ['sshrvd']);
    });

    test('it ignores a session request in "relays.sshnp"', () async {
      final srvd = await relay(grants: {'sshrvd': 'rw'});

      await srvd.notificationHandler(requestPorts(namespace: 'relays.sshnp'));

      expect(srvd.sessions, isEmpty);
      expect(sent, isEmpty);
    });
  });

  group('Given a relay enrolled with only "relays.sshnp:rw"', () {
    test('it says no caller can find it', () async {
      final logged = <String>[];
      final previous = AtSignLogger.defaultLoggingHandler;
      AtSignLogger.defaultLoggingHandler = _Logged(logged);
      addTearDown(() => AtSignLogger.defaultLoggingHandler = previous);

      final srvd = await relay(grants: {'relays.sshnp': 'rw'});

      expect(srvd.servedNamespaces, ['relays.sshnp']);
      expect(logged, contains(endsWith('so no caller can find it')));
    });
  });

  group('Given a relay starting while its grants are slow to read', () {
    test('it listens for requests while it reads them', () async {
      final grantsRead = Completer<List<Enrollment>>();
      final srvd = await relay(
        learnt: false,
        listEnrollments: () => grantsRead.future,
      );

      final running = srvd.run();
      await pumpEventQueue();

      expect(subscribed, contains(SrvdImpl.subscriptionRegex));
      grantsRead.complete([
        Enrollment()
          ..enrollmentId = 'e1'
          ..namespace = {'sshrvd': 'rw', 'relays.sshnp': 'rw'},
      ]);
      await running;
      expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp']);
    });
  });

  group('Given a relay whose grants cannot be read', () {
    test('a discover answer lists "sshrvd" alone', () async {
      final atClient = MockAtClient();
      final notificationService = MockNotificationService();
      when(() => atClient.notificationService).thenReturn(notificationService);
      when(() => atClient.enrollmentId).thenReturn('e1');
      when(
        () => atClient.enrollmentService,
      ).thenThrow(StateError('EnrollmentService has not yet been set'));
      when(
        () => notificationService.notify(
          any(),
          checkForFinalDeliveryStatus: any(
            named: 'checkForFinalDeliveryStatus',
          ),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          onSentToSecondary: any(named: 'onSentToSecondary'),
        ),
      ).thenAnswer((i) async {
        sent.add(i.positionalArguments.first as NotificationParams);
        return NotificationResult();
      });
      final srvd = _Relay(atClient: atClient);
      await srvd.init();
      addTearDown(srvd.portPair.close);
      addTearDown(srvd.stop);

      await srvd.learnServedNamespaces();
      await srvd.notificationHandler(discover('sshrvd'));

      expect(jsonDecode(sent.single.value!), {
        'namespaces': ['sshrvd'],
      });
    });

    test('a read that does not answer is given up on', () async {
      final srvd = await relay(
        learnt: false,
        grantsTimeout: const Duration(milliseconds: 50),
        listEnrollments: () => Completer<List<Enrollment>>().future,
      );

      await srvd.learnServedNamespaces();

      expect(srvd.servedNamespaces, ['sshrvd']);
    });

    test('it reads them again until it can', () async {
      var reads = 0;
      final srvd = await relay(
        retryInterval: const Duration(milliseconds: 20),
        listEnrollments: () async {
          if (++reads == 1) throw AtException('enroll:list failed');
          return [
            Enrollment()
              ..enrollmentId = 'e1'
              ..namespace = {'sshrvd': 'rw', 'relays.sshnp': 'rw'},
          ];
        },
      );
      expect(srvd.servedNamespaces, ['sshrvd']);

      await until(() => srvd.servedNamespaces.length == 2);
      final readsOnceRead = reads;
      await Future.delayed(const Duration(milliseconds: 100));

      expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp']);
      expect(reads, readsOnceRead, reason: 'no read once they are read');
    });

    test('a stopped relay stops reading them', () async {
      var reads = 0;
      final srvd = await relay(
        retryInterval: const Duration(milliseconds: 20),
        listEnrollments: () async {
          reads++;
          throw AtException('enroll:list failed');
        },
      );

      await srvd.stop();
      final readsWhenStopped = reads;
      await Future.delayed(const Duration(milliseconds: 100));

      expect(reads, readsWhenStopped);
    });

    test(
      'a relay stopped while reading them does not read them again',
      () async {
        var reads = 0;
        final grantsRead = Completer<List<Enrollment>>();
        final srvd = await relay(
          learnt: false,
          retryInterval: const Duration(milliseconds: 20),
          listEnrollments: () {
            reads++;
            return grantsRead.future;
          },
        );

        final learning = srvd.learnServedNamespaces();
        await srvd.stop();
        grantsRead.completeError(AtException('enroll:list failed'));
        await learning;
        await Future.delayed(const Duration(milliseconds: 100));

        expect(reads, 1);
      },
    );
  });

  group('Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw",'
      ' answering in "relays.sshnp"', () {
    test('it refuses a request in "relays.sshnp" in "relays.sshnp"', () async {
      for (final changes in [
        {'clientNonce': null},
        {'only443': true},
        {
          'only443': true,
          'authenticateSocketA': true,
          'authenticateSocketB': true,
        },
      ]) {
        sent = [];
        final srvd = await relay();

        await srvd.notificationHandler(
          requestPorts(namespace: 'relays.sshnp', changes: changes),
        );

        expect(
          keyOf(sent.single),
          '@alice:nack.$sessionId.relays.sshnp@relay',
          reason: '$changes',
        );
        expectNamedInFull(sent.single);
      }
    });

    test('it answers a discover in "relays.sshnp" in "relays.sshnp"', () async {
      final srvd = await relay();

      await srvd.notificationHandler(discover('relays.sshnp'));

      expect(keyOf(sent.single), '@alice:discover_response.relays.sshnp@relay');
      expectNamedInFull(sent.single);
    });

    test('it needs write on each relay key shape to serve a namespace', () {
      expect(SrvdImpl.relayKeysIn('relays.sshnp'), [
        'device.request_ports.relays.sshnp',
        'device.auth_modes.relays.sshnp',
        'discover_request.relays.sshnp',
        'logging.session.device.sessions.relays.sshnp',
        'session.relays.sshnp',
        'nack.session.relays.sshnp',
        'discover_response.relays.sshnp',
        'session.session_mutexes.relays.sshnp',
      ]);
    });
  });

  group('Given a relay reading the keys it is sent', () {
    AtNotification sentAs(
      String key, {
      String from = '@alice',
      String to = '@relay',
    }) => AtNotification(
      'notif-id',
      key,
      from,
      to,
      DateTime.now().millisecondsSinceEpoch,
      'key',
      true,
      value: '{}',
    );

    test('the sender and recipient are compared folded', () async {
      final srvd = await relay();

      final fromFolded = srvd.relayKeyOf(
        sentAs('@relay:pump.request_ports.sshrvd@alice', from: '@Alice'),
      );
      final toFolded = srvd.relayKeyOf(
        sentAs('@relay:pump.request_ports.sshrvd@alice', to: '@Relay'),
      );

      expect(fromFolded?.messageType, 'request_ports');
      expect(toFolded?.topic, ['pump']);
    });

    test(
      'a relay namespace that does not end the key is not read as one',
      () async {
        final srvd = await relay();

        expect(
          srvd.relayKeyOf(
            sentAs('@relay:x.request_ports.sshrvd@alice.y@alice'),
          ),
          isNull,
        );
      },
    );

    test('a request or auth modes naming no device is well formed', () async {
      final srvd = await relay();

      for (final key in [
        '@relay:request_ports.sshrvd@alice',
        '@relay:auth_modes.sshrvd@alice',
        '@relay:request_ports.relays.sshnp@alice',
        '@relay:auth_modes.relays.sshnp@alice',
      ]) {
        expect(
          srvd.wellFormedRequest(sentAs(key), throwIfFalse: false),
          isTrue,
          reason: key,
        );
      }
    });

    test('a sessions message is well formed only as logging, naming a valid'
        ' device in "relays.sshnp"', () async {
      final srvd = await relay();

      for (final key in [
        '@relay:other.$sessionId.sessions.sshrvd@bob',
        '@relay:other.$sessionId.pump.sessions.relays.sshnp@bob',
        '@relay:logging.$sessionId.${'a' * 37}.sessions.relays.sshnp@bob',
      ]) {
        expect(
          srvd.wellFormedRequest(
            sentAs(key, from: '@bob'),
            throwIfFalse: false,
          ),
          isFalse,
          reason: key,
        );
      }
    });

    test('only a request naming one device gives a device name', () async {
      final srvd = await relay();

      expect(
        srvd.deviceNameFromRequestKey(
          sentAs('@relay:request_ports.sshrvd@alice'),
        ),
        isNull,
      );
      expect(
        srvd.deviceNameFromRequestKey(
          sentAs('@relay:pump.auth_modes.sshrvd@alice'),
        ),
        isNull,
      );
    });

    test(
      'a request naming no device starts a session with no device name',
      () async {
        final srvd = await relay();

        await srvd.notificationHandler(requestPorts(device: ''));

        expect(srvd.sessions[sessionId], isNotNull);
        expect(srvd.sessions[sessionId]!.deviceName, isNull);
      },
    );
  });

  group('Given an old and a new relay instance on one Atsign', () {
    test(
      '21 Old and new relay instances on one Atsign handle a request once',
      () async {
        final locks = FakeLockStore();
        final newInstance = await relay(locks: locks);
        // NOTE: the lock every release takes for a request in sshrvd.
        locks.written.add('$sessionId.session_mutexes.sshrvd@relay');

        await newInstance.notificationHandler(
          requestPorts(multipleAcksOk: false),
        );

        expect(newInstance.sessions[sessionId], isNull);
        expect(sent, isEmpty, reason: 'the instance holding the lock answers');
      },
    );

    test('a request in "relays.sshnp" is locked in "relays.sshnp"', () async {
      final locks = FakeLockStore();
      final srvd = await relay(locks: locks);

      await srvd.notificationHandler(
        requestPorts(namespace: 'relays.sshnp', multipleAcksOk: false),
      );

      expect(locks.written, {'$sessionId.session_mutexes.relays.sshnp@relay'});
      expect(srvd.sessions[sessionId], isNotNull);
    });
  });
}

/// Collects the message of every record logged.
class _Logged implements LoggingHandler {
  _Logged(this.messages);

  final List<String> messages;

  @override
  void call(LogRecord record) => messages.add(record.message);
}
