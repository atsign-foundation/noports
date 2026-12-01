import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:noports_core/npt.dart';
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

  /// Asks [relay] for its namespaces through a relay selector, as a caller
  /// choosing a relay does, then runs an npt through it in the namespace
  /// the selector picks, as [callerEnrollment] when given; returns that
  /// namespace.
  Future<String> sessionThroughSelectedNamespace(
    NoPortsHarness harness, {
    FakeEnrollment? callerEnrollment,
  }) async {
    final echo = await startEchoServer();
    await harness.startDaemon(permitOpen: ['127.0.0.1:${echo.port}']);
    final atClient = await harness.openClient(
      client,
      namespace: DefaultArgs.namespace,
      enrollment: callerEnrollment,
    );
    final selector = RelaySelector(
      atClient: atClient,
      clientAtSign: client,
      sshnpdAtSign: NoPortsHarness.daemonAtSign,
      device: NoPortsHarness.device,
      rootDomain: 'test.invalid',
    );
    await selector.requestRelayIpAddress(relay.toAtsign());
    final namespace = await selector.namespaceFor(relay);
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
  });

  group('Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw"', () {
    test("22 A relay's port answer lists the namespaces it serves", () async {
      final harness = NoPortsHarness.create();
      await harness.startRelay(
        enrollment: relayEnrollment(harness, {
          'sshrvd': 'rw',
          'relays.sshnp': 'rw',
        }),
      );
      final echo = await startEchoServer();
      final daemon = await harness.startDaemon(
        permitOpen: ['127.0.0.1:${echo.port}'],
      );
      final List<Object?> listedToDaemon = [];
      final requests = daemon.atClient.notificationService
          .subscribe(regex: 'npt_request', shouldDecrypt: true)
          .listen(
            (n) => listedToDaemon.add(
              jsonDecode(n.value!)['payload']['relayNamespaces'],
            ),
          );
      addTearDown(requests.cancel);
      final atClient = await harness.openClient(
        client,
        namespace: DefaultArgs.namespace,
      );

      for (final namespace in ['sshrvd', 'relays.sshnp']) {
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
        final localPort = await npt.run();
        expect(await roundTrip(localPort, 'hello'), 'hello');
        await npt.close();
      }

      expect(
        receivedBy(harness, relay).where((k) => k.contains('.request_ports.')),
        [
          '$relay:harness.request_ports.sshrvd$client',
          '$relay:harness.request_ports.relays.sshnp$client',
        ],
      );
      expect(listedToDaemon, [
        ['sshrvd', 'relays.sshnp'],
        ['sshrvd', 'relays.sshnp'],
      ], reason: 'the caller passes the list on, whichever namespace it used');
    });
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
}
