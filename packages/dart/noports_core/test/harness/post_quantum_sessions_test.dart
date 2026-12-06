/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/at_client_mixins.dart' show ApkamSigning;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/npt.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/src/common/enrollment_signature.dart'
    show enrollmentSignatureField, signAndWrapRequest;
import 'package:noports_core/src/sshnp/util/srvd_channel/relay_messages.dart'
    show RelayResponse;
import 'package:noports_core/src/sshnp/util/sshnpd_channel/daemon_ping_record.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/srvd.dart' show Srvd;
import 'package:noports_core/utils.dart';
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

/// Keeps every log record it is handed.
class _Capturing implements LoggingHandler {
  _Capturing(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
}

/// The client programs a scenario outline names.
enum _Client { npt, sshnp }

void main() {
  const client = NoPortsHarness.clientAtSign;
  const daemon = NoPortsHarness.daemonAtSign;
  const relay = NoPortsHarness.relayAtSign;
  const pump = 'pump';
  const valve = 'valve';
  const long = Timeout(Duration(seconds: 120));
  const aesGcm = symmetricAesGcmCryptoProviderId;

  Map<String, String> narrow(String device) => {
    '$device.sshnp': 'rw',
    '$device.devices.policy.sshnp': 'rw',
    '$device.sessions.relays.sshnp': 'rw',
  };
  const wide = {'sshnp': 'rw'};
  const clientGrants = {'sshnp': 'rw', 'sshrvd': 'rw'};

  FakeEnrollment enroll(
    NoPortsHarness harness,
    String atSign,
    String deviceName,
    Map<String, String> grants,
  ) => harness.server[atSign].enroll(
    appName: 'noports',
    deviceName: deviceName,
    namespaces: grants,
  );

  /// A v6 daemon for [device] on [atSign], narrow or wide, permitted to open
  /// [echo]'s port and sshd's, managed by [managers], started with the flag
  /// when [flag]; at [posture] instead, with at_client's own KEMs, when given.
  Future<SshnpdImpl> v6Daemon(
    NoPortsHarness harness, {
    required ServerSocket echo,
    String atSign = daemon,
    String device = pump,
    bool narrowly = true,
    bool flag = false,
    List<String> managers = const [client],
    PqPosture? posture,
    void Function(SshnpdImpl daemon)? configure,
  }) => harness.startDaemon(
    permitOpen: ['127.0.0.1:${echo.port}', 'localhost:22'],
    atSign: atSign,
    device: device,
    enrollment: enroll(
      harness,
      atSign,
      device,
      narrowly ? narrow(device) : wide,
    ),
    managerAtsigns: managers,
    postQuantum: posture == null
        ? PostQuantumOptions(allowLegacyEncryption: flag)
        : null,
    posture: posture ?? PqPosture.legacy,
    addSshPublicKeys: true,
    configure: configure,
  );

  /// A v5 daemon for [device] on [atSign]: one at the legacy posture.
  Future<SshnpdImpl> v5Daemon(
    NoPortsHarness harness, {
    required ServerSocket echo,
    String atSign = daemon,
    String device = pump,
    List<String> managers = const [client],
  }) => harness.startDaemon(
    permitOpen: ['127.0.0.1:${echo.port}', 'localhost:22'],
    atSign: atSign,
    device: device,
    managerAtsigns: managers,
    enrollment: enroll(harness, atSign, device, narrow(device)),
    addSshPublicKeys: true,
  );

  /// A v6 client on [atSign], enrolled with [grants], its post-quantum
  /// start-up complete as the CLI clients complete it.
  Future<AtClient> v6Client(
    NoPortsHarness harness, {
    String atSign = client,
    required bool flag,
    Map<String, String> grants = clientGrants,
    List<String>? kems,
  }) async {
    final atClient = await harness.openClient(
      atSign,
      namespace: DefaultArgs.namespace,
      enrollment: enroll(harness, atSign, 'client', grants),
      postQuantum: PostQuantumOptions(
        allowLegacyEncryption: flag,
        kems: kems ?? PostQuantumOptions.defaultKems,
      ),
    );
    await completePostQuantumStartUp(
      atClient,
      program: 'client',
      publishes: clientPostQuantumNamespaces,
    );
    return atClient;
  }

  /// A v5 client on [atSign]: one at the legacy posture.
  Future<AtClient> v5Client(NoPortsHarness harness, {String atSign = client}) =>
      harness.openClient(
        atSign,
        namespace: DefaultArgs.namespace,
        enrollment: enroll(harness, atSign, 'v5client', clientGrants),
      );

  /// A v6 relay enrolled for "sshrvd" and "relays.sshnp", started with the
  /// flag when [flag].
  Future<SrvdImpl> v6Relay(NoPortsHarness harness, {bool flag = false}) =>
      harness.startRelay(
        enrollment: enroll(harness, relay, 'relay', {
          Srvd.namespace: 'rw',
          Srvd.sshnpNamespace: 'rw',
        }),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: flag),
      );

  /// An inline npt from [atClient] to [echo]'s port on [device] of
  /// [daemonAtSign], closed after the test.
  Npt nptTo(
    AtClient atClient,
    ServerSocket echo, {
    String daemonAtSign = daemon,
    String device = pump,
    String relayNamespace = Srvd.namespace,
  }) {
    final npt = Npt.create(
      params: NptParams(
        clientAtSign: atClient.getCurrentAtSign()!,
        sshnpdAtSign: daemonAtSign,
        srvdAtSign: relay,
        remoteHost: '127.0.0.1',
        remotePort: echo.port,
        device: device,
        localPort: 0,
        localHost: '127.0.0.1',
        inline: true,
        timeout: const Duration(seconds: 30),
        relayAuthMode: RelayAuthMode.escr,
        relayNamespace: relayNamespace,
      ),
      atClient: atClient,
    );
    addTearDown(npt.close);
    return npt;
  }

  /// An sshnp from [atClient] to [device] of [daemonAtSign] that sends its
  /// ssh public key, logging at info when [verbose].
  Future<SshnpDartPureImpl> sshnpTo(
    AtClient atClient, {
    String daemonAtSign = daemon,
    String device = pump,
    bool verbose = false,
  }) async => SshnpDartPureImpl(
    atClient: atClient,
    params: SshnpParams(
      clientAtSign: atClient.getCurrentAtSign()!,
      sshnpdAtSign: daemonAtSign,
      srvdAtSign: relay,
      device: device,
      sendSshPublicKey: true,
      remoteUsername: 'harness',
      verbose: verbose,
    ),
    identityKeyPair: await DartSshKeyUtil().generateKeyPair(
      identifier: 'pq-sessions',
    ),
    logStream: null,
  );

  /// Sends [message] into the tunnel at [localPort] and returns what comes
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

  /// Opens an npt session from [atClient] and checks it carries bytes.
  Future<void> sessionOpens(
    AtClient atClient,
    ServerSocket echo, {
    String daemonAtSign = daemon,
    String relayNamespace = Srvd.namespace,
  }) async {
    final npt = nptTo(
      atClient,
      echo,
      daemonAtSign: daemonAtSign,
      relayNamespace: relayNamespace,
    );
    expect(
      await roundTrip(await npt.run(), 'post-quantum session'),
      'post-quantum session',
      reason: 'the session opens',
    );
  }

  /// Sends a relay latency ask to [device] on [daemonAtSign] from [atClient],
  /// as a client choosing among relays does, and waits for its answer.
  Future<void> latencyAsk(
    AtClient atClient, {
    String daemonAtSign = daemon,
    String device = pump,
  }) async {
    final selector = RelaySelector(
      atClient: atClient,
      clientAtSign: atClient.getCurrentAtSign()!,
      sshnpdAtSign: daemonAtSign,
      device: device,
      rootDomain: 'fake.atserver.test',
      latencyMeasurer: (servers) async => {for (final s in servers.keys) s: 1},
    );
    expect(
      await selector.fetchDeviceLatencies({
        relay: {'ipaddr': '127.0.0.1', 'port': 1},
      }, timeout: const Duration(seconds: 20)),
      contains(relay),
      reason: 'the daemon answers the latency ask',
    );
  }

  /// What [to] has received from [from] named [type] for [device].
  List<FakeNotification> sent(
    NoPortsHarness harness,
    String from,
    String to,
    String type, {
    String device = pump,
  }) => [
    for (final n in harness.server[to].received)
      if (n.from == from && n.key == '$to:$type.$device.sshnp$from') n,
  ];

  Map<String, dynamic> appMetadataOf(FakeNotification n) =>
      Map<String, dynamic>.from(n.metadata!['appMetadata'] as Map);

  /// The kids of the key [atSign] publishes at [namespace].
  Set<String> kidsAt(NoPortsHarness harness, String atSign, String namespace) {
    final record = harness.server[atSign].recordAt(
      'public:__nskey.$namespace$atSign',
    );
    expect(record, isNotNull, reason: '$atSign publishes a key at $namespace');
    final Map envelope = jsonDecode(record!.value);
    final Map payload = jsonDecode(
      utf8.decode(
        base64Url.decode(base64Url.normalize(envelope['payload'] as String)),
      ),
    );
    return {for (final key in payload['keys'] as List) key['kid'] as String};
  }

  /// Checks that [n], received by [to] from another Atsign, was sealed to
  /// [to]'s key at [namespace]: the content key it names was conveyed to
  /// [to] sealed to that key.
  void sealedTo(
    NoPortsHarness harness,
    FakeNotification n,
    String to,
    String namespace,
  ) {
    final message = appMetadataOf(n);
    expect(message['providerId'], aesGcm, reason: '${n.key} is post-quantum');
    final conveyance = harness.server[to].received.lastWhere(
      (c) =>
          c.from == n.from &&
          c.key.contains('.__ck.') &&
          appMetadataOf(c)['ckKid'] == message['ckKid'],
    );
    final conveyed = appMetadataOf(conveyance);
    expect(
      conveyed['ns'],
      namespace,
      reason: "${n.key}'s content key is sealed to $to's key at $namespace",
    );
    expect(kidsAt(harness, to, namespace), contains(conveyed['nskeyKid']));
  }

  /// Checks that [n], written by an enrollment of [atSign] to [atSign]
  /// itself, was sealed to [atSign]'s key at [namespace].
  void sealedToOwn(
    NoPortsHarness harness,
    FakeNotification n,
    String atSign,
    String namespace,
  ) {
    final message = appMetadataOf(n);
    expect(message['providerId'], aesGcm, reason: '${n.key} is post-quantum');
    expect(
      message['ckNs'],
      namespace,
      reason: "${n.key} is sealed to $atSign's key at $namespace",
    );
    final record = harness.server[atSign].recordAt(
      '$atSign:${message['ckKid']}.__ck.$namespace$atSign',
    );
    expect(record, isNotNull, reason: 'its content key is filed there');
    final Map filed = record!.metadata['appMetadata'] as Map;
    expect(kidsAt(harness, atSign, namespace), contains(filed['nskeyKid']));
  }

  void legacy(FakeNotification n) => expect(
    appMetadataOf(n)['providerId'],
    legacyCryptoProviderId,
    reason: '${n.key} is sent with legacy encryption',
  );

  /// The records logged from now until the test ends, at info and above.
  List<LogRecord> logsFromStart() {
    final records = <LogRecord>[];
    final rootLevel = AtSignLogger.root_level;
    final handler = AtSignLogger.defaultLoggingHandler;
    addTearDown(() {
      AtSignLogger.root_level = rootLevel;
      AtSignLogger.defaultLoggingHandler = handler;
    });
    AtSignLogger.root_level = 'info';
    AtSignLogger.defaultLoggingHandler = _Capturing(records);
    return records;
  }

  /// Checks that [attempt] fails at once with the words of scenario 14 for
  /// [device] on [daemonAtSign].
  Future<void> stopsAtOnce(
    Future<void> Function() attempt, {
    String daemonAtSign = daemon,
    String device = pump,
  }) async {
    final watch = Stopwatch()..start();
    Object? thrown;
    try {
      await attempt();
    } catch (e) {
      thrown = e;
    }
    watch.stop();
    expect(
      thrown,
      isA<SshnpError>().having(
        (e) => '$e',
        'says',
        'Device "$device" on $daemonAtSign has no post-quantum key, so'
            ' nothing was sent to it; --allow-legacy-encryption allows the'
            ' session, sending with the encryption earlier releases use',
      ),
    );
    expect(
      watch.elapsed,
      lessThan(const Duration(seconds: 5)),
      reason: 'it does not wait for an answer',
    );
  }

  group('Client to daemon', () {
    group('11. A v6 client seals its session traffic to a v6 daemon\'s device'
        ' key', () {
      for (final narrowly in [true, false]) {
        final daemonRow = narrowly ? 'narrow' : 'wide';
        test('11. A v6 client seals its session traffic to a v6 daemon\'s'
            ' device key: $daemonRow, npt', () async {
          final harness = NoPortsHarness.create();
          final echo = await startEchoServer();
          await v6Relay(harness);
          await v6Daemon(harness, echo: echo, narrowly: narrowly);
          final alice = await v6Client(harness, flag: false);

          await latencyAsk(alice);
          await sessionOpens(alice, echo);

          for (final type in ['ping', 'relay_latency_request', 'npt_request']) {
            final received = sent(harness, client, daemon, type);
            expect(received, isNotEmpty, reason: 'the client sent its $type');
            for (final n in received) {
              sealedTo(harness, n, daemon, '$pump.sshnp');
            }
          }
        }, timeout: long);

        test('11. A v6 client seals its session traffic to a v6 daemon\'s'
            ' device key: $daemonRow, sshnp', () async {
          final harness = NoPortsHarness.create();
          final echo = await startEchoServer();
          await v6Relay(harness);
          await v6Daemon(harness, echo: echo, narrowly: narrowly);
          final alice = await v6Client(harness, flag: false);
          final sshnp = await sshnpTo(alice);

          await latencyAsk(alice);
          await sshnp.callInitialization();
          await expectLater(sshnp.run(), throwsA(isA<SshnpError>()));

          for (final type in [
            'ping',
            'relay_latency_request',
            'ssh_request',
            'sshpublickey',
          ]) {
            final received = sent(harness, client, daemon, type);
            expect(received, isNotEmpty, reason: 'the client sent its $type');
            for (final n in received) {
              sealedTo(harness, n, daemon, '$pump.sshnp');
            }
          }
          expect(
            sshnp.sshnpdChannel.errorReceived,
            startsWith('Failed to start up the daemon side'),
            reason:
                "the client read the daemon's answer, which says a test"
                ' process has no srv binary to start',
          );
        }, timeout: long);
      }
    });

    for (final program in _Client.values) {
      test(
        '12. With the flag, a v6 client reaches a v5 daemon: ${program.name}',
        () async {
          final harness = NoPortsHarness.create();
          final echo = await startEchoServer();
          await harness.startRelay();
          await v5Daemon(harness, echo: echo);
          final alice = await v6Client(harness, flag: true);

          final String type;
          switch (program) {
            case _Client.npt:
              type = 'npt_request';
              await sessionOpens(alice, echo);
            case _Client.sshnp:
              type = 'ssh_request';
              final sshnp = await sshnpTo(alice);
              await sshnp.callInitialization();
              await expectLater(sshnp.run(), throwsA(isA<SshnpError>()));
              expect(
                sshnp.sshnpdChannel.errorReceived,
                startsWith('Failed to start up the daemon side'),
                reason: "the client read the daemon's answer",
              );
          }
          final requests = sent(harness, client, daemon, type);
          expect(requests, hasLength(1));
          legacy(requests.single);
          legacy(sent(harness, client, daemon, 'ping').single);
        },
        timeout: long,
      );
    }

    test('13. With the flag, a v6 client reaches a v5 daemon whose Atsign has a'
        ' v6 daemon beside it', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await v5Daemon(harness, echo: echo);
      await v6Daemon(harness, echo: echo, device: valve, narrowly: false);
      kidsAt(harness, daemon, 'sshnp');
      final alice = await v6Client(harness, flag: true);

      await sessionOpens(alice, echo);

      final request = sent(harness, client, daemon, 'npt_request').single;
      legacy(request);
      expect(
        harness.server[daemon].received.where(
          (n) =>
              n.from == client &&
              n.key.contains('.__ck.') &&
              appMetadataOf(n)['ns'] == 'sshnp',
        ),
        isEmpty,
        reason: "nothing is sealed to @d's Atsign-wide key",
      );
    }, timeout: long);

    for (final program in _Client.values) {
      test('14. Without the flag, a v6 client stops at once on a v5 daemon and'
          ' says how to reach it: ${program.name}', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        await v5Daemon(harness, echo: echo);
        final alice = await v6Client(harness, flag: false);

        final records = logsFromStart();
        await stopsAtOnce(switch (program) {
          _Client.npt => () => nptTo(alice, echo).run(),
          _Client.sshnp => () async => (await sshnpTo(
            alice,
            verbose: true,
          )).run(),
        });
        if (program == _Client.sshnp) {
          Iterable<LogRecord> warned() => records.where(
            (r) =>
                r.level == Level.WARNING &&
                r.message.startsWith('Device "$pump" on $daemon has no'),
          );
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (warned().isEmpty && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(
            warned(),
            hasLength(1),
            reason: 'it says it did not send its ssh public key either',
          );
        }
        expect(
          harness.server[daemon].received.where((n) => n.from == client),
          isEmpty,
          reason: 'nothing reaches the v5 daemon',
        );
      }, timeout: long);
    }

    for (final program in _Client.values) {
      test('14. Without the flag, a v6 client stops at once on a v5 daemon and'
          ' says how to reach it: ${program.name}, with the daemon\'s ping'
          ' answer on record', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        final sshnpd = await v5Daemon(harness, echo: echo);
        final alice = await v6Client(harness, flag: false);
        await alice.put(
          AtKey()
            ..key = 'cached.ping.${daemon.substring(1)}.$pump'
            ..namespace = DefaultArgs.namespace
            ..sharedBy = client,
          DaemonPingRecord(
            storedAt: DateTime.now(),
            support: DaemonRelayAuthSupport.fromPingResponse(
              sshnpd.pingResponse,
            ),
          ).encode(),
          putRequestOptions: PutRequestOptions()..useRemoteAtServer = true,
        );

        await stopsAtOnce(switch (program) {
          _Client.npt => () => nptTo(alice, echo).run(),
          _Client.sshnp => () async => (await sshnpTo(alice)).run(),
        });
        expect(
          harness.server[relay].received.where((n) => n.from == client),
          isEmpty,
          reason: 'it stops before asking the relay for ports',
        );
      }, timeout: long);
    }

    test(
      '14. Without the flag, a v6 client stops at once on a v5 daemon and'
      ' says how to reach it: sshnp listing devices, which warns instead',
      () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          device: pump,
          makeDeviceInfoVisible: true,
        );
        await v6Daemon(harness, echo: echo, device: valve, narrowly: false);
        kidsAt(harness, daemon, 'sshnp');
        final alice = await v6Client(harness, flag: false);
        final records = logsFromStart();
        final sshnp = await sshnpTo(alice, verbose: true);

        await sshnp.sshnpdChannel.pingListedDevice(daemon, pump);

        expect(
          records.where((r) => r.level == Level.WARNING).map((r) => r.message),
          contains(
            'Device "$pump" on $daemon has no post-quantum key, so nothing was'
            ' sent to it; --allow-legacy-encryption allows the session, sending'
            ' with the encryption earlier releases use',
          ),
        );
        expect(sent(harness, client, daemon, 'ping'), isEmpty);
      },
      timeout: long,
    );

    for (final flag in [false, true]) {
      test('15. A v6 client signs its session requests with ML-DSA-65, flag or'
          ' no flag: ${flag ? 'with' : 'without'} the flag', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        final sshnpd = await v6Daemon(harness, echo: echo);
        final seen = sshnpd.atClient.notificationService
            .subscribe(regex: 'npt_request', shouldDecrypt: true)
            .first;
        final alice = await v6Client(harness, flag: flag);
        final String envelope = await signAndWrapRequest(
          alice,
          _Signer(alice),
          {'sessionId': 'scenario-15'},
        );
        final routing = await daemonSendRouting(
          alice,
          daemonAtSign: daemon,
          device: pump,
        );
        final result = await alice.notificationService.notify(
          NotificationParams.forUpdate(
            AtKey()
              ..key = 'npt_request'
              ..namespace = '$pump.sshnp'
              ..sharedBy = client
              ..sharedWith = daemon,
            value: envelope,
            sealToNamespace: routing.sealToNamespace,
          ),
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
        );
        expect(result.atClientException, isNull);

        final Map received = jsonDecode(
          (await seen.timeout(const Duration(seconds: 10))).value!,
        );
        final Map signature = received[enrollmentSignatureField] as Map;
        expect(signature['sa'], SigningAlgoType.mldsa65.name);
        final Map apsk = jsonDecode(
          harness.server[client]
              .recordAt('public:_apsk.${alice.enrollmentId}.a.__e$client')!
              .value,
        );
        final keys = [
          for (final k in apsk['keys'] as List)
            if (k['kid'] == signature['kid']) k,
        ];
        expect(
          keys.single['alg'],
          SigningAlgoType.mldsa65.name,
          reason: 'the signature is made with an ML-DSA-65 key',
        );
      }, timeout: long);
    }
  });

  group('Options', () {
    for (final flag in [false, true]) {
      test('4. A program started with "--kems ml-kem-1024" mints and seals to'
          ' ML-KEM-1024 only: npt to a daemon offering only X-Wing,'
          ' ${flag ? 'with' : 'without'} the flag', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        await v6Daemon(harness, echo: echo, posture: PqPosture.pqActive);
        expect(
          kidsAt(harness, daemon, '$pump.sshnp'),
          hasLength(1),
          reason: 'the daemon offers one KEM at its device key',
        );
        final alice = await v6Client(
          harness,
          flag: flag,
          kems: PostQuantumOptions.parseKems('ml-kem-1024'),
        );

        Object? thrown;
        try {
          await nptTo(alice, echo).run();
        } catch (e) {
          thrown = e;
        }
        expect(
          thrown,
          isA<SshnpError>().having(
            (e) => '$e',
            'says',
            'Device "$pump" on $daemon offers no post-quantum key under a KEM'
                ' in --kems ml-kem-1024, so nothing was sent to it; give every'
                ' program a --kems list they share',
          ),
        );
        expect(
          harness.server[daemon].received.where((n) => n.from == client),
          isEmpty,
          reason: 'nothing is sent, legacy or otherwise',
        );
      }, timeout: long);
    }
  });

  group('One Atsign for client and daemon', () {
    test('16. A v6 client reaches a v6 daemon on its own Atsign', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      final bob = await v6Client(harness, atSign: daemon, flag: false);
      await v6Daemon(harness, echo: echo, managers: const [daemon]);

      await sessionOpens(bob, echo);

      for (final type in ['ping', 'npt_request']) {
        final received = sent(harness, daemon, daemon, type);
        expect(received, isNotEmpty, reason: 'the client sent its $type');
        for (final n in received) {
          sealedToOwn(harness, n, daemon, '$pump.sshnp');
        }
      }
    }, timeout: long);

    test(
      '16. A v6 client reaches a v6 daemon on its own Atsign: with the daemon'
      ' started first, from the client\'s second run',
      () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await v6Relay(harness);
        await v6Daemon(harness, echo: echo, managers: const [daemon]);
        final keys = InMemoryAtKeysIo.holding(
          daemon,
          enroll(harness, daemon, 'client', clientGrants).keys,
        );
        Future<AtClient> run() async {
          final atClient = await harness.openClient(
            daemon,
            namespace: DefaultArgs.namespace,
            keys: keys,
            postQuantum: PostQuantumOptions(),
          );
          await completePostQuantumStartUp(
            atClient,
            program: 'client',
            publishes: clientPostQuantumNamespaces,
          );
          return atClient;
        }

        final first = await run();
        final watch = Stopwatch()..start();
        Object? thrown;
        try {
          await nptTo(first, echo).run();
        } catch (e) {
          thrown = e;
        }
        expect(
          '$thrown',
          contains('has not yet been conveyed to this enrollment'),
          reason: 'its first run does not hold the device key, and says so',
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        await expectLater(
          latencyAsk(first),
          throwsA(
            isA<SshnpError>().having(
              (e) => '$e',
              'says',
              contains('has not yet been conveyed to this enrollment'),
            ),
          ),
          reason: 'its latency ask is not sealed to another key instead',
        );
        for (final type in ['ping', 'relay_latency_request']) {
          expect(
            sent(harness, daemon, daemon, type),
            isEmpty,
            reason: 'nothing is sealed to a key the daemon cannot open',
          );
        }
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        bool conveyed() => harness.server[daemon].writes.any(
          (w) =>
              w.endsWith('.__ssenv.$pump.sshnp$daemon') &&
              w.split('.')[1] != '0',
        );
        while (!conveyed() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          conveyed(),
          isTrue,
          reason: 'the daemon answers the first run\'s ask for the device key',
        );
        await first.stop();

        final second = await run();
        await sessionOpens(second, echo);
        final requests = sent(harness, daemon, daemon, 'npt_request');
        expect(requests, hasLength(1));
        sealedToOwn(harness, requests.single, daemon, '$pump.sshnp');
      },
      timeout: long,
    );

    test(
      '17. With the flag, a v6 client reaches a v5 daemon on its own Atsign',
      () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        final bob = await v6Client(harness, atSign: daemon, flag: true);
        await v5Daemon(harness, echo: echo, managers: const [daemon]);
        kidsAt(harness, daemon, 'sshnp');

        await sessionOpens(bob, echo);

        for (final type in ['ping', 'npt_request']) {
          legacy(sent(harness, daemon, daemon, type).single);
        }
      },
      timeout: long,
    );

    test('18. Without the flag, a v6 client stops at once on a v5 daemon on its'
        ' own Atsign', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      final bob = await v6Client(harness, atSign: daemon, flag: false);
      await v5Daemon(harness, echo: echo, managers: const [daemon]);

      await stopsAtOnce(() => nptTo(bob, echo).run());
      for (final type in ['ping', 'npt_request']) {
        expect(sent(harness, daemon, daemon, type), isEmpty);
      }
    }, timeout: long);
  });

  group('Daemon answers', () {
    /// The daemon's answers to [to]: its heartbeat, latency answer and
    /// session answers.
    List<FakeNotification> answers(NoPortsHarness harness, String to) => [
      for (final n in harness.server[to].received)
        if (n.from == daemon &&
            RegExp(
              '^$to:(heartbeat|relay_latency_response|'
              '[0-9a-f-]{36})\\.$pump\\.sshnp$daemon\$',
            ).hasMatch(n.key))
          n,
    ];

    test('19. A v6 daemon with the flag answers a legacy request with legacy'
        ' encryption', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await v6Daemon(harness, echo: echo, flag: true);
      await v6Client(harness, flag: false);
      kidsAt(harness, client, 'sshnp');
      final v5 = await v5Client(harness);

      await latencyAsk(v5);
      await sessionOpens(v5, echo);

      final sent = answers(harness, client);
      expect(
        sent.map((n) => n.key.split('.').first),
        containsAll(['$client:heartbeat', '$client:relay_latency_response']),
      );
      expect(sent, hasLength(3), reason: 'and one session answer');
      sent.forEach(legacy);
    }, timeout: long);

    for (final (narrowly, flag) in [
      (true, false),
      (false, false),
      (true, true),
    ]) {
      test('20. A v6 daemon answers a post-quantum request with a post-quantum'
          ' answer: ${narrowly ? 'narrow' : 'wide'}'
          '${flag ? ', started with the flag' : ''}', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await v6Relay(harness);
        await v6Daemon(harness, echo: echo, narrowly: narrowly, flag: flag);
        final alice = await v6Client(harness, flag: false);
        expect(
          (await alice.ensureReachable('$pump.sshnp')).isReachable,
          isTrue,
          reason:
              '@c has a key at "$pump.sshnp" too, which only the pin'
              ' keeps the answers from',
        );

        await latencyAsk(alice);
        await sessionOpens(alice, echo);

        final sent = answers(harness, client);
        expect(sent, hasLength(3));
        for (final n in sent) {
          sealedTo(harness, n, client, 'sshnp');
        }
      }, timeout: long);
    }

    test(
      '20. A v6 daemon answers a post-quantum request with a post-quantum'
      ' answer: narrow, saying so when the client has no key at "sshnp"',
      () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        final records = logsFromStart();
        await v6Daemon(harness, echo: echo);
        final alice = await harness.openClient(
          client,
          namespace: DefaultArgs.namespace,
          enrollment: enroll(harness, client, 'client', {'$pump.sshnp': 'rw'}),
          postQuantum: PostQuantumOptions(),
        );
        await completePostQuantumStartUp(
          alice,
          program: 'client',
          publishes: ['$pump.sshnp'],
        );

        final result = await alice.notificationService.notify(
          NotificationParams.forUpdate(
            AtKey()
              ..key = 'ping'
              ..namespace = '$pump.sshnp'
              ..sharedBy = client
              ..sharedWith = daemon,
            value: 'ping',
            sealToNamespace: '$pump.sshnp',
          ),
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
        );
        expect(result.atClientException, isNull);

        String? refused() => records
            .where(
              (r) =>
                  r.level == Level.WARNING &&
                  r.message.startsWith('Did not send $client:heartbeat'),
            )
            .map((r) => r.message)
            .firstOrNull;
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (refused() == null && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          refused(),
          'Did not send $client:heartbeat.$pump.sshnp$daemon: $client has no'
          ' post-quantum key, so nothing was sent to it; --allow-legacy-encryption'
          ' allows the session, sending with the encryption earlier releases use',
        );
        expect(
          answers(harness, client),
          isEmpty,
          reason: 'it is not sealed to the key at "$pump.sshnp" instead',
        );
      },
      timeout: long,
    );

    test(
      '21. A v6 daemon without the flag does not answer a legacy request',
      () async {
        const carol = '@carol';
        final harness = NoPortsHarness.create(
          atSigns: {client, daemon, relay, carol},
        );
        final echo = await startEchoServer();
        final records = logsFromStart();
        final warnings = _CountingWarnings();
        await v6Daemon(
          harness,
          echo: echo,
          managers: const [client, carol],
          configure: (d) => d.legacyRequestWarnings = warnings,
        );
        final v5 = await v5Client(harness);
        final control = await v6Client(harness, atSign: carol, flag: false);

        Future<void> request(String type, String value) async {
          final result = await v5.notificationService.notify(
            NotificationParams.forUpdate(
              AtKey()
                ..key = type
                ..namespace = '$pump.sshnp'
                ..sharedBy = client
                ..sharedWith = daemon,
              value: value,
            ),
            checkForFinalDeliveryStatus: false,
            waitForFinalDeliveryStatus: false,
          );
          expect(result.atClientException, isNull);
        }

        List<String> warned() => [
          for (final r in records)
            if (r.level == Level.WARNING && r.message.contains('Not answering'))
              r.message,
        ];

        await request('ping', 'ping');
        await request('npt_request', '{}');
        await request('ping', 'ping');
        await warnings.until(3);
        expect(warned(), [
          'Not answering ping from $client, which was sent with the encryption'
              ' earlier releases use; this daemon answers it only when started'
              ' with --allow-legacy-encryption',
        ], reason: 'one warning naming the client, for three requests');

        warnings.now = () => DateTime.now().add(const Duration(minutes: 1));
        await request('ping', 'ping');
        await warnings.until(4);
        expect(warned(), hasLength(2), reason: 'and another a minute later');

        await latencyAsk(control);
        expect(
          answers(harness, carol),
          isNotEmpty,
          reason: 'a post-quantum request is answered',
        );
        expect(answers(harness, client), isEmpty, reason: 'it sends no answer');
        expect(
          records.where((r) => r.message.startsWith('Did not send')),
          isEmpty,
          reason: 'and tries to send none',
        );
      },
      timeout: long,
    );
  });

  group('Relays', () {
    const sessionUuid = '0f8e8a4c-6c4a-4e57-9a43-1f2d3c4b5a69';

    /// What [relay] has received from [from] named [name] in full.
    List<FakeNotification> toRelay(
      NoPortsHarness harness,
      String name, {
      String from = client,
    }) => [
      for (final n in harness.server[relay].received)
        if (n.from == from && n.key == name) n,
    ];

    /// The relay's answers to [to] in [relayNamespace]: its port answers,
    /// NACKs and discover answers.
    List<FakeNotification> relayAnswers(
      NoPortsHarness harness,
      String relayNamespace, {
      String to = client,
    }) => [
      for (final n in harness.server[to].received)
        if (n.from == relay &&
            RegExp(
              '^$to:(nack\\.)?([0-9a-f-]{36}|discover_response)'
              '\\.${RegExp.escape(relayNamespace)}$relay\$',
            ).hasMatch(n.key))
          n,
    ];

    /// A relay selector for [atClient] that measures each relay as 1 ms.
    RelaySelector selectorFor(AtClient atClient) => RelaySelector(
      atClient: atClient,
      clientAtSign: atClient.getCurrentAtSign()!,
      sshnpdAtSign: daemon,
      device: pump,
      rootDomain: 'fake.atserver.test',
      latencyMeasurer: (servers) async => {for (final s in servers.keys) s: 1},
    );

    /// Sends [atClient]'s auth modes message for [device] to the relay in
    /// [relayNamespace], as a client does to a relay that auto-detects relay
    /// authentication.
    Future<void> sendAuthModes(
      AtClient atClient, {
      required String relayNamespace,
    }) => _AutoDetectingRelayChannel(
      atClient: atClient,
      params: NptParams(
        clientAtSign: atClient.getCurrentAtSign()!,
        sshnpdAtSign: daemon,
        srvdAtSign: relay,
        remoteHost: '127.0.0.1',
        remotePort: 1,
        device: pump,
        inline: true,
        timeout: const Duration(seconds: 30),
        relayNamespace: relayNamespace,
        verbose: true,
      ),
      sessionId: sessionUuid,
    ).sendDefinitiveAuthModes(daemonSupportsEscr: true);

    group('22. A v6 client\'s relay requests are post-quantum, under the names'
        ' v5 relays read', () {
      test('22. A v6 client\'s relay requests are post-quantum, under the names'
          ' v5 relays read: sshrvd, discovery ask', () async {
        final harness = NoPortsHarness.create();
        await v6Relay(harness);
        final alice = await v6Client(harness, flag: false);

        await selectorFor(alice).requestRelayIpAddress(relay.toAtsign());

        final ask = toRelay(harness, '@relay:discover_request.sshrvd@alice');
        expect(ask, hasLength(1), reason: 'the name a v5 client sends');
        sealedTo(harness, ask.single, relay, 'sshrvd');
      }, timeout: long);

      for (final relayNamespace in ['sshrvd', 'relays.sshnp']) {
        test('22. A v6 client\'s relay requests are post-quantum, under the'
            ' names v5 relays read: $relayNamespace, port request', () async {
          final harness = NoPortsHarness.create();
          final echo = await startEchoServer();
          await v6Relay(harness);
          await v6Daemon(harness, echo: echo);
          final alice = await v6Client(harness, flag: false);

          await sessionOpens(alice, echo, relayNamespace: relayNamespace);

          final request = toRelay(
            harness,
            relayNamespace == 'sshrvd'
                ? '@relay:pump.request_ports.sshrvd@alice'
                : '@relay:pump.request_ports.relays.sshnp@alice',
          );
          expect(request, hasLength(1), reason: 'the name a v5 client sends');
          sealedTo(harness, request.single, relay, relayNamespace);
        }, timeout: long);

        test('22. A v6 client\'s relay requests are post-quantum, under the'
            ' names v5 relays read: $relayNamespace, auth modes message',
            () async {
          final harness = NoPortsHarness.create();
          await v6Relay(harness);
          final alice = await v6Client(harness, flag: false);
          final records = logsFromStart();

          await sendAuthModes(alice, relayNamespace: relayNamespace);
          expect(
            records.where(
              (r) =>
                  r.level == Level.WARNING &&
                  r.loggerName.contains('SrvdChannel'),
            ),
            isEmpty,
            reason: 'the client does not say it was not sent',
          );

          final message = toRelay(
            harness,
            relayNamespace == 'sshrvd'
                ? '@relay:pump.auth_modes.sshrvd@alice'
                : '@relay:pump.auth_modes.relays.sshnp@alice',
          );
          expect(message, hasLength(1), reason: 'the name a v5 client sends');
          sealedTo(harness, message.single, relay, relayNamespace);
        }, timeout: long);
      }

      test('22. A v6 client\'s relay requests are post-quantum, under the names'
          ' v5 relays read: with the flag, to a v5 relay, legacy under the same'
          ' name', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        await v6Daemon(harness, echo: echo);
        final alice = await v6Client(harness, flag: true);

        await sessionOpens(alice, echo);

        final request = toRelay(
          harness,
          '@relay:pump.request_ports.sshrvd@alice',
        );
        expect(request, hasLength(1));
        legacy(request.single);
        expect(
          RegExp(r'\.sshrvd@').hasMatch(request.single.key),
          isTrue,
          reason: 'a v5.20.0 relay subscribes to this',
        );
      }, timeout: long);
    });

    group('23. A v6 relay answers in the encryption the request came in', () {
      test('23. A v6 relay answers in the encryption the request came in: v5,'
          ' sshrvd', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await v6Relay(harness, flag: true);
        await v5Daemon(harness, echo: echo);
        await v6Client(harness, flag: false);
        kidsAt(harness, client, 'sshrvd');
        final v5 = await v5Client(harness);

        await sessionOpens(v5, echo);

        final answers = relayAnswers(harness, 'sshrvd');
        expect(answers, hasLength(1), reason: 'one port answer');
        legacy(answers.single);
      }, timeout: long);

      for (final (relayNamespace, answerNamespace) in [
        ('sshrvd', 'sshrvd'),
        ('relays.sshnp', 'sshnp'),
      ]) {
        test('23. A v6 relay answers in the encryption the request came in: v6,'
            ' $relayNamespace', () async {
          final harness = NoPortsHarness.create();
          final echo = await startEchoServer();
          final records = logsFromStart();
          await v6Relay(harness, flag: true);
          await v6Daemon(harness, echo: echo);
          final alice = await v6Client(harness, flag: false);
          expect(
            (await alice.ensureReachable('relays.sshnp')).isReachable,
            isTrue,
            reason:
                '@c has a key at "relays.sshnp" too, which only the pin'
                ' keeps the answers from',
          );

          await sessionOpens(alice, echo, relayNamespace: relayNamespace);

          final answers = relayAnswers(harness, relayNamespace);
          expect(answers, hasLength(1), reason: 'one port answer');
          sealedTo(harness, answers.single, client, answerNamespace);
          expect(
            records.where((r) => r.message.startsWith('Did not send')),
            isEmpty,
            reason: 'the relay does not say it did not answer',
          );
        }, timeout: long);
      }

      test('23. A v6 relay answers in the encryption the request came in: v6,'
          ' sshrvd, its discover answer', () async {
        final harness = NoPortsHarness.create();
        await v6Relay(harness, flag: true);
        final alice = await v6Client(harness, flag: false);

        await selectorFor(alice).requestRelayIpAddress(relay.toAtsign());

        final answers = relayAnswers(harness, 'sshrvd');
        expect(answers, hasLength(1));
        sealedTo(harness, answers.single, client, 'sshrvd');
      }, timeout: long);
    });

    test('A v6 relay without the flag does not answer a legacy request',
        () async {
      final harness = NoPortsHarness.create();
      final records = logsFromStart();
      final srvd = await v6Relay(harness);
      final warnings = _CountingWarnings();
      srvd.legacyRequestWarnings = warnings;
      final v5 = await v5Client(harness);

      Future<void> send(String name, String value) async {
        final result = await v5.notificationService.notify(
          NotificationParams.forUpdate(
            AtKey()
              ..key = name
              ..sharedBy = client
              ..sharedWith = relay
              ..metadata = (Metadata()..namespaceAware = false),
            value: value,
          ),
          checkForFinalDeliveryStatus: false,
          waitForFinalDeliveryStatus: false,
        );
        expect(result.atClientException, isNull);
      }

      final request = jsonEncode({
        'sessionId': sessionUuid,
        'atSignA': client,
        'atSignB': daemon,
        'authenticateSocketA': false,
        'authenticateSocketB': false,
        'clientNonce': 'legacy-request',
        'multipleAcksOk': true,
      });
      await send('pump.request_ports.sshrvd', request);
      await send('discover_request.sshrvd', '{"items":["ipaddr"]}');
      await send('pump.request_ports.relays.sshnp', request);
      await warnings.until(3);

      expect(
        [
          for (final r in records)
            if (r.message.startsWith('Not answering')) r.message,
        ],
        [
          'Not answering request_ports from $client, which was sent with the'
              ' encryption earlier releases use; this relay answers it only'
              ' when started with --allow-legacy-encryption',
        ],
        reason: 'one warning naming the client, for three requests',
      );
      expect(srvd.sessions, isEmpty, reason: 'it starts no session');
      expect(
        harness.server[client].received.where((n) => n.from == relay),
        isEmpty,
        reason: 'it sends no answer',
      );
    }, timeout: long);

    test('24. Without the flag, a v6 client stops at once on a v5 relay',
        () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await v6Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: false);

      final watch = Stopwatch()..start();
      Object? thrown;
      try {
        await nptTo(alice, echo).run();
      } catch (e) {
        thrown = e;
      }
      watch.stop();

      expect(
        thrown,
        isA<SshnpError>().having(
          (e) => '$e',
          'says',
          'Relay $relay has no post-quantum key, so nothing was sent to it;'
              ' --allow-legacy-encryption allows the session, sending with the'
              ' encryption earlier releases use',
        ),
      );
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 5)),
        reason: 'it does not wait for an answer',
      );
      expect(
        harness.server[relay].received.where((n) => n.from == client),
        isEmpty,
        reason: 'nothing reaches the v5 relay',
      );
    }, timeout: long);

    test('23. A v6 relay answers in the encryption the request came in: v6,'
        ' relays.sshnp, its NACK', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness, flag: true);
      await v6Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: false);
      expect(
        (await alice.ensureReachable('relays.sshnp')).isReachable,
        isTrue,
        reason:
            '@c has a key at "relays.sshnp" too, which only the pin'
            ' keeps the NACK from',
      );

      final npt = Npt.create(
        params: NptParams(
          clientAtSign: client,
          sshnpdAtSign: daemon,
          srvdAtSign: relay,
          remoteHost: '127.0.0.1',
          remotePort: echo.port,
          device: pump,
          localPort: 0,
          localHost: '127.0.0.1',
          inline: true,
          timeout: const Duration(seconds: 30),
          relayNamespace: 'relays.sshnp',
          only443: true,
        ),
        atClient: alice,
      );
      addTearDown(npt.close);
      await expectLater(
        npt.run(),
        throwsA(
          isA<SshnpError>().having(
            (e) => '$e',
            'says',
            contains('this relay is not bound to port 443'),
          ),
        ),
        reason: 'the client read the NACK',
      );

      final answers = relayAnswers(harness, 'relays.sshnp');
      expect(answers.map((n) => n.key.split('.').first), ['$client:nack']);
      sealedTo(harness, answers.single, client, 'sshnp');
    }, timeout: long);

    test('24. Without the flag, a v6 client stops at once on a v5 relay: its'
        ' discovery ask', () async {
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      final alice = await v6Client(harness, flag: false);

      final watch = Stopwatch()..start();
      await expectLater(
        selectorFor(alice).requestRelayIpAddress(relay.toAtsign()),
        throwsA(
          isA<SshnpError>().having(
            (e) => '$e',
            'says',
            'Relay $relay has no post-quantum key, so nothing was sent to it;'
                ' --allow-legacy-encryption allows the session, sending with'
                ' the encryption earlier releases use',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(
        harness.server[relay].received.where((n) => n.from == client),
        isEmpty,
        reason: 'nothing reaches the v5 relay',
      );
    }, timeout: long);

    test('24. Without the flag, a v6 client stops at once on a v5 relay: its'
        ' auth modes message, which warns instead', () async {
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      final alice = await v6Client(harness, flag: false);
      final records = logsFromStart();

      await _AutoDetectingRelayChannel(
        atClient: alice,
        params: NptParams(
          clientAtSign: client,
          sshnpdAtSign: daemon,
          srvdAtSign: relay,
          remoteHost: '127.0.0.1',
          remotePort: 1,
          device: pump,
          inline: true,
          timeout: const Duration(seconds: 30),
          verbose: true,
        ),
        sessionId: sessionUuid,
      ).sendDefinitiveAuthModes(daemonSupportsEscr: true);

      expect(
        records.where((r) => r.level == Level.WARNING).map((r) => r.message),
        contains(
          'Relay $relay has no post-quantum key, so nothing was sent to it;'
          ' --allow-legacy-encryption allows the session, sending with the'
          ' encryption earlier releases use',
        ),
      );
      expect(
        harness.server[relay].received.where((n) => n.from == client),
        isEmpty,
        reason: 'nothing reaches the v5 relay',
      );
    }, timeout: long);

    test('A v6 relay says so when it cannot answer a post-quantum request',
        () async {
      final harness = NoPortsHarness.create();
      final records = logsFromStart();
      await v6Relay(harness);
      final alice = await harness.openClient(
        client,
        namespace: DefaultArgs.namespace,
        enrollment: enroll(harness, client, 'client', {'relays.sshnp': 'rw'}),
        postQuantum: PostQuantumOptions(),
      );
      await completePostQuantumStartUp(
        alice,
        program: 'client',
        publishes: ['relays.sshnp'],
      );

      final result = await alice.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = '$pump.request_ports'
            ..namespace = 'relays.sshnp'
            ..sharedBy = client
            ..sharedWith = relay
            ..metadata = (Metadata()..namespaceAware = false),
          value: jsonEncode({
            'sessionId': sessionUuid,
            'atSignA': client,
            'atSignB': daemon,
            'authenticateSocketA': false,
            'authenticateSocketB': false,
            'clientNonce': 'says-so',
            'multipleAcksOk': true,
          }),
          sealToNamespace: 'relays.sshnp',
        ),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
      );
      expect(result.atClientException, isNull);

      String? refused() => records
          .map((r) => r.message)
          .where((m) => m.startsWith('Did not send'))
          .firstOrNull;
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (refused() == null && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        refused(),
        'Did not send $client:$sessionUuid.relays.sshnp$relay: $client has no'
        ' post-quantum key, so nothing was sent to it; --allow-legacy-encryption'
        ' allows the session, sending with the encryption earlier releases use',
      );
      expect(
        relayAnswers(harness, 'relays.sshnp'),
        isEmpty,
        reason: 'it is not sealed to the key at "relays.sshnp" instead',
      );
    }, timeout: long);

    test('A v6 relay without the flag still takes a legacy session logging'
        ' config from a daemon', () async {
      final harness = NoPortsHarness.create();
      final srvd = await v6Relay(harness);
      final alice = await v6Client(harness, flag: false);
      final routing = await relaySendRouting(
        alice,
        relayAtSign: relay,
        relayNamespace: 'sshrvd',
      );
      final asked = await alice.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = '$pump.request_ports'
            ..namespace = 'sshrvd'
            ..sharedBy = client
            ..sharedWith = relay
            ..metadata = (Metadata()..namespaceAware = false),
          value: jsonEncode({
            'sessionId': sessionUuid,
            'atSignA': client,
            'atSignB': daemon,
            'authenticateSocketA': false,
            'authenticateSocketB': false,
            'clientNonce': 'logging-config',
            'multipleAcksOk': true,
          }),
          sealToNamespace: routing.sealToNamespace,
        ),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
      );
      expect(asked.atClientException, isNull);
      Future<void> until(bool Function() done) async {
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (!done() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      await until(() => srvd.sessions[sessionUuid] != null);
      expect(srvd.sessions[sessionUuid], isNotNull);

      final v5Daemon = await harness.openClient(
        daemon,
        namespace: DefaultArgs.namespace,
      );
      final sent = await v5Daemon.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'logging.$sessionUuid.sessions.sshrvd'
            ..sharedBy = daemon
            ..sharedWith = relay
            ..metadata = (Metadata()..namespaceAware = false),
          value: jsonEncode({
            'atSign': client,
            'topic': 'abc.events.logging.sshnp',
            'ttln': 60000,
          }),
        ),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
      );
      expect(sent.atClientException, isNull);

      await until(() => srvd.sessions[sessionUuid]?.eventLoggingConfig != null);
      expect(
        srvd.sessions[sessionUuid]!.eventLoggingConfig,
        isNotNull,
        reason: 'what a daemon sends a relay is not a request it answers',
      );
    }, timeout: long);
  });
}

/// A channel to a relay that reads its answer as one from a relay that
/// auto-detects relay authentication and did not apply the request's modes,
/// so that it sends the relay its auth modes message.
class _AutoDetectingRelayChannel extends SrvdDartBindPortChannel {
  _AutoDetectingRelayChannel({
    required super.atClient,
    required super.params,
    required super.sessionId,
  });

  @override
  RelayResponse get relayResponse => RelayResponse(
    address: '127.0.0.1',
    portA: 1,
    portB: 2,
    rvdNonce: 'scenario-22',
    supportsEventLogging: false,
    autoDetectsRelayAuth: true,
  );
}

/// A [LegacyRequestWarnings] that counts the requests it is asked about.
class _CountingWarnings extends LegacyRequestWarnings {
  int asked = 0;
  final StreamController<int> _asked = StreamController.broadcast();

  @override
  bool shouldWarn(Atsign sender) {
    _asked.add(++asked);
    return super.shouldWarn(sender);
  }

  /// Completes once it has been asked about [count] requests.
  Future<void> until(int count) async {
    if (asked >= count) return;
    await _asked.stream
        .firstWhere((n) => n >= count)
        .timeout(const Duration(seconds: 20));
  }
}

/// Signs for [atClient]'s enrollment, as a NoPorts client does.
class _Signer with ApkamSigning {
  _Signer(this.atClient);

  @override
  final AtClient atClient;

  @override
  final AtSignLogger logger = AtSignLogger('scenario 15');
}
