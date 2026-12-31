import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:noports_core/npt.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

void main() {
  const relay = NoPortsHarness.relayAtSign;
  const client = NoPortsHarness.clientAtSign;

  /// The relay's own enrollment, holding [grants].
  FakeEnrollment relayEnrollment(
    NoPortsHarness harness,
    Map<String, String> grants,
  ) => harness.server[relay].enroll(
    appName: 'noports',
    deviceName: 'relay',
    namespaces: grants,
  );

  /// The `enroll:fetch` commands [enrollment]'s connections have sent.
  int grantsFetches(NoPortsHarness harness, FakeEnrollment enrollment) => [
    for (final c in harness.server.connections)
      if (c.enrollment == enrollment)
        for (final command in c.commands)
          if (command.startsWith('enroll:fetch')) command,
  ].length;

  /// The `monitor` commands [enrollment]'s connections have sent.
  int monitors(NoPortsHarness harness, FakeEnrollment enrollment) => [
    for (final c in harness.server.connections)
      if (c.enrollment == enrollment)
        for (final command in c.commands)
          if (command.startsWith('monitor')) command,
  ].length;

  /// A relay selector for [atClient] whose latency measurement gives each
  /// relay 1 ms, counting each measurement in [measured].
  _ReportRecordingSelector selectorFor(AtClient atClient, List<int> measured) =>
      _ReportRecordingSelector(
        atClient: atClient,
        clientAtSign: client,
        sshnpdAtSign: NoPortsHarness.daemonAtSign,
        device: NoPortsHarness.device,
        rootDomain: 'test.invalid',
        latencyMeasurer: (ipMap) async {
          measured.add(ipMap.length);
          return {for (final relay in ipMap.keys) relay: 1};
        },
      );

  /// Asks [relay] for its namespaces as a client does, returning the list
  /// its discovery answer gave.
  Future<List<String>?> listed(NoPortsHarness harness) async {
    final selector = selectorFor(
      await harness.openClient(client, namespace: DefaultArgs.namespace),
      [],
    );
    await selector.requestRelayIpAddress(relay.toAtsign());
    return selector.advertisedNamespaces[relay.toAtsign()];
  }

  /// The keys of the notifications [atSign]'s atServer has received.
  List<String> receivedBy(NoPortsHarness harness, String atSign) => [
    for (final n in harness.server[atSign].received) n.key,
  ];

  /// Sends [message] into the tunnel at [localPort] and returns what comes
  /// back, failing if it hasn't all come back within 10 seconds.
  Future<String> roundTrip(int localPort, String message) async {
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      localPort,
    );
    addTearDown(socket.destroy);
    final received = StringBuffer();
    final gotAll = Completer<void>();
    socket.listen((bytes) {
      received.write(utf8.decode(bytes));
      if (received.length >= message.length && !gotAll.isCompleted) {
        gotAll.complete();
      }
    });
    socket.write(message);
    await gotAll.future.timeout(const Duration(seconds: 10));
    return received.toString();
  }

  /// Starts the daemon, then chooses [relay] through a relay selector, as a
  /// caller choosing among relays does, on the client's latency and the
  /// daemon's report of its own; then runs an npt through it in the
  /// namespace the selector picks, as [callerEnrollment] when given; returns
  /// that namespace.
  Future<String> sessionThroughSelectedNamespace(
    NoPortsHarness harness, {
    FakeEnrollment? callerEnrollment,
  }) async {
    final atClient = await harness.openClient(
      client,
      namespace: DefaultArgs.namespace,
      enrollment: callerEnrollment,
    );
    final echo = await startEchoServer();
    await harness.startDaemon(permitOpen: ['127.0.0.1:${echo.port}']);
    final selector = selectorFor(atClient, []);
    expect(
      await selector.selectBestRelay(rvAtSigns: [relay.toAtsign()]),
      relay,
    );
    expect(selector.deviceReports, [
      containsPair(relay, greaterThanOrEqualTo(0)),
    ], reason: "the choice used the daemon's measurement of the relay");
    final namespace = selector.namespaceFor(relay);
    final npt = Npt.create(
      params: NptParams(
        clientAtSign: client,
        sshnpdAtSign: NoPortsHarness.daemonAtSign,
        srvdAtSign: relay,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
        device: NoPortsHarness.device,
        localPort: 0,
        localHost: '127.0.0.1',
        inline: true,
        timeout: const Duration(seconds: 30),
        relayNamespace: namespace,
      ),
      atClient: atClient,
    );
    addTearDown(npt.close);
    final localPort = await npt.run();
    expect(await roundTrip(localPort, 'hello'), 'hello');
    return namespace;
  }

  late Duration limit;
  setUp(() => limit = ownGrantsLimit);
  tearDown(() => ownGrantsLimit = limit);

  /// Each way an atServer's answer to `enroll:fetch` fails, as a fault for
  /// [FakeAtSign.enrollFetchFault], with what the failure names after
  /// "Could not learn this <program>'s grants: ".
  final fetchFailures =
      <
        String,
        (({Duration delay, String? error, Object? namespace}), Matcher)
      >{
        'no answer': (
          (delay: const Duration(seconds: 2), error: null, namespace: null),
          contains(': its atServer gave no answer in '),
        ),
        'an error': (
          (delay: Duration.zero, error: 'the fetch failed', namespace: null),
          contains('the fetch failed'),
        ),
        'a record with no namespaces': (
          (delay: Duration.zero, error: null, namespace: null),
          endsWith('its record holds no namespaces'),
        ),
        'an access that is not text': (
          (delay: Duration.zero, error: null, namespace: {'sshrvd': 5}),
          endsWith('its record holds an access that is not text'),
        ),
      };

  const scenario19 = '19 A relay learns the namespaces it serves from its'
      ' own grants when it starts, and lists them';
  group(scenario19, () {
    test(scenario19, () async {
      for (final (held, grants) in [
        ('sshrvd:rw with relays.sshnp:rw', {
          'sshrvd': 'rw',
          'relays.sshnp': 'rw',
        }),
        ('sshrvd:rw with sshnp:rw', {'sshrvd': 'rw', 'sshnp': 'rw'}),
        ('primary keys', null),
      ]) {
        final harness = NoPortsHarness.create();
        final enrollment = grants == null
            ? harness.server[relay].primaryEnrollment
            : relayEnrollment(harness, grants);
        final srvd = await harness.startRelay(enrollment: enrollment);

        expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp'], reason: held);
        expect(
          await listed(harness),
          ['sshrvd', 'relays.sshnp'],
          reason: '$held: its discovery answer lists both',
        );
        expect(
          grantsFetches(harness, enrollment),
          grants == null ? 0 : 1,
          reason: '$held: keys recording no grants ask the atServer once;'
              ' primary keys ask nothing',
        );
      }
    });

    test('a relay whose keys record its grants does not ask its atServer',
        () async {
      final harness = NoPortsHarness.create();
      final enrollment = relayEnrollment(harness, {
        'sshrvd': 'rw',
        'relays.sshnp': 'rw',
      })..keysRecordGrants = true;
      final srvd = await harness.startRelay(enrollment: enrollment);

      expect(srvd.servedNamespaces, ['sshrvd', 'relays.sshnp']);
      expect(await listed(harness), ['sshrvd', 'relays.sshnp']);
      expect(
        grantsFetches(harness, enrollment),
        0,
        reason: 'grants the keys record answer',
      );
    });

    test('a relay whose grants do not write every relay key in "sshrvd" does'
        ' not start', () async {
      final harness = NoPortsHarness.create();
      final enrollment = relayEnrollment(harness, {'relays.sshnp': 'rw'});

      await expectLater(
        harness.startRelay(enrollment: enrollment),
        throwsA(
          isA<SshnpException>().having(
            (e) => '$e',
            'message',
            "This relay's enrollment cannot write"
                ' ${SrvdImpl.relayKeysIn('sshrvd').join(', ')}. A relay'
                ' needs sshrvd:rw.',
          ),
        ),
      );
      expect(harness.relay!.initialized, isFalse);
      expect(monitors(harness, enrollment), 0, reason: 'it serves nothing');
    });

    group('Given a relay enrolled with only "sshrvd:rw"', () {
      test('a session request in relays.sshnp never reaches it', () async {
        final harness = NoPortsHarness.create();
        final srvd = await harness.startRelay(
          enrollment: relayEnrollment(harness, {'sshrvd': 'rw'}),
        );
        final atClient = await harness.openClient(
          client,
          namespace: DefaultArgs.namespace,
        );

        Future<void> requestIn(String namespace, String sessionId) =>
            atClient.notificationService.notify(
              NotificationParams.forUpdate(
                AtKey()
                  ..key = 'harness.request_ports.$namespace'
                  ..sharedBy = client
                  ..sharedWith = relay
                  ..metadata = (Metadata()..namespaceAware = false),
                value: jsonEncode({
                  'sessionId': sessionId,
                  'atSignA': client,
                  'atSignB': NoPortsHarness.daemonAtSign,
                  'clientNonce': 'client nonce',
                  'authenticateSocketA': false,
                  'authenticateSocketB': false,
                  'only443': false,
                  'multipleAcksOk': true,
                }),
              ),
              waitForFinalDeliveryStatus: false,
              checkForFinalDeliveryStatus: false,
            );

        const inSshnp = '7e55e551-0000-4000-8000-000000000019';
        const inSshrvd = '7e55e551-0000-4000-8000-000000000119';
        await requestIn('relays.sshnp', inSshnp);
        await requestIn('sshrvd', inSshrvd);
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (!srvd.sessions.containsKey(inSshrvd) &&
            DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 50));
        }

        expect(srvd.sessions.keys, [
          inSshrvd,
        ], reason: 'the request in sshrvd, sent after it, is served');
      });
    });
  });

  group('Given a client on the new release choosing among several relays',
      () {
    test('20 A client choosing among several relays uses relays.sshnp only'
        ' when the chosen relay lists it', () async {
      final listing = NoPortsHarness.create();
      await listing.startRelay(
        enrollment: relayEnrollment(listing, {
          'sshrvd': 'rw',
          'relays.sshnp': 'rw',
        }),
      );
      expect(await sessionThroughSelectedNamespace(listing), 'relays.sshnp');
      final fromCaller = receivedBy(
        listing,
        relay,
      ).where((k) => k.endsWith(client) && k != '$relay:shared_key$client');
      expect(
        fromCaller,
        contains('$relay:harness.request_ports.relays.sshnp$client'),
      );
      expect(
        fromCaller.where((k) => !k.endsWith('.relays.sshnp$client')),
        ['$relay:discover_request.sshrvd$client'],
        reason:
            'all but the discover request, auth modes included, go in'
            ' relays.sshnp',
      );
      expect(
        receivedBy(listing, client).where(
          (k) => RegExp(
            '^$client:[0-9a-f-]{36}\\.relays\\.sshnp$relay\$',
          ).hasMatch(k),
        ),
        hasLength(1),
        reason: 'the reply comes in relays.sshnp',
      );
      expect(
        receivedBy(listing, client).where((k) => k.endsWith('sshrvd$relay')),
        ['$client:discover_response.sshrvd$relay'],
        reason: 'only the discover answer comes in sshrvd',
      );

      final notListing = NoPortsHarness.create();
      await notListing.startRelay(
        enrollment: relayEnrollment(notListing, {'sshrvd': 'rw'}),
      );
      expect(await sessionThroughSelectedNamespace(notListing), 'sshrvd');
      expect(
        receivedBy(
          notListing,
          relay,
        ).where((k) => k.contains('.request_ports.')),
        ['$relay:harness.request_ports.sshrvd$client'],
      );

      final narrowCaller = NoPortsHarness.create();
      await narrowCaller.startRelay(
        enrollment: relayEnrollment(narrowCaller, {
          'sshrvd': 'rw',
          'relays.sshnp': 'rw',
        }),
      );
      expect(
        await sessionThroughSelectedNamespace(
          narrowCaller,
          callerEnrollment: narrowCaller.server[client].enroll(
            appName: 'noports',
            deviceName: 'narrow',
            namespaces: {
              '${NoPortsHarness.device}.sshnp': 'rw',
              'sshrvd': 'rw',
            },
          ),
        ),
        'sshrvd',
        reason: "grants that don't write relays.sshnp keep it on sshrvd",
      );
    });
    test('it learns its grants from its keys when they record them, and'
        ' otherwise from its atServer', () async {
      for (final recorded in [true, false]) {
        final harness = NoPortsHarness.create();
        await harness.startRelay(
          enrollment: relayEnrollment(harness, {
            'sshrvd': 'rw',
            'relays.sshnp': 'rw',
          }),
        );
        final caller = harness.server[client].enroll(
          appName: 'noports',
          deviceName: 'caller',
          namespaces: {'sshnp': 'rw', 'sshrvd': 'rw'},
        )..keysRecordGrants = recorded;

        expect(
          await sessionThroughSelectedNamespace(
            harness,
            callerEnrollment: caller,
          ),
          'relays.sshnp',
          reason: 'keys recording grants: $recorded',
        );
        expect(
          grantsFetches(harness, caller),
          recorded ? 0 : 1,
          reason: 'keys recording grants: $recorded',
        );
      }
    });

    test('a client whose request for its grants fails stops before it'
        ' measures any relay, and says why', () async {
      for (final MapEntry(key: way, value: (fault, cause))
          in fetchFailures.entries) {
        final harness = NoPortsHarness.create();
        await harness.startRelay(
          enrollment: relayEnrollment(harness, {
            'sshrvd': 'rw',
            'relays.sshnp': 'rw',
          }),
        );
        ownGrantsLimit = const Duration(milliseconds: 500);
        final atClient = await harness.openClient(
          client,
          namespace: DefaultArgs.namespace,
        );
        harness.server[client].enrollFetchFault = fault;
        final measured = <int>[];
        final selector = selectorFor(atClient, measured);

        await expectLater(
          selector.selectBestRelay(rvAtSigns: [relay.toAtsign()]),
          throwsA(
            isA<SshnpException>().having(
              (e) => '$e',
              'message',
              allOf(
                startsWith("Could not learn this client's grants: "),
                cause,
              ),
            ),
          ),
          reason: way,
        );
        expect(measured, isEmpty, reason: '$way: no relay is measured');
        expect(
          receivedBy(harness, relay).where((k) => k.endsWith(client)),
          isNot(contains('$relay:discover_request.sshrvd$client')),
          reason: '$way: no relay is asked for its address',
        );
        expect(
          grantsFetches(harness, harness.server[client].firstEnrollment),
          1,
          reason: '$way: it asked its atServer',
        );
        ownGrantsLimit = limit;
      }
    });
  });


  const scenario44 = '44 A relay that cannot learn its grants does not start';
  group(scenario44, () {
    test(scenario44, () async {
      for (final MapEntry(key: way, value: (fault, cause))
          in fetchFailures.entries) {
        final harness = NoPortsHarness.create();
        ownGrantsLimit = const Duration(milliseconds: 500);
        harness.server[relay].enrollFetchFault = fault;
        final enrollment = relayEnrollment(harness, {
          'sshrvd': 'rw',
          'relays.sshnp': 'rw',
        });

        await expectLater(
          harness.startRelay(enrollment: enrollment),
          throwsA(
            isA<SshnpException>().having(
              (e) => '$e',
              'message',
              allOf(
                startsWith("Could not learn this relay's grants: "),
                cause,
              ),
            ),
          ),
          reason: '$way: it does not start, and says why',
        );
        expect(harness.relay!.initialized, isFalse, reason: way);
        expect(grantsFetches(harness, enrollment), 1, reason: way);
        expect(
          monitors(harness, enrollment),
          0,
          reason: '$way: it serves nothing',
        );
        ownGrantsLimit = limit;
      }
    });
  });
}

/// A [RelaySelector] that records each report of the daemon's latencies it
/// chooses a relay with.
class _ReportRecordingSelector extends RelaySelector {
  _ReportRecordingSelector({
    required super.atClient,
    required super.clientAtSign,
    required super.sshnpdAtSign,
    required super.device,
    required super.rootDomain,
    super.latencyMeasurer,
  });

  /// The daemon's latency reports this selector has chosen with.
  final List<Map<String, int>> deviceReports = [];

  @override
  Atsign lowestAverageLatency(
    Map<String, int> daemonLatencies,
    Map<String, int> clientLatencies,
  ) {
    deviceReports.add(daemonLatencies);
    return super.lowestAverageLatency(daemonLatencies, clientLatencies);
  }
}
