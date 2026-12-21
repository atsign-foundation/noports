import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart'
    show AtClient, AtsignString, PqPosture;
import 'package:noports_core/npt.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/utils.dart' show clientPostQuantumNamespaces;
import 'package:test/test.dart';

import 'noports_harness.dart';

void main() {
  const client = NoPortsHarness.clientAtSign;
  const daemon = NoPortsHarness.daemonAtSign;
  const relay = NoPortsHarness.relayAtSign;
  const device = NoPortsHarness.device;
  const other = 'other';
  const long = Timeout(Duration(seconds: 90));

  /// A client of [client] opened with preference namespace [namespace] at
  /// [posture], having published its post-quantum keys when the posture
  /// configures post-quantum providers.
  Future<AtClient> clientAt(
    NoPortsHarness harness,
    String namespace, {
    PqPosture posture = PqPosture.legacy,
  }) async {
    final atClient = await harness.openClient(
      client,
      namespace: namespace,
      posture: posture,
    );
    if (posture.configuresPqProviders) {
      for (final published in clientPostQuantumNamespaces) {
        expect((await atClient.ensureReachable(published)).isReachable, isTrue);
      }
    }
    return atClient;
  }

  /// An inline npt from [atClient] to [echo]'s port on [to].
  Npt nptTo(AtClient atClient, ServerSocket echo, {String to = device}) {
    final npt = Npt.create(
      params: NptParams(
        clientAtSign: client,
        sshnpdAtSign: daemon,
        srvdAtSign: relay,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
        device: to,
        localPort: 0,
        localHost: '127.0.0.1',
        inline: true,
        rootDomain: 'localhost:1',
        timeout: const Duration(seconds: 30),
        daemonPingTimeout: const Duration(seconds: 10),
      ),
      atClient: atClient,
    );
    addTearDown(npt.close);
    return npt;
  }

  /// An sshnp from [atClient] to [to] that sends its ssh public key.
  Future<SshnpDartPureImpl> sshnpTo(
    AtClient atClient, {
    String to = device,
  }) async => SshnpDartPureImpl(
    atClient: atClient,
    params: SshnpParams(
      clientAtSign: client,
      sshnpdAtSign: daemon,
      srvdAtSign: relay,
      device: to,
      remoteUsername: 'harness',
      sendSshPublicKey: true,
      rootDomain: 'localhost:1',
      daemonPingTimeout: const Duration(seconds: 10),
    ),
    identityKeyPair: await DartSshKeyUtil().generateKeyPair(
      identifier: 'client_send_names',
    ),
    logStream: null,
  );

  /// Sends [message] through the tunnel at [localPort] and returns what comes
  /// back.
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

  /// The names [to]'s atServer received from the client, leaving out the
  /// records that carry keys rather than messages.
  Set<String> namesAt(NoPortsHarness harness, String to) => {
    for (final n in harness.server[to].received)
      if (n.from == client &&
          !n.key.contains('.__ck.') &&
          !n.key.contains(':shared_key@'))
        n.key,
  };

  for (final namespace in ['sshnp', 'noports']) {
    for (final posture in [PqPosture.legacy, PqPosture.pqReady]) {
      final postureName = posture.configuresPqProviders ? 'pqReady' : 'legacy';
      test('a client whose preference namespace is "$namespace" sends every'
          ' message under its own name, at $postureName', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay(posture: posture);
        await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          posture: posture,
          addSshPublicKeys: true,
        );
        final atClient = await clientAt(harness, namespace, posture: posture);

        final selector = RelaySelector(
          atClient: atClient,
          clientAtSign: client,
          sshnpdAtSign: daemon,
          device: device,
          rootDomain: 'fake.atserver.test',
          latencyMeasurer: (servers) async => {
            for (final s in servers.keys) s: 1,
          },
        );
        await selector.requestRelayIpAddress(relay.toAtsign());
        expect(
          await selector.fetchDeviceLatencies({
            relay: {'ipaddr': '127.0.0.1', 'port': 1},
          }, timeout: const Duration(seconds: 20)),
          contains(relay),
          reason: 'the daemon answers the latency ask',
        );
        final npt = nptTo(atClient, echo);
        expect(await roundTrip(await npt.run(), 'named'), 'named');
        final sshnp = await sshnpTo(atClient);
        await sshnp.callInitialization();
        await harness.daemon!.stop();
        await sshnp.sendSshRequestToSshnpd();
        await Future<void>.delayed(const Duration(seconds: 1));

        expect(namesAt(harness, daemon), {
          '@bob:relay_latency_request.harness.sshnp@alice',
          '@bob:ping.harness.sshnp@alice',
          '@bob:npt_request.harness.sshnp@alice',
          '@bob:sshpublickey.harness.sshnp@alice',
          '@bob:ssh_request.harness.sshnp@alice',
        });
        expect(namesAt(harness, relay), {
          '@relay:discover_request.sshrvd@alice',
          '@relay:harness.request_ports.sshrvd@alice',
        });
        expect(atClient.getPreferences()!.namespace, namespace);
      }, timeout: long);
    }
  }

  test('building an npt or an sshnp leaves the client\'s preference namespace'
      ' as it was', () async {
    final harness = NoPortsHarness.create();
    final echo = await startEchoServer();
    final atClient = await clientAt(harness, 'noports');

    nptTo(atClient, echo);
    expect(atClient.getPreferences()!.namespace, 'noports');
    await sshnpTo(atClient);
    expect(atClient.getPreferences()!.namespace, 'noports');
  });

  group('one client shared by sessions to two devices, at preference'
      ' namespace "noports"', () {
    /// A harness with a wide daemon on [daemon] for [device] and another for
    /// [other], each permitted [echo]'s port and adding ssh public keys.
    Future<NoPortsHarness> twoDevices(ServerSocket echo) async {
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      for (final name in [device, other]) {
        await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          device: name,
          enrollment: harness.server[daemon].enroll(
            appName: 'noports',
            deviceName: name,
            namespaces: const {'sshnp': 'rw'},
          ),
          addSshPublicKeys: true,
        );
      }
      return harness;
    }

    test(
      'two npt sessions, both built before either runs, both open',
      () async {
        final echo = await startEchoServer();
        final harness = await twoDevices(echo);
        final atClient = await clientAt(harness, 'noports');

        final first = nptTo(atClient, echo);
        final second = nptTo(atClient, echo, to: other);
        final ports = await Future.wait([first.run(), second.run()]);

        expect(await roundTrip(ports[0], 'first'), 'first');
        expect(await roundTrip(ports[1], 'second'), 'second');
        expect(namesAt(harness, daemon), {
          '@bob:ping.harness.sshnp@alice',
          '@bob:npt_request.harness.sshnp@alice',
          '@bob:ping.other.sshnp@alice',
          '@bob:npt_request.other.sshnp@alice',
        });
      },
      timeout: long,
    );

    test('two sshnp, both built before either starts, both reach their'
        ' device', () async {
      final echo = await startEchoServer();
      final harness = await twoDevices(echo);
      final atClient = await clientAt(harness, 'noports');

      final first = await sshnpTo(atClient);
      final second = await sshnpTo(atClient, to: other);
      await Future.wait([
        first.callInitialization(),
        second.callInitialization(),
      ]);

      expect(namesAt(harness, daemon), {
        '@bob:ping.harness.sshnp@alice',
        '@bob:sshpublickey.harness.sshnp@alice',
        '@bob:ping.other.sshnp@alice',
        '@bob:sshpublickey.other.sshnp@alice',
      });
    }, timeout: long);
  });
}
