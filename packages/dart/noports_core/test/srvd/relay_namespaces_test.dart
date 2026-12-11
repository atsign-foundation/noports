import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:at_client/at_client.dart';
// ignore: implementation_imports
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_utils/at_logger.dart';
import 'package:fake_async/fake_async.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/noports_exception.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srvd/isolates/types.dart';
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:test/test.dart';

import '../common/own_grants_stub.dart';
import '../sshnp/sshnp_mocks.dart';

class FakeNotificationParams extends Fake implements NotificationParams {}

class FakeVerbBuilder extends Fake implements VerbBuilder {}

class MockRemoteSecondary extends Mock implements RemoteSecondary {}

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
  _Relay({required super.atClient, super.bind443 = false, this.onListen443})
    : super(
        atSign: '@relay'.toAtsign(),
        homeDirectory: Directory.current.path,
        atKeysFilePath: Directory.current.path,
        managerAtsign: 'open',
        ipAddress: '127.0.0.1',
        logTraffic: false,
        verbose: false,
        localBindPort443: 0,
        signingKeyCheckInterval: Duration.zero,
      );

  final ReceivePort portPair = ReceivePort();

  /// Called each time this relay starts its port-443 listener.
  final void Function()? onListen443;

  @override
  Future<(PortPair, Isolate, SendPort)> spawnNewSinglePortIsolate(
    String address,
    bool useTLS,
    int bindPort,
  ) async {
    onListen443?.call();
    return ((443, 443), Isolate.current, portPair.sendPort);
  }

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
  late int grantsReads;
  int? grantsReadsWhenSubscribed;
  late List<int> grantsReadsWhenListening443;

  /// A relay, not started, whose atClient authenticates as enrollment `e1`
  /// holding [grants], or on its Atsign's primary keys when [grants] is
  /// null; [readGrants], when given, answers each read of its enrollment
  /// record instead. Its session locks go to [locks]. With [bind443] it
  /// starts a port-443 listener when it starts.
  _Relay unstarted({
    bool bind443 = false,
    Map<String, dynamic>? grants = const {
      'sshrvd': 'rw',
      'relays.sshnp': 'rw',
    },
    Future<Enrollment?> Function()? readGrants,
    FakeLockStore? locks,
  }) {
    final atClient = MockAtClient();
    when(() => atClient.getPreferences()).thenReturn(AtClientPreference());
    final notificationService = MockNotificationService();
    final remote = MockRemoteSecondary();
    final lockStore = locks ?? FakeLockStore();
    when(() => atClient.notificationService).thenReturn(notificationService);
    when(() => atClient.getCurrentAtSign()).thenReturn('@relay');
    when(() => atClient.getRemoteSecondary()).thenReturn(remote);
    when(() => remote.executeVerb(any())).thenAnswer((i) {
      final verb = i.positionalArguments.first;
      if (verb is! UpdateVerbBuilder) {
        throw AtException('the test atServer answers only session locks');
      }
      return lockStore.update(verb);
    });
    if (grants != null || readGrants != null) {
      stubOwnGrantsRead(atClient, () {
        grantsReads++;
        return readGrants?.call() ??
            Future.value(Enrollment()..namespace = grants);
      });
    }
    when(
      () => notificationService.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'),
      ),
    ).thenAnswer((i) {
      grantsReadsWhenSubscribed ??= grantsReads;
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
    grantsReadsWhenListening443 = [];
    final srvd = _Relay(
      atClient: atClient,
      bind443: bind443,
      onListen443: () => grantsReadsWhenListening443.add(grantsReads),
    );
    addTearDown(srvd.portPair.close);
    addTearDown(srvd.stop);
    return srvd;
  }

  /// A relay as [unstarted] makes it, once [SrvdImpl.init] has run.
  Future<_Relay> relay({
    Map<String, dynamic>? grants = const {
      'sshrvd': 'rw',
      'relays.sshnp': 'rw',
    },
    FakeLockStore? locks,
  }) async {
    final srvd = unstarted(grants: grants, locks: locks);
    await srvd.init();
    return srvd;
  }

  /// Every record logged from now until the test ends.
  List<LogRecord> logged() {
    final records = <LogRecord>[];
    final previous = AtSignLogger.defaultLoggingHandler;
    AtSignLogger.defaultLoggingHandler = _Logged(records);
    addTearDown(() => AtSignLogger.defaultLoggingHandler = previous);
    return records;
  }

  setUp(() {
    sent = [];
    subscribed = [];
    grantsReads = 0;
    grantsReadsWhenSubscribed = null;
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

  /// Expects [params] to carry "relays.sshnp" as its namespace, which a
  /// post-quantum answer is sealed in, and not to be namespace-aware, so
  /// at_client does not fold it into the relay's own.
  void expectNamedInFull(NotificationParams params) {
    expect(params.atKey.metadata.namespaceAware, isFalse);
    expect(params.atKey.namespace, 'relays.sshnp');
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

  const scenario19 = '19 A relay learns the namespaces it serves from its'
      ' own grants when it starts, and lists them';
  group(scenario19, () {
    /// Grants that let a relay write every relay key in both namespaces,
    /// by name, with null standing for its Atsign's primary keys.
    const writingBoth = <String, Map<String, dynamic>?>{
      'sshrvd:rw with relays.sshnp:rw': {'sshrvd': 'rw', 'relays.sshnp': 'rw'},
      'sshrvd:rw with sshnp:rw': {'sshrvd': 'rw', 'sshnp': 'rw'},
      'primary keys': null,
    };

    test(scenario19, () async {
      for (final MapEntry(key: held, value: grants) in writingBoth.entries) {
        sent = [];
        final srvd = await relay(grants: grants);
        await srvd.run();

        await srvd.notificationHandler(discover('sshrvd'));
        await srvd.notificationHandler(requestPorts(namespace: 'relays.sshnp'));
        await srvd.notificationHandler(discover('sshrvd'));

        expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp'], reason: held);
        expect(
          [for (final p in sent) keyOf(p)],
          [
            '@alice:discover_response.sshrvd@relay',
            '@alice:$sessionId.relays.sshnp@relay',
            '@alice:discover_response.sshrvd@relay',
          ],
          reason: '$held: it serves both for its whole run',
        );
        for (final answer in [sent.first, sent.last]) {
          expect(
            jsonDecode(answer.value!),
            {
              'namespaces': ['sshrvd', 'relays.sshnp'],
            },
            reason: '$held: its discovery answer lists both',
          );
        }
      }
    });

    test('it learns its grants once, when it starts, before it serves'
        ' anything', () async {
      final srvd = unstarted();
      await srvd.init();
      expect(grantsReads, 1, reason: 'init learns the grants');
      expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp']);
      expect(subscribed, isEmpty);

      await srvd.run();
      await srvd.notificationHandler(discover('sshrvd'));
      await srvd.notificationHandler(requestPorts(namespace: 'relays.sshnp'));

      expect(subscribed, contains(SrvdImpl.subscriptionRegex));
      expect(
        grantsReadsWhenSubscribed,
        1,
        reason: 'the grants are learnt before it listens for anything',
      );
      expect(grantsReads, 1, reason: 'they are learnt once');
    });

    test('a relay on its primary keys reads no enrollment record', () async {
      final srvd = unstarted(grants: null);
      await srvd.init();

      expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp']);
      verifyNever(() => srvd.atClient.getLocalSecondary());
    });

    test('it serves nothing while it learns them', () async {
      final grantsRead = Completer<Enrollment?>();
      final srvd = unstarted(readGrants: () => grantsRead.future);

      final starting = srvd.init();
      await pumpEventQueue();
      await expectLater(srvd.run(), throwsStateError);
      expect(subscribed, isEmpty);

      grantsRead.complete(
        Enrollment()..namespace = {'sshrvd': 'rw', 'relays.sshnp': 'rw'},
      );
      await starting;
      expect(srvd.initialized, isTrue);
      expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp']);
    });

    group('Given grants that write every relay key in "sshrvd" and not'
        ' every one in "relays.sshnp"', () {
      /// The shout a relay gives when its grants do not write [keys].
      String sshrvdAlone(List<String> keys) =>
          "This relay's enrollment cannot write ${keys.join(', ')}, so it"
          ' serves sshrvd alone and logs no events for devices enrolled for'
          ' their own namespaces. Enrol it with relays.sshnp:rw as well as'
          ' sshrvd:rw.';

      test('it serves "sshrvd" alone, and says once, by default, which keys'
          ' its grants do not cover', () async {
        for (final (grants, notCovered) in [
          (
            {'sshrvd': 'rw'},
            SrvdImpl.relayKeysIn('relays.sshnp'),
          ),
          (
            {'sshrvd': 'rw', 'relays.sshnp': 'r'},
            SrvdImpl.relayKeysIn('relays.sshnp'),
          ),
          (
            {
              'session_mutexes.relays.sshnp': 'rw',
              'sshrvd': 'rw',
              'relays.sshnp': 'r',
            },
            [
              'device.request_ports.relays.sshnp',
              'device.auth_modes.relays.sshnp',
              'discover_request.relays.sshnp',
              'logging.session.device.sessions.relays.sshnp',
              'session.relays.sshnp',
              'nack.session.relays.sshnp',
              'discover_response.relays.sshnp',
            ],
          ),
        ]) {
          sent = [];
          final records = logged();
          final srvd = await relay(grants: grants);
          await srvd.run();
          await srvd.notificationHandler(discover('sshrvd'));

          expect(srvd.servedNamespaces, ['sshrvd'], reason: '$grants');
          expect(
            jsonDecode(sent.single.value!),
            {
              'namespaces': ['sshrvd'],
            },
            reason: '$grants: its discovery answer lists sshrvd alone',
          );
          final said = [
            for (final r in records)
              if (r.message.contains('cannot write')) r,
          ];
          expect(
            [for (final r in said) r.message],
            [sshrvdAlone(notCovered)],
            reason: '$grants: said once, naming the keys not covered',
          );
          expect(said.single.level, Level.SHOUT, reason: '$grants');
        }
      });

      test('it ignores messages in "relays.sshnp"', () async {
        final srvd = await relay(grants: {'sshrvd': 'rw'});

        await srvd.notificationHandler(requestPorts(namespace: 'relays.sshnp'));
        await srvd.notificationHandler(discover('relays.sshnp'));
        await srvd.notificationHandler(requestPorts());
        await srvd.notificationHandler(logging('@bob', 'pump'));

        expect(srvd.sessions.keys, [sessionId]);
        expect(
          [for (final p in sent) keyOf(p)],
          ['@alice:$sessionId.sshrvd@relay'],
          reason: 'only the request in sshrvd is answered',
        );
        expect(
          srvd.sessions[sessionId]!.eventLoggingConfig,
          isNull,
          reason: 'a logging config in relays.sshnp is ignored',
        );
      });
    });

    group('Given grants that do not write every relay key in "sshrvd"', () {
      test('it does not start, and names the keys its grants do not cover',
          () async {
        for (final (grants, notCovered) in [
          ({'relays.sshnp': 'rw'}, SrvdImpl.relayKeysIn('sshrvd')),
          (
            {'sshrvd': 'r', 'relays.sshnp': 'rw'},
            SrvdImpl.relayKeysIn('sshrvd'),
          ),
          (
            {'session_mutexes.sshrvd': 'rw', 'relays.sshnp': 'rw'},
            [
              for (final key in SrvdImpl.relayKeysIn('sshrvd'))
                if (key != 'session.session_mutexes.sshrvd') key,
            ],
          ),
        ]) {
          final srvd = unstarted(grants: grants);

          await expectLater(
            srvd.init(),
            throwsA(
              isA<SshnpException>().having(
                (e) => '$e',
                'message',
                "This relay's enrollment cannot write"
                    ' ${notCovered.join(', ')}. A relay needs sshrvd:rw.',
              ),
            ),
            reason: '$grants',
          );
          expect(srvd.initialized, isFalse, reason: '$grants');
          await expectLater(srvd.run(), throwsStateError, reason: '$grants');
          expect(subscribed, isEmpty, reason: '$grants: it serves nothing');
        }
      });
    });
  });

  const scenario44 = '44 A relay that cannot learn its grants does not start';
  group(scenario44, () {
    /// Each way a relay's request for its grants fails, with the cause it
    /// names after "Could not learn this relay's grants: ".
    final failures = <String, (Future<Enrollment?> Function(), String)>{
      'no answer': (
        () => Completer<Enrollment?>().future,
        'its atServer gave no answer in 10 seconds',
      ),
      'an error': (
        () async => throw AtClientException.message('the atServer refused'),
        'the atServer refused',
      ),
      'a record with no namespaces': (
        () async => Enrollment(),
        'Cannot read the grants of enrollment e1: its record holds no'
            ' namespaces',
      ),
      'an access that is not text': (
        () async => Enrollment()..namespace = {'sshrvd': 5},
        'Cannot read the grants of enrollment e1: its record holds an'
            ' access that is not text',
      ),
    };

    test(scenario44, () {
      for (final MapEntry(key: way, value: (read, cause))
          in failures.entries) {
        fakeAsync((async) {
          subscribed = [];
          final srvd = unstarted(readGrants: read, bind443: true);
          Object? failure;
          srvd.init().then((_) {}, onError: (Object e) {
            failure = e;
          });
          async.flushMicrotasks();
          if (way == 'no answer') {
            expect(failure, isNull, reason: 'it waits 10 seconds');
            async.elapse(const Duration(seconds: 10));
          }

          expect(
            failure,
            isA<SshnpException>().having(
              (e) => '$e',
              'message',
              "Could not learn this relay's grants: $cause",
            ),
            reason: '$way: it does not start, and says why',
          );
          expect(srvd.initialized, isFalse, reason: way);
          Object? running;
          srvd.run().then((_) {}, onError: (Object e) {
            running = e;
          });
          async.flushMicrotasks();
          expect(running, isStateError, reason: '$way: run refuses');
          expect(subscribed, isEmpty, reason: '$way: it serves nothing');
          expect(grantsReadsWhenListening443, isEmpty,
              reason: '$way: it starts no port-443 listener');
          expect(async.pendingTimers, isEmpty,
              reason: '$way: it starts no timer');
          expect(grantsReads, isPositive, reason: way);
        });
        grantsReads = 0;
      }
    });

    test('a relay starts its port-443 listener once it has learnt them',
        () async {
      final srvd = unstarted(bind443: true);

      await srvd.init();

      expect(grantsReadsWhenListening443, [1]);
    });

    test('a relay stopped while it learns them never serves', () async {
      final grantsRead = Completer<Enrollment?>();
      final srvd = unstarted(readGrants: () => grantsRead.future);

      final starting = srvd.init();
      await pumpEventQueue();
      await srvd.stop();
      grantsRead.completeError(
        AtClientException.message('the atServer refused'),
      );

      await expectLater(starting, throwsA(isA<SshnpException>()));
      await srvd.run();
      expect(subscribed, isEmpty);
      expect(grantsReads, 1);
    });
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
        final n = sentAs(key);
        expect(srvd.whyNotARequest(n, srvd.relayKeyOf(n)), isNull, reason: key);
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
        final n = sentAs(key, from: '@bob');
        expect(
          srvd.whyNotARequest(n, srvd.relayKeyOf(n)),
          isNotNull,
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

  group('srvd leaves alone a notification that is not one of its requests',
      () {
    AtNotification arriving(String key, String from, {String? value}) =>
        AtNotification(
          'notif-id',
          key,
          from,
          '@relay',
          DateTime.now().millisecondsSinceEpoch,
          'key',
          true,
          value: value,
        );

    /// What [srvd] logs for [n]: one warning naming its key and sender,
    /// nothing above a warning and no stack trace.
    Future<void> expectLeftAlone(
      _Relay srvd,
      AtNotification n,
      String why,
    ) async {
      srvd.logger.level = 'all';
      final records = <LogRecord>[];
      final listening = srvd.logger.logger.onRecord.listen(records.add);
      await srvd.notificationHandler(n);
      await listening.cancel();
      final atOrAboveWarning = [
        for (final r in records)
          if (r.level >= Level.WARNING) r,
      ];
      expect(atOrAboveWarning, hasLength(1), reason: n.key);
      expect(atOrAboveWarning.single.level, Level.WARNING, reason: n.key);
      expect(
        atOrAboveWarning.single.message,
        'Leaving ${n.key} from ${n.from} alone: $why',
        reason: n.key,
      );
      expect(
        records.where((r) => r.message.contains('Stack Trace')),
        isEmpty,
        reason: n.key,
      );
      expect(sent, isEmpty, reason: 'it sends no reply to ${n.key}');
      expect(srvd.sessions, isEmpty, reason: 'it starts no session');
    }

    test('The relay leaves alone a key that names no request it serves',
        () async {
      final srvd = await relay();
      const id = '2052ed22-f56d-486d-bf74-3ee0b563f3f0';
      const noRequest = 'its key names no request this relay handles';
      const noNamespace =
          'its key does not end in a relay namespace and its sender';
      for (final (n, why) in [
        (
          arriving(
            '@relay:$id.0.9eb284e5b633b13f.__ssenv.sshrvd@relay',
            '@relay',
          ),
          noRequest,
        ),
        (
          arriving(
            '@relay:$id.0.9eb284e5b633b13f.__ssenv.sshnp.sshrvd@relay',
            '@relay',
          ),
          noRequest,
        ),
        (
          arriving('@relay:hello.relays.sshnp@alice', '@alice', value: '{}'),
          noRequest,
        ),
        (
          arriving('@relay:x.sshrvd@bob', '@alice', value: '{}'),
          noNamespace,
        ),
        (
          arriving(
            '@relay:x.request_ports.sshrvd@alice.y@alice',
            '@alice',
            value: '{}',
          ),
          noNamespace,
        ),
        (
          arriving(
            '@relay:a.pump.request_ports.sshrvd@alice',
            '@alice',
            value: '{}',
          ),
          'its key has more labels than a request_ports has',
        ),
        (
          arriving(
            '@relay:other.$sessionId.sessions.sshrvd@bob',
            '@bob',
            value: '{}',
          ),
          'its sessions key is not one the relay serves',
        ),
      ]) {
        await expectLeftAlone(srvd, n, why);
      }

      await srvd.notificationHandler(requestPorts());
      expect(srvd.sessions.keys, [sessionId], reason: 'the next is served');
    });

    test('The relay leaves alone a request in a namespace it does not serve',
        () async {
      final srvd = await relay(grants: {'sshrvd': 'rw'});
      await srvd.run();
      expect(srvd.servedNamespaces, ['sshrvd']);
      sent = [];
      srvd.logger.level = 'all';
      final records = <LogRecord>[];
      final listening = srvd.logger.logger.onRecord.listen(records.add);

      final n = requestPorts(namespace: 'relays.sshnp');
      await srvd.notificationHandler(n);
      await listening.cancel();

      final atOrAboveWarning = [
        for (final r in records)
          if (r.level >= Level.WARNING) r,
      ];
      expect(atOrAboveWarning.map((r) => r.level), [Level.WARNING]);
      expect(
        atOrAboveWarning.single.message,
        'Ignoring ${n.key} from ${n.from}: this relay does not serve'
        ' relays.sshnp',
      );
      expect(sent, isEmpty);
      expect(srvd.sessions, isEmpty);
    });

    test('The relay refuses a request that has no content', () async {
      final srvd = await relay();

      for (final key in [
        'pump.request_ports.sshrvd',
        'pump.auth_modes.relays.sshnp',
        'discover_request.sshrvd',
        'logging.$sessionId.sessions.sshrvd',
      ]) {
        await expectLeftAlone(
          srvd,
          arriving('@relay:$key@alice', '@alice'),
          'it has no content',
        );
      }

      await srvd.notificationHandler(requestPorts());
      expect(srvd.sessions.keys, [sessionId], reason: 'the next is served');
    });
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

/// Collects every record logged.
class _Logged implements LoggingHandler {
  _Logged(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
}
