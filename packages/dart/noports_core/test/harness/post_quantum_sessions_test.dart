/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/at_client_mixins.dart' show ApkamSigning;
import 'package:at_telemetry/at_telemetry.dart'
    show AtTelemetryNotificationExporter;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/admin.dart'
    show PolicyServiceWithAtClient, UserGroup;
import 'package:noports_core/events.dart'
    show AtEventConfig, AtEventListenerService;
import 'package:noports_core/npa.dart'
    show
        NPAAuthCheckRequest,
        NPAAuthCheckResponse,
        NPAImpl,
        NPARequestHandler,
        PolicyInfoRpcRequestHandler,
        writePolicyHeartbeat;
import 'package:noports_core/npp.dart' as npp;
import 'package:noports_core/npp.dart'
    show
        NppCache,
        NppClient,
        NppService,
        NppServiceDefaults,
        nppOperationHooksForAtServer;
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
import 'package:noports_core/src/common/post_quantum.dart'
    show
        LegacyRequestWarnings,
        daemonSendRouting,
        relaySendRouting,
        sayIfSentLegacy;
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

  /// A v6 daemon for [device] on [atSign], narrow or wide (or holding
  /// [grants] when given), permitted to open [echo]'s port and sshd's,
  /// managed by [managers] and asking [policy] when given, sharing its device
  /// info and username with its managers when [deviceInfo], started with the
  /// legacy encryption allowed when [flag]; at [posture] instead, with at_client's own KEMs, when
  /// given.
  Future<SshnpdImpl> v6Daemon(
    NoPortsHarness harness, {
    required ServerSocket echo,
    String atSign = daemon,
    String device = pump,
    bool narrowly = true,
    Map<String, String>? grants,
    bool flag = false,
    List<String> managers = const [client],
    String? policy,
    bool deviceInfo = false,
    PqPosture? posture,
    void Function(SshnpdImpl daemon)? configure,
    bool refusesSsh = false,
    SupportedSshClient? sshClient,
  }) => harness.startDaemon(
    sshClient: sshClient,
    permitOpen: ['127.0.0.1:${echo.port}', 'localhost:22'],
    atSign: atSign,
    device: device,
    enrollment: enroll(
      harness,
      atSign,
      device,
      grants ?? (narrowly ? narrow(device) : wide),
    ),
    managerAtsigns: managers,
    policyAtSign: policy,
    makeDeviceInfoVisible: deviceInfo,
    postQuantum: posture == null
        ? PostQuantumOptions(allowLegacyEncryption: flag)
        : null,
    posture: posture ?? PqPosture.legacy,
    addSshPublicKeys: true,
    configure: configure,
    refusesSsh: refusesSsh,
  );

  /// A v5 daemon for [device] on [atSign]: one at the legacy posture.
  Future<SshnpdImpl> v5Daemon(
    NoPortsHarness harness, {
    required ServerSocket echo,
    String atSign = daemon,
    String device = pump,
    List<String> managers = const [client],
    bool refusesSsh = false,
  }) => harness.startDaemon(
    permitOpen: ['127.0.0.1:${echo.port}', 'localhost:22'],
    atSign: atSign,
    device: device,
    managerAtsigns: managers,
    enrollment: enroll(harness, atSign, device, narrow(device)),
    addSshPublicKeys: true,
    refusesSsh: refusesSsh,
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
  /// legacy encryption allowed when [flag].
  Future<SrvdImpl> v6Relay(NoPortsHarness harness, {bool flag = false}) =>
      harness.startRelay(
        enrollment: enroll(harness, relay, 'relay', {
          Srvd.namespace: 'rw',
          Srvd.sshnpNamespace: 'rw',
        }),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: flag),
      );

  /// An inline npt from [atClient] to [echo]'s port on [device] of
  /// [daemonAtSign], closed after the test, its log records added to
  /// [records] when given.
  Npt nptTo(
    AtClient atClient,
    ServerSocket echo, {
    String daemonAtSign = daemon,
    String device = pump,
    String relayNamespace = Srvd.namespace,
    Duration daemonPingTimeout = DefaultArgs.daemonPingTimeoutDuration,
    List<LogRecord>? records,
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
        daemonPingTimeout: daemonPingTimeout,
      ),
      atClient: atClient,
    );
    if (records != null) {
      AtSignLogger.defaultLoggingHandler = _Capturing(records);
    }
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
    String? remoteUsername = 'harness',
  }) async => SshnpDartPureImpl(
    atClient: atClient,
    params: SshnpParams(
      clientAtSign: atClient.getCurrentAtSign()!,
      sshnpdAtSign: daemonAtSign,
      srvdAtSign: relay,
      device: device,
      sendSshPublicKey: true,
      remoteUsername: remoteUsername,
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

  /// Opens an npt session from [atClient] and checks it carries bytes,
  /// adding its log records to [records] when given.
  Future<void> sessionOpens(
    AtClient atClient,
    ServerSocket echo, {
    String daemonAtSign = daemon,
    String device = pump,
    String relayNamespace = Srvd.namespace,
    List<LogRecord>? records,
  }) async {
    final npt = nptTo(
      atClient,
      echo,
      daemonAtSign: daemonAtSign,
      device: device,
      relayNamespace: relayNamespace,
      records: records,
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
      '${message['ckKid']}.__ck.$namespace$atSign',
    );
    expect(record, isNotNull, reason: 'its content key is filed there');
    final Map filed = record!.metadata['appMetadata'] as Map;
    expect(kidsAt(harness, atSign, namespace), contains(filed['nskeyKid']));
  }

  /// Checks that [sealed], the `appMetadata` of a value an enrollment of
  /// [atSign] wrote to [atSign] itself, names a content key sealed to
  /// [atSign]'s key at [namespace], wherever that content key is filed.
  void sealedToOwnKeyAt(
    NoPortsHarness harness,
    Map sealed,
    String atSign,
    String namespace,
  ) {
    expect(sealed['providerId'], aesGcm, reason: 'it is post-quantum');
    final record = harness.server[atSign].recordAt(
      '${sealed['ckKid']}.__ck.${sealed['ckNs']}$atSign',
    );
    expect(record, isNotNull, reason: 'its content key is filed where it says');
    final Map filed = record!.metadata['appMetadata'] as Map;
    expect(
      filed['ns'],
      namespace,
      reason: "its content key is sealed to $atSign's key at $namespace",
    );
    expect(kidsAt(harness, atSign, namespace), contains(filed['nskeyKid']));
  }

  /// The crypto provider the record [key] on [atSign]'s atServer names.
  String? recordProvider(NoPortsHarness harness, String atSign, String key) {
    final record = harness.server[atSign].recordAt(key);
    expect(record, isNotNull, reason: '$atSign holds $key');
    return (record!.metadata['appMetadata'] as Map?)?['providerId'];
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

  /// What a strict client says when it sends nothing to [peer].
  String strictRefusal(String peer) =>
      '$peer has no post-quantum key, so nothing was sent to it; leaving out'
      ' --no-allow-legacy-encryption allows the session, sending with the'
      ' encryption earlier releases use';

  /// The went-legacy line a client prints for [peer], with [reason] when
  /// the device's name cannot carry a post-quantum key.
  String wentLegacy(String peer, {String? reason}) =>
      '$peer has not been upgraded to NoPorts v6 (it has no post-quantum'
      ' key), so this session uses the encryption earlier releases use;'
      ' --no-allow-legacy-encryption refuses this'
      '${reason == null ? '' : '; $reason'}';

  /// The went-legacy lines in [records], at a level shown without -v.
  List<String> wentLegacyLines(List<LogRecord> records) => [
    for (final r in records)
      if (r.level == Level.SHOUT && r.message.contains('has not been upgraded'))
        r.message,
  ];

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
        strictRefusal('Device "$device" on $daemonAtSign'),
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
          await v6Daemon(
            harness,
            echo: echo,
            narrowly: narrowly,
            refusesSsh: true,
          );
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
                "the client read the daemon's answer, which says the harness"
                ' refused its ssh session',
          );
        }, timeout: long);
      }
    });

    for (final program in _Client.values) {
      test(
        '12. By default, a v6 client reaches a v5 daemon: ${program.name}',
        () async {
          final harness = NoPortsHarness.create();
          final echo = await startEchoServer();
          await harness.startRelay();
          await v5Daemon(harness, echo: echo, refusesSsh: true);
          final alice = await v6Client(harness, flag: true);
          final records = logsFromStart();

          final String type;
          switch (program) {
            case _Client.npt:
              type = 'npt_request';
              await sessionOpens(alice, echo, records: records);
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
          expect(
            wentLegacyLines(records),
            contains(wentLegacy('Device "$pump" on $daemon')),
          );
        },
        timeout: long,
      );
    }

    test('12a. A v6 client says, without "-v", when a send went legacy: once'
        ' per peer, however many sends go to the peer', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await v5Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();

      await latencyAsk(alice);
      await sessionOpens(alice, echo, records: records);

      for (final type in ['ping', 'relay_latency_request', 'npt_request']) {
        legacy(sent(harness, client, daemon, type).single);
      }
      expect(
        wentLegacyLines(records),
        unorderedEquals([
          wentLegacy('Device "$pump" on $daemon'),
          wentLegacy('Relay $relay'),
        ]),
      );
    }, timeout: long);

    test('12a. A v6 client says, without "-v", when a send went legacy: a send'
        ' sealed to a post-quantum key prints no such line', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      await v6Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();

      await latencyAsk(alice);
      await sessionOpens(alice, echo, records: records);

      for (final type in ['ping', 'relay_latency_request', 'npt_request']) {
        sealedTo(
          harness,
          sent(harness, client, daemon, type).single,
          daemon,
          '$pump.sshnp',
        );
      }
      expect(wentLegacyLines(records), isEmpty);
    }, timeout: long);

    test('12a. A v6 client says, without "-v", when a send went legacy: not'
        ' for a send that failed', () async {
      final harness = NoPortsHarness.create();
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();
      NotificationResult legacySend({AtClientException? failure}) =>
          NotificationResult()
            ..atKey = (AtKey()
              ..metadata = (Metadata()
                ..appMetadata = AppMetadata(
                  providerId: legacyCryptoProviderId,
                )))
            ..atClientException = failure;

      sayIfSentLegacy(
        alice,
        legacySend(failure: AtClientException.message('no route')),
        peer: 'Relay $relay',
      );
      expect(wentLegacyLines(records), isEmpty);
      sayIfSentLegacy(alice, legacySend(), peer: 'Relay $relay');
      expect(wentLegacyLines(records), [wentLegacy('Relay $relay')]);
    }, timeout: long);

    test('13. By default, a v6 client reaches a v5 daemon whose Atsign has a v6'
        ' daemon beside it', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await v5Daemon(harness, echo: echo);
      await v6Daemon(harness, echo: echo, device: valve, narrowly: false);
      kidsAt(harness, daemon, 'sshnp');
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();

      await sessionOpens(alice, echo, records: records);

      final request = sent(harness, client, daemon, 'npt_request').single;
      legacy(request);
      expect(
        wentLegacyLines(records),
        contains(wentLegacy('Device "$pump" on $daemon')),
      );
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
      test('14. A strict v6 client stops at once on a v5 daemon and says how to'
          ' reach it: ${program.name}', () async {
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
      test('14. A strict v6 client stops at once on a v5 daemon and says how to'
          ' reach it: ${program.name}, with the daemon\'s ping answer on'
          ' record', () async {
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

    test('14. A strict v6 client stops at once on a v5 daemon and says how to'
        ' reach it: sshnp listing devices, which warns instead', () async {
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
        contains(strictRefusal('Device "$pump" on $daemon')),
      );
      expect(sent(harness, client, daemon, 'ping'), isEmpty);
    }, timeout: long);

    test('14a. A v6 client says why a strict daemon whose device name cannot'
        ' carry a post-quantum key does not answer', () async {
      const logging = 'logging';
      const reason =
          'a v6 daemon named "$logging" cannot have a post-quantum key (a'
          ' device name may not be "$logging", a label NoPorts keys use), so'
          ' it answers only while it allows legacy encryption, or once'
          ' re-enrolled under another name';
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      await v6Daemon(harness, echo: echo, device: logging, narrowly: false);
      kidsAt(harness, daemon, 'sshnp');
      expect(
        harness.server[daemon].recordAt('public:__nskey.$logging.sshnp$daemon'),
        isNull,
        reason: '@d publishes no key at "$logging.sshnp"',
      );
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();

      await expectLater(
        nptTo(
          alice,
          echo,
          device: logging,
          daemonPingTimeout: const Duration(seconds: 3),
          records: records,
        ).run(),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            'Daemon feature check timed out; $reason',
          ),
        ),
      );
      legacy(sent(harness, client, daemon, 'ping', device: logging).single);
      expect(
        wentLegacyLines(records),
        contains(wentLegacy('Device "$logging" on $daemon', reason: reason)),
      );
    }, timeout: long);

    test('14b. A v6 client reaches a daemon whose device name cannot carry a'
        ' post-quantum key', () async {
      const logging = 'logging';
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      await v6Daemon(
        harness,
        echo: echo,
        device: logging,
        narrowly: false,
        flag: true,
      );
      kidsAt(harness, daemon, 'sshnp');
      expect(
        harness.server[daemon].recordAt('public:__nskey.$logging.sshnp$daemon'),
        isNull,
        reason: '@d publishes no key at "$logging.sshnp"',
      );
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();

      await sessionOpens(alice, echo, device: logging, records: records);

      legacy(sent(harness, client, daemon, 'ping', device: logging).first);
      expect(
        wentLegacyLines(records),
        hasLength(1),
        reason: 'the client says the session went legacy',
      );
    }, timeout: long);

    test('A v6 client listing devices pings each listed device sealed to its'
        ' device key, and hears it answer', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final alice = await v6Client(harness, flag: false);
      await v6Daemon(harness, echo: echo, device: valve, deviceInfo: true);
      final sshnp = await sshnpTo(alice, device: valve);

      final listed = await sshnp.listDevices(
        waitDuration: const Duration(seconds: 3),
      );

      expect(listed.info.keys, [valve]);
      expect(
        listed.info[valve],
        allOf(
          containsPair('devicename', valve),
          isNot(contains(SshnpDeviceList.unreadableField)),
        ),
        reason: 'it read the device info $daemon shares with $client',
      );
      final pings = sent(harness, client, daemon, 'ping', device: valve);
      expect(pings, hasLength(1), reason: 'the listing pinged it');
      sealedTo(harness, pings.single, daemon, '$valve.sshnp');
      expect(listed.activeDevices, {valve}, reason: 'and heard it answer');
    }, timeout: long);

    for (final program in _Client.values) {
      test('A client stops with the reason when its session request cannot be'
          ' sent: ${program.name}', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await v6Relay(harness);
        await v6Daemon(harness, echo: echo, refusesSsh: true);
        final alice = await v6Client(harness, flag: true);
        final String type = switch (program) {
          _Client.npt => 'npt_request',
          _Client.sshnp => 'ssh_request',
        };
        harness.server[client].failCommand = (c) =>
            c.startsWith('notify:') && c.contains('$type.$pump.sshnp');

        final watch = Stopwatch()..start();
        Object? thrown;
        try {
          switch (program) {
            case _Client.npt:
              await nptTo(alice, echo).run();
            case _Client.sshnp:
              final sshnp = await sshnpTo(alice);
              await sshnp.callInitialization();
              await sshnp.run();
          }
        } catch (e) {
          thrown = e;
        }
        watch.stop();

        expect(
          thrown,
          isA<SshnpError>().having(
            (e) => '$e',
            'says',
            startsWith(
              'Could not send its session request to Device "$pump" on'
              ' $daemon: ',
            ),
          ),
        );
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 5)),
          reason: 'it does not wait for an answer',
        );
        expect(sent(harness, client, daemon, type), isEmpty);
      }, timeout: long);
    }

    test('A client whose keyfile did not hold its key at "sshnp" at start says,'
        ' when the daemon\'s answer does not come, that this is the likely'
        ' cause if its keyfile still does not hold it', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      await v6Daemon(harness, echo: echo);
      await (await v6Client(harness, flag: false)).stop();
      final alice = await v6Client(harness, flag: false);

      await expectLater(
        nptTo(alice, echo, daemonPingTimeout: const Duration(seconds: 3)).run(),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            'Daemon feature check timed out; if this client\'s keyfile still'
                ' does not hold the private half of $client\'s key at "sshnp",'
                ' which the daemon seals its answer to (see the warning above),'
                ' that is the likely cause',
          ),
        ),
      );
    }, timeout: long);

    test('A client holding its key at "sshnp" says only that the daemon\'s'
        ' answer did not come', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      await (await v6Daemon(harness, echo: echo)).stop();
      final alice = await v6Client(harness, flag: false);

      await expectLater(
        nptTo(alice, echo, daemonPingTimeout: const Duration(seconds: 3)).run(),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'message',
            'Daemon feature check timed out',
          ),
        ),
      );
    }, timeout: long);

    test('A daemon given --ssh-client warns once as it starts that it does not'
        ' use it', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Daemon(harness, echo: echo, sshClient: SupportedSshClient.dart);

      final said = records.where((r) => r.message.contains('--ssh-client'));
      expect(said.map((r) => r.message), [
        'Not using --ssh-client dart: sshnpd opens no ssh connection of its'
            ' own',
      ]);
      expect(said.single.level, Level.WARNING);
    }, timeout: long);

    test('A daemon not given --ssh-client says nothing of it', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Daemon(harness, echo: echo);

      expect(records.where((r) => r.message.startsWith('Not using')), isEmpty);
      expect(
        records.map((r) => r.message),
        contains(startsWith('Subscribing to ')),
        reason: 'the daemon started',
      );
    }, timeout: long);

    test('A v6 sshnp given no remote username reads the one a daemon run'
        ' with --no-allow-legacy-encryption on another Atsign shared with it',
        () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final alice = await v6Client(harness, flag: false);
      await v6Daemon(harness, echo: echo, deviceInfo: true);
      final sshnp = await sshnpTo(alice, remoteUsername: null);

      expect(
        await sshnp.sshnpdChannel.resolveRemoteUsername(),
        'harness',
        reason: 'the username $daemon shared with $client',
      );
    }, timeout: long);

    test('A client listing devices lists and pings only the entries owned by'
        ' the Atsign it scanned', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final alice = await v6Client(harness, flag: false);
      await v6Daemon(harness, echo: echo, device: valve, deviceInfo: true);
      const other = '@other';
      harness.server[daemon].storeAsIs(
        '$client:device_info.gate.sshnp$other',
        jsonEncode({'devicename': 'gate'}),
      );
      final records = logsFromStart();
      final sshnp = await sshnpTo(alice, device: valve, verbose: true);

      final listed = await sshnp.listDevices(
        waitDuration: const Duration(seconds: 3),
      );

      expect(listed.info.keys.toSet(), {valve});
      expect(listed.activeDevices, {valve});
      expect(
        sent(harness, client, daemon, 'ping', device: valve),
        hasLength(1),
      );
      expect(
        records.where((r) => r.message.contains('Device "gate"')),
        isEmpty,
        reason: 'it pings nothing on $other',
      );
      expect(
        records.where((r) => r.level == Level.INFO).map((r) => r.message),
        contains(
          'Leaving out "device_info.gate" from the listing: the scan of'
          ' $daemon returned it owned by $other',
        ),
      );
    }, timeout: long);

    test('A client listing devices lists one whose device info names no'
        ' device, saying why', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final alice = await v6Client(harness, flag: false);
      await v6Daemon(harness, echo: echo, device: valve, deviceInfo: true);
      harness.server[daemon].storeAsIs(
        '$client:device_info.gate.sshnp$daemon',
        jsonEncode({'version': '5.0.0'}),
      );
      final records = logsFromStart();
      final sshnp = await sshnpTo(alice, device: valve, verbose: true);

      final listed = await sshnp.listDevices(
        waitDuration: const Duration(seconds: 3),
      );

      expect(listed.info.keys.toSet(), {valve, 'gate'});
      expect(
        listed.info['gate'],
        containsPair(
          SshnpDeviceList.unreadableField,
          'is not valid device info',
        ),
      );
      expect(
        records.map((r) => r.message),
        contains(
          'Could not read the device info of "gate" on $daemon, so it is'
          ' listed without it: it names no device',
        ),
      );
    }, timeout: long);

    test('A client listing devices lists one whose device info it cannot read,'
        ' saying why', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final alice = await v6Client(harness, flag: false);
      await v6Daemon(harness, echo: echo, device: valve, deviceInfo: true);
      harness.server[daemon].storeAsIs(
        '$client:device_info.gate.sshnp$daemon',
        'not device info',
      );
      final records = logsFromStart();
      final sshnp = await sshnpTo(alice, device: valve, verbose: true);

      final listed = await sshnp.listDevices(
        waitDuration: const Duration(seconds: 3),
      );

      expect(listed.info.keys.toSet(), {valve, 'gate'});
      expect(
        listed.info['gate'],
        containsPair(
          SshnpDeviceList.unreadableField,
          'is not valid device info',
        ),
      );
      expect(listed.inactiveDevices, {'gate'});
      expect(
        records.map((r) => r.message),
        contains(strictRefusal('Device "gate" on $daemon')),
        reason:
            'it pings the device on the Atsign it listed, which publishes'
            ' no key for it',
      );
      final said = records.where(
        (r) => r.message.startsWith('Could not read the device info'),
      );
      expect(said.map((r) => r.level), [Level.SHOUT]);
      expect(
        said.single.message,
        startsWith(
          'Could not read the device info of "gate" on $daemon, so it is'
          ' listed without it: FormatException',
        ),
      );
    }, timeout: long);

    for (final flag in [false, true]) {
      test('15. A v6 client signs its session requests with ML-DSA-65, strict'
          ' or not: ${flag ? 'without' : 'with'} --no-allow-legacy-encryption',
          () async {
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
        final routing = daemonSendRouting(alice, device: pump);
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
          ' ${flag ? 'allowing' : 'refusing'} legacy encryption', () async {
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

    for (final flag in [false, true]) {
      test('4. A program started with "--kems ml-kem-1024" mints and seals to'
          ' ML-KEM-1024 only: npt to a daemon on its own Atsign offering only'
          ' X-Wing, ${flag ? 'allowing' : 'refusing'} legacy encryption', () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        await v6Daemon(
          harness,
          echo: echo,
          managers: const [daemon],
          posture: PqPosture.pqActive,
        );
        expect(
          kidsAt(harness, daemon, '$pump.sshnp'),
          hasLength(1),
          reason: 'the daemon offers one KEM at its device key',
        );
        final bob = await v6Client(
          harness,
          atSign: daemon,
          flag: flag,
          kems: PostQuantumOptions.parseKems('ml-kem-1024'),
        );

        Object? thrown;
        try {
          await nptTo(bob, echo).run();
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
        for (final type in ['ping', 'npt_request']) {
          expect(
            sent(harness, daemon, daemon, type),
            isEmpty,
            reason: 'nothing is sent, legacy or otherwise',
          );
        }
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
      ' started first',
      () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await v6Relay(harness);
        await v6Daemon(harness, echo: echo, managers: const [daemon]);
        final bob = await v6Client(harness, atSign: daemon, flag: false);

        await sessionOpens(bob, echo);

        final requests = sent(harness, daemon, daemon, 'npt_request');
        expect(requests, hasLength(1));
        sealedToOwn(harness, requests.single, daemon, '$pump.sshnp');
      },
      timeout: long,
    );

    test(
      '17. By default, a v6 client reaches a v5 daemon on its own Atsign',
      () async {
        final harness = NoPortsHarness.create();
        final echo = await startEchoServer();
        await harness.startRelay();
        final bob = await v6Client(harness, atSign: daemon, flag: true);
        await v5Daemon(harness, echo: echo, managers: const [daemon]);
        kidsAt(harness, daemon, 'sshnp');
        final records = logsFromStart();

        await sessionOpens(bob, echo, records: records);

        for (final type in ['ping', 'npt_request']) {
          legacy(sent(harness, daemon, daemon, type).single);
        }
        expect(
          wentLegacyLines(records),
          contains(wentLegacy('Device "$pump" on $daemon')),
        );
      },
      timeout: long,
    );

    test('18. A strict v6 client stops at once on a v5 daemon on its own'
        ' Atsign', () async {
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

    test('19. A v6 daemon answers a legacy request with legacy encryption',
        () async {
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
          '${flag ? ', allowing legacy encryption' : ''}', () async {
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
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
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
                  r.level == Level.SHOUT &&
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
          ' post-quantum key, so nothing was sent to it; this program does not allow legacy encryption'
          ' (--no-allow-legacy-encryption), so it does not send'
          ' with the encryption earlier releases use',
        );
        expect(
          answers(harness, client),
          isEmpty,
          reason: 'it is not sealed to the key at "$pump.sshnp" instead',
        );
      },
      timeout: long,
    );

    test('20. A v6 daemon answers a post-quantum request with a post-quantum'
        ' answer: to a client on its own Atsign, pinned to "sshnp"', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Relay(harness);
      await v6Daemon(harness, echo: echo, managers: const [daemon]);
      final bob = await v6Client(harness, atSign: daemon, flag: false);
      kidsAt(harness, daemon, '$pump.sshnp');

      await latencyAsk(bob);
      await sessionOpens(bob, echo);

      final sent = answers(harness, daemon);
      expect(sent, hasLength(3));
      for (final n in sent) {
        sealedToOwnKeyAt(harness, appMetadataOf(n), daemon, 'sshnp');
      }
    }, timeout: long);

    test(
      '21. A v6 daemon with "--no-allow-legacy-encryption" does not answer a'
      ' legacy request',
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
            if (r.level == Level.SHOUT && r.message.contains('Not answering'))
              r.message,
        ];

        await request('ping', 'ping');
        await request('npt_request', '{}');
        await request('ping', 'ping');
        await warnings.until(3);
        expect(warned(), [
          'Not answering ping from $client, which was sent with the encryption'
              ' earlier releases use; this daemon does not allow'
              ' legacy encryption (--no-allow-legacy-encryption), so it does'
              ' not answer it',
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

    test('A v6 daemon drops a request from a client it lets in that names an'
        ' encryption the daemon does not have, says so once, and serves the'
        ' next request', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Relay(harness);
      await v6Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: false);
      final String named = 'bogus\u0007${'x' * 100}';
      for (final id in ['named-1', 'named-2']) {
        harness.server[daemon].receiveAsIs(
          FakeNotification(
            id: id,
            from: client,
            to: daemon,
            key: '$daemon:ping.$pump.sshnp$client',
            value: 'ping',
            operation: 'update',
            messageType: 'key',
            isEncrypted: false,
            metadata: {
              'appMetadata': {'providerId': named},
            },
          ),
        );
      }
      final String dropped =
          'Not answering ping from $client, which named an encryption this'
          ' daemon does not have ("bogus${'x' * 35}...")';
      await sessionOpens(alice, echo);

      expect(
        [
          for (final n in harness.server[client].received)
            if (n.from == daemon && n.key.startsWith('$client:heartbeat.')) n,
        ],
        hasLength(1),
        reason: 'only the session\'s own ping was answered',
      );

      expect(
        [
          for (final r in records)
            if (r.message.contains('bogus') &&
                !r.message.contains('named an encryption'))
              r.message,
        ],
        isEmpty,
        reason: 'no answer to it was attempted',
      );
      expect(
        [
          for (final r in records)
            if (r.message.contains('named an encryption')) (r.level, r.message),
        ],
        [(Level.SHOUT, dropped)],
        reason: 'once for its sender, not once a request',
      );
    }, timeout: long);
  });

  group('Relays', () {
    test('A v6 relay drops a request that names an encryption the relay does'
        ' not have, says so once, and serves the next request', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Relay(harness);
      await v6Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: false);
      final String named = 'bogus\u0007${'x' * 100}';
      for (final id in ['named-1', 'named-2']) {
        harness.server[relay].receiveAsIs(
          FakeNotification(
            id: id,
            from: client,
            to: relay,
            key: '$relay:discover_request.sshrvd$client',
            value: '{"items":["ipaddr"]}',
            operation: 'update',
            messageType: 'key',
            isEncrypted: false,
            metadata: {
              'appMetadata': {'providerId': named},
            },
          ),
        );
      }
      final String dropped =
          'Not answering discover_request from $client, which named an'
          ' encryption this relay does not have ("bogus${'x' * 35}...")';
      await sessionOpens(alice, echo);

      expect(
        [
          for (final n in harness.server[client].received)
            if (n.from == relay && !n.key.contains('.__ck.')) n.key,
        ],
        hasLength(1),
        reason: 'only the session\'s own request was answered',
      );

      expect(
        [
          for (final r in records)
            if (r.message.contains('bogus') &&
                !r.message.contains('named an encryption'))
              r.message,
        ],
        isEmpty,
        reason: 'no answer to it was attempted',
      );
      expect(
        [
          for (final r in records)
            if (r.message.contains('named an encryption')) (r.level, r.message),
        ],
        [(Level.SHOUT, dropped)],
        reason: 'once for its sender, not once a request',
      );
    }, timeout: long);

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
          ' v5 relays read: allowing legacy, to a v5 relay, legacy under the same'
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

    test('A v6 relay with "--no-allow-legacy-encryption" does not answer a'
        ' legacy request', () async {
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
              ' encryption earlier releases use; this relay does not allow'
              ' legacy encryption (--no-allow-legacy-encryption), so it does'
              ' not answer it',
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

    test('24. A strict v6 client stops at once on a v5 relay', () async {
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
          strictRefusal('Relay $relay'),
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

    test('24a. By default, a v6 client reaches a v5 relay', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await harness.startRelay();
      await v6Daemon(harness, echo: echo);
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();

      await sessionOpens(alice, echo, records: records);

      final asks = [
        for (final n in harness.server[relay].received)
          if (n.from == client && n.key.contains('request_ports')) n,
      ];
      expect(asks, isNotEmpty, reason: 'the client asked the relay for ports');
      asks.forEach(legacy);
      expect(wentLegacyLines(records), [wentLegacy('Relay $relay')]);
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

    test('24. A strict v6 client stops at once on a v5 relay: choosing among'
        ' relays, all v5, it says why none could be used', () async {
      final harness = NoPortsHarness.create();
      await harness.startRelay();
      final alice = await v6Client(harness, flag: false);

      await expectLater(
        selectorFor(alice).selectBestRelay(rvAtSigns: [relay.toAtsign()]),
        throwsA(
          isA<SshnpError>().having(
            (e) => '$e',
            'says',
            strictRefusal('Relay $relay'),
          ),
        ),
      );
    }, timeout: long);

    test('24. A strict v6 client stops at once on a v5 relay: its discovery'
        ' ask', () async {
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
            strictRefusal('Relay $relay'),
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

    test('24. A strict v6 client stops at once on a v5 relay: its auth modes'
        ' message, which warns instead', () async {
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
        contains(strictRefusal('Relay $relay')),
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
        postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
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
        ' post-quantum key, so nothing was sent to it; this program does not allow legacy encryption'
        ' (--no-allow-legacy-encryption), so it does not send'
        ' with the encryption earlier releases use',
      );
      expect(
        relayAnswers(harness, 'relays.sshnp'),
        isEmpty,
        reason: 'it is not sealed to the key at "relays.sshnp" instead',
      );
    }, timeout: long);

    test('A v6 relay with "--no-allow-legacy-encryption" still takes a legacy'
        ' session logging config from a daemon', () async {
      final harness = NoPortsHarness.create();
      final srvd = await v6Relay(harness);
      final alice = await v6Client(harness, flag: false);
      final routing = relaySendRouting(alice, relayNamespace: 'sshrvd');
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

  group('Policy services and events receivers', () {
    const policy = '@policy';
    const events = '@events';
    const policyGrants = {'sshnp': 'rw'};

    NoPortsHarness servicesHarness() => NoPortsHarness.create(
      atSigns: {client, daemon, relay, policy, events},
    );

    /// A v6 client of [policy], enrolled as [name] with [grants], its
    /// post-quantum start-up complete as a program publishing [publishes]
    /// completes it.
    Future<AtClient> v6PolicyClient(
      NoPortsHarness harness, {
      String name = 'npa',
      Map<String, String> grants = policyGrants,
      bool flag = false,
      List<String> publishes = policyServicePostQuantumNamespaces,
    }) async {
      final atClient = await harness.openClient(
        policy,
        namespace: DefaultArgs.namespace,
        enrollment: enroll(harness, policy, name, grants),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: flag),
      );
      await completePostQuantumStartUp(
        atClient,
        program: 'policy service',
        publishes: publishes,
      );
      return atClient;
    }

    /// A v6 policy service on [atClient] whose rules let every client of
    /// [daemon] in, sending its events to [eventsAtSign] when given.
    Future<NPAImpl> v6PolicyService(
      NoPortsHarness harness,
      AtClient atClient, {
      String? eventsAtSign,
    }) async {
      final npa = NPAImpl(
        atClient: atClient,
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign()}),
        eventLoggingAtsign: eventsAtSign?.toAtsign(),
      );
      await npa.run();
      return npa;
    }

    /// The auth check notifications [from] has sent [to], under the device
    /// namespace of [device] when given, else under "sshnp": [types] of them.
    List<FakeNotification> authChecks(
      NoPortsHarness harness, {
      required String from,
      required String to,
      required String types,
      String? device,
    }) => [
      for (final n in harness.server[to].received)
        if (n.from == from &&
            RegExp(
              '^$to:($types)\\.\\d+\\.auth_checks\\.__rpcs\\.'
              '${device == null ? '' : '$device\\.'}sshnp$from\$',
            ).hasMatch(n.key))
          n,
    ];

    for (final narrowly in [true, false]) {
      final row = narrowly ? 'narrow' : 'wide';
      test('25. A v6 daemon\'s policy check is post-quantum both ways: $row',
          () async {
        final harness = servicesHarness();
        final echo = await startEchoServer();
        final policyClient = await v6PolicyClient(harness);
        expect(
          (await policyClient.ensureReachable('$pump.sshnp')).isReachable,
          isTrue,
          reason:
              '@p has a key at "$pump.sshnp" too, which only the pin keeps'
              ' the ask from',
        );
        await v6PolicyService(harness, policyClient);
        await v6Relay(harness);
        await v6Daemon(
          harness,
          echo: echo,
          narrowly: narrowly,
          managers: const [],
          policy: policy,
        );
        final alice = await v6Client(harness, flag: false);

        await sessionOpens(alice, echo);

        final asks = authChecks(
          harness,
          from: daemon,
          to: policy,
          types: 'request',
          device: narrowly ? pump : null,
        );
        expect(asks, hasLength(1), reason: 'one policy check');
        sealedTo(harness, asks.single, policy, 'sshnp');
        final answers = authChecks(
          harness,
          from: policy,
          to: daemon,
          types: 'ack|success',
          device: narrowly ? pump : null,
        );
        expect(
          answers.map((n) => n.key.split(':')[1].split('.').first),
          contains('success'),
        );
        for (final n in answers) {
          sealedTo(harness, n, daemon, narrowly ? '$pump.sshnp' : 'sshnp');
        }
      }, timeout: long);
    }

    test('12a. A v6 client says, without "-v", when a send went legacy: its'
        ' events, to an events receiver with no post-quantum key', () async {
      final harness = servicesHarness();
      final alice = await v6Client(harness, flag: true);
      final records = logsFromStart();
      final sshnp = await sshnpTo(alice);
      final config = AtEventConfig(
        atSign: events.toAtsign(),
        topic: 'abc12345.${DefaultArgs.eventLoggingNamespace}',
        ttln: 60 * 1000,
      );

      for (final n in [1, 2]) {
        await sshnp.sshnpdChannel.logEvent(config, {'event': n});
      }
      List<FakeNotification> sentEvents() => [
        for (final n in harness.server[events].received)
          if (n.from == client && n.key.contains('.events.logging.')) n,
      ];
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (sentEvents().length < 2 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(sentEvents(), hasLength(2));
      sentEvents().forEach(legacy);
      expect(wentLegacyLines(records), [wentLegacy('Events receiver $events')]);
    }, timeout: long);

    test('Only a client says when a send went legacy: a daemon allowing legacy'
        ' encryption sends its events to an events receiver with no post-quantum key,'
        ' saying nothing', () async {
      final harness = servicesHarness();
      final echo = await startEchoServer();
      final sshnpd = await v6Daemon(
        harness,
        echo: echo,
        narrowly: false,
        flag: true,
      );
      final records = logsFromStart();
      final config = AtEventConfig(
        atSign: events.toAtsign(),
        topic: 'abc12345.${DefaultArgs.eventLoggingNamespace}',
        ttln: 60 * 1000,
      );

      await sshnpd.logEvent(config, {'event': 1});
      List<FakeNotification> sentEvents() => [
        for (final n in harness.server[events].received)
          if (n.from == daemon && n.key.contains('.events.logging.')) n,
      ];
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (sentEvents().isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      legacy(sentEvents().single);
      expect(wentLegacyLines(records), isEmpty);
    }, timeout: long);

    test('A relay that allows legacy sends telemetry to a collector with no'
        ' post-quantum key with legacy encryption', () async {
      final harness = servicesHarness();
      final srvd = await harness.startRelay(
        enrollment: enroll(harness, relay, 'relay', {
          Srvd.namespace: 'rw',
          Srvd.sshnpNamespace: 'rw',
          AtTelemetryNotificationExporter.namespace: 'rw',
        }),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: true),
      );
      final telemetry = SrvdImpl.relayTelemetryFor(
        atClient: srvd.atClient,
        collector: events,
        version: 'srvd 9.9.9',
      );

      telemetry.start();
      addTearDown(telemetry.stop);
      List<FakeNotification> batches() => [
        for (final n in harness.server[events].received)
          if (n.from == relay && n.key.contains('logs.at_telemetry')) n,
      ];
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (batches().isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(batches(), isNotEmpty, reason: 'the collector was sent batches');
      batches().forEach(legacy);
    }, timeout: long);

    test('26. A v6 policy service answers a v5 daemon with legacy encryption',
        () async {
      final harness = servicesHarness();
      final echo = await startEchoServer();
      await v6PolicyService(harness, await v6PolicyClient(harness, flag: true));
      await harness.startRelay();
      await v6Client(harness, atSign: daemon, flag: false);
      kidsAt(harness, daemon, 'sshnp');
      await harness.startDaemon(
        permitOpen: ['127.0.0.1:${echo.port}'],
        device: pump,
        enrollment: enroll(harness, daemon, pump, wide),
        managerAtsigns: const [],
        policyAtSign: policy,
      );
      final v5 = await v5Client(harness);

      await sessionOpens(v5, echo);

      final asks = authChecks(
        harness,
        from: daemon,
        to: policy,
        types: 'request',
      );
      expect(asks, hasLength(1), reason: 'the v5 daemon asked, under "sshnp"');
      legacy(asks.single);
      final answers = authChecks(
        harness,
        from: policy,
        to: daemon,
        types: 'ack|success',
      );
      expect(
        answers.map((n) => n.key.split(':')[1].split('.').first),
        contains('success'),
      );
      answers.forEach(legacy);
    }, timeout: long);

    for (final narrowly in [true, false]) {
      final row = narrowly ? 'narrow' : 'wide';
      test('27. A v6 program\'s events are post-quantum: from a $row daemon,'
          ' a relay and a policy service', () async {
        final harness = servicesHarness();
        final echo = await startEchoServer();
        final policyClient = await v6PolicyClient(harness);
        final receiver = await harness.openClient(
          events,
          namespace: DefaultArgs.namespace,
          enrollment: enroll(harness, events, 'npevents', {'sshnp': 'rw'}),
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );
        await completePostQuantumStartUp(
          receiver,
          program: 'events receiver',
          publishes: const [],
        );
        final listener = AtEventListenerService(atClient: receiver);
        final config = await listener.getOrCreateConfig(
          namespace: DefaultArgs.eventLoggingNamespace,
          ttln: 60 * 60 * 1000,
        );
        await listener.shareEventLoggingConfigWithAtsigns(
          config: config,
          atSigns: [policy.toAtsign()],
          namespace: DefaultArgs.eventLoggingNamespace,
        );
        final heard = <String>{};
        listener
            .getJsonStream(config)
            .listen((json) => heard.add(jsonDecode(json)['sender']));
        await v6PolicyService(harness, policyClient, eventsAtSign: events);
        await harness.startRelay(
          enrollment: harness.server[relay].primaryEnrollment,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );
        final sshnpd = await v6Daemon(
          harness,
          echo: echo,
          narrowly: narrowly,
          grants: narrowly ? null : const {'sshnp': 'rw', 'sshrvd': 'rw'},
          managers: const [],
          policy: policy,
        );
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (sshnpd.elc == null && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(sshnpd.elc, isNotNull, reason: 'the daemon has its config');
        final alice = await v6Client(harness, flag: false);

        await sessionOpens(
          alice,
          echo,
          relayNamespace: narrowly ? Srvd.sshnpNamespace : Srvd.namespace,
        );
        while (!heard.containsAll([daemon, relay, policy]) &&
            DateTime.now().isBefore(
              deadline.add(const Duration(seconds: 20)),
            )) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          heard,
          containsAll([daemon, relay, policy]),
          reason: 'the events receiver opened an event from each',
        );

        for (final sender in [daemon, relay, policy]) {
          final sent = [
            for (final n in harness.server[events].received)
              if (n.from == sender && n.key.contains('.events.logging.')) n,
          ];
          expect(sent, isNotEmpty, reason: '$sender sent events');
          for (final n in sent) {
            sealedTo(harness, n, events, 'sshnp');
          }
        }
      }, timeout: long);
    }

    group('28. The npp commands and np_admin reach a v6 policy service', () {
      test('28. The npp commands and np_admin reach a v6 policy service: an'
          ' npp command', () async {
        final harness = servicesHarness();
        final service = NppService(
          atClient: await v6PolicyClient(harness),
          nppCache: NppCache(),
          managerAllowList: {policy},
          binariesVersion: '6.0.0',
          persistenceMethod: 'none',
          homeDirectory: harness.home.path,
        )..init();
        await service.start();
        final manager = await v6PolicyClient(
          harness,
          name: 'npp_client',
          publishes: const [],
        );

        final id = await NppClient(
          atClient: manager,
          serverAtSign: policy,
          baseNameSpace: NppServiceDefaults.baseNamespace,
          domainNameSpace: NppServiceDefaults.domainNamespace,
        ).putClient(npp.Client(name: 'Alice', atSign: client));

        expect(service.nppCache.clients.map((c) => c.id), [id]);
        List<FakeNotification> rpc(String type) => [
          for (final n in harness.server[policy].received)
            if (n.from == policy &&
                RegExp(
                  '^$policy:$type\\.\\d+\\.npp\\.__rpcs\\.sshnp$policy\$',
                ).hasMatch(n.key))
              n,
        ];
        expect(rpc('request'), hasLength(1), reason: 'one ask');
        sealedToOwn(harness, rpc('request').single, policy, 'sshnp');
        expect(rpc('success'), hasLength(1), reason: 'and its answer');
        sealedToOwn(harness, rpc('success').single, policy, 'sshnp');
      }, timeout: long);
    });
  });

  group('Sends nobody asked for, while legacy is allowed', () {
    const policy = '@policy';
    const carol = '@carol';

    /// What [daemon] has sent [to] that no request asked for: its username,
    /// and its device info.
    ({FakeNotification? username, FakeNotification? deviceInfo}) unasked(
      NoPortsHarness harness,
      String to,
    ) {
      FakeNotification? named(String type) => harness.server[to].received
          .where((n) => n.key == '$to:$type.$pump.sshnp$daemon')
          .lastOrNull;
      return (username: named('username'), deviceInfo: named('device_info'));
    }

    test('29. By default, a daemon sends its device info and username'
        ' legacy', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Client(harness, flag: false);
      kidsAt(harness, client, 'sshnp');
      await v6Daemon(harness, echo: echo, flag: true, deviceInfo: true);

      final sent = unasked(harness, client);
      expect(sent.username, isNotNull, reason: 'the username was sent');
      expect(sent.deviceInfo, isNotNull, reason: 'the device info was sent');
      legacy(sent.username!);
      legacy(sent.deviceInfo!);
      expect(
        recordProvider(
          harness,
          daemon,
          '$client:device_info.$pump.sshnp$daemon',
        ),
        legacyCryptoProviderId,
      );

      final v5 = await v5Client(harness);
      expect(
        (await v5.get(
          AtKey.fromString('$client:device_info.$pump.sshnp$daemon'),
          getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
        )).value,
        contains('"devicename":"$pump"'),
        reason: 'a v5 client reads the device info',
      );
    }, timeout: long);

    test('30. With "--no-allow-legacy-encryption", a daemon sends its device info and'
        ' username'
        ' post-quantum or not at all', () async {
      final harness = NoPortsHarness.create(
        atSigns: {client, daemon, relay, carol},
      );
      final echo = await startEchoServer();
      final records = logsFromStart();
      final alice = await v6Client(harness, flag: false);
      expect(
        (await alice.ensureReachable('$pump.sshnp')).isReachable,
        isTrue,
        reason:
            '@c has a key at "$pump.sshnp" too, which only the pin keeps'
            ' them from',
      );
      await v5Client(harness, atSign: carol);
      await v6Daemon(
        harness,
        echo: echo,
        managers: const [client, carol],
        deviceInfo: true,
      );

      final sent = unasked(harness, client);
      expect(sent.username, isNotNull, reason: 'the username was sent');
      expect(sent.deviceInfo, isNotNull, reason: 'the device info was sent');
      sealedTo(harness, sent.username!, client, 'sshnp');
      sealedTo(harness, sent.deviceInfo!, client, 'sshnp');
      expect(
        (await alice.get(
          AtKey.fromString('$client:device_info.$pump.sshnp$daemon'),
          getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
        )).value,
        contains('"devicename":"$pump"'),
        reason: 'the v6 client reads the device info',
      );

      final toCarol = unasked(harness, carol);
      expect(toCarol.username, isNull, reason: 'no username to @carol');
      expect(toCarol.deviceInfo, isNull, reason: 'no device info to @carol');
      expect(
        harness.server[daemon].recordAt(
          '$carol:device_info.$pump.sshnp$daemon',
        ),
        isNull,
        reason: 'and none kept for it',
      );
      expect(
        [
          for (final r in records)
            if (r.level == Level.SHOUT &&
                r.message.startsWith('Did not send $carol'))
              r.message,
        ],
        [
          for (final type in ['username', 'device_info'])
            'Did not send $carol:$type.$pump.sshnp$daemon: $carol has no'
                ' post-quantum key, so nothing was sent to it;'
                ' this program does not allow legacy encryption'
                ' (--no-allow-legacy-encryption), so it does not send'
                ' with the encryption earlier releases use',
        ],
      );
    }, timeout: long);

    test('29. By default, a daemon sends its device info and username'
        ' legacy: to its own Atsign', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Client(harness, atSign: daemon, flag: false);
      kidsAt(harness, daemon, 'sshnp');
      await v6Daemon(
        harness,
        echo: echo,
        flag: true,
        managers: const [daemon],
        deviceInfo: true,
      );

      final sent = unasked(harness, daemon);
      expect(sent.username, isNotNull, reason: 'the username was sent');
      legacy(sent.username!);
      expect(
        recordProvider(
          harness,
          daemon,
          '$daemon:device_info.$pump.sshnp$daemon',
        ),
        legacyCryptoProviderId,
      );
    }, timeout: long);

    test('30. With "--no-allow-legacy-encryption", a daemon sends its device info and'
        ' username'
        ' post-quantum or not at all: to its own Atsign, wide, sealed to its'
        ' key at "sshnp"', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      await v6Daemon(
        harness,
        echo: echo,
        narrowly: false,
        managers: const [daemon],
        deviceInfo: true,
      );
      kidsAt(harness, daemon, '$pump.sshnp');

      final sent = unasked(harness, daemon);
      expect(sent.username, isNotNull, reason: 'the username was sent');
      sealedToOwnKeyAt(harness, appMetadataOf(sent.username!), daemon, 'sshnp');
      final deviceInfo = harness.server[daemon].recordAt(
        '$daemon:device_info.$pump.sshnp$daemon',
      );
      expect(deviceInfo, isNotNull, reason: 'the device info was written');
      sealedToOwnKeyAt(
        harness,
        deviceInfo!.metadata['appMetadata'] as Map,
        daemon,
        'sshnp',
      );
    }, timeout: long);

    test('30. With "--no-allow-legacy-encryption", a daemon sends its device info and'
        ' username'
        ' post-quantum or not at all: to its own Atsign, narrow, sealed to its'
        ' key at "sshnp" that a client of it publishes', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Client(harness, atSign: daemon, flag: false);
      await v6Daemon(
        harness,
        echo: echo,
        managers: const [daemon],
        deviceInfo: true,
      );

      final sent = unasked(harness, daemon);
      expect(sent.username, isNotNull, reason: 'the username was sent');
      sealedToOwnKeyAt(harness, appMetadataOf(sent.username!), daemon, 'sshnp');
      final deviceInfo = harness.server[daemon].recordAt(
        '$daemon:device_info.$pump.sshnp$daemon',
      );
      expect(deviceInfo, isNotNull, reason: 'the device info was written');
      sealedToOwnKeyAt(
        harness,
        deviceInfo!.metadata['appMetadata'] as Map,
        daemon,
        'sshnp',
      );
      expect(
        records.where((r) => r.message.startsWith('Did not send')),
        isEmpty,
      );
    }, timeout: long);

    test('30. With "--no-allow-legacy-encryption", a daemon sends its device info and'
        ' username'
        ' post-quantum or not at all: to its own Atsign, which publishes no'
        ' key at "sshnp"', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Daemon(
        harness,
        echo: echo,
        managers: const [daemon],
        deviceInfo: true,
      );
      kidsAt(harness, daemon, '$pump.sshnp');

      final sent = unasked(harness, daemon);
      expect(sent.username, isNull, reason: 'no username');
      expect(
        harness.server[daemon].recordAt(
          '$daemon:device_info.$pump.sshnp$daemon',
        ),
        isNull,
        reason: 'no device info',
      );
      expect(
        [
          for (final r in records)
            if (r.message.startsWith('Did not send')) (r.level, r.message),
        ],
        [
          for (final type in ['username', 'device_info'])
            (
              Level.SHOUT,
              'Did not send $daemon:$type.$pump.sshnp$daemon: $daemon has no'
                  ' post-quantum key, so nothing was sent to it;'
                  ' this program does not allow legacy encryption'
                  ' (--no-allow-legacy-encryption), so it does not send'
                  ' with the encryption earlier releases use',
            ),
        ],
        reason:
            'each is pinned to "sshnp", and not sealed to its key at'
            ' "$pump.sshnp" instead',
      );
    }, timeout: long);

    test('A daemon that cannot look up its own key as it shares its device'
        ' info again says why, and keeps running', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      final sshnpd = await v6Daemon(
        harness,
        echo: echo,
        narrowly: false,
        managers: const [daemon],
        deviceInfo: true,
        configure: (daemon) =>
            daemon.deviceInfoInterval = const Duration(seconds: 1),
      );
      int deviceInfoWrites() => [
        for (final c in harness.server.connections)
          for (final command in c.commands)
            if (command.startsWith('update:') &&
                command.contains('device_info.$pump.sshnp$daemon'))
              command,
      ].length;
      final ring = CryptoConfig.forClient(sshnpd.atClient).keyRing as dynamic;
      for (final namespace in ['$pump.sshnp', 'sshnp']) {
        ring.forgetRemote(daemon, namespace);
        await sshnpd.atClient.getLocalSecondary()!.keyStore!.remove(
          'public:__nskey.$namespace$daemon',
        );
      }
      harness.server[daemon].failCommand = (c) => c.contains('__nskey.');

      String? said() => records
          .map((r) => r.message)
          .where((m) => m.startsWith('Did not send $daemon:device_info'))
          .firstOrNull;
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (said() == null && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        said(),
        'Did not send $daemon:device_info.$pump.sshnp$daemon: Exception: the'
        ' atServer failed to serve'
        ' llookup:all:public:__nskey.sshnp$daemon',
      );

      harness.server[daemon].failCommand = null;
      final written = deviceInfoWrites();
      while (deviceInfoWrites() == written &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        deviceInfoWrites(),
        greaterThan(written),
        reason: 'it shares its device info again once the lookup works',
      );
    }, timeout: long);

    test('With "--no-allow-legacy-encryption", a daemon sends its username to'
        ' a manager that'
        ' publishes its key after the daemon started, when it next shares its'
        ' device info', () async {
      final harness = NoPortsHarness.create();
      final echo = await startEchoServer();
      final records = logsFromStart();
      await v6Daemon(
        harness,
        echo: echo,
        deviceInfo: true,
        configure: (daemon) =>
            daemon.deviceInfoInterval = const Duration(seconds: 1),
      );
      expect(
        unasked(harness, client).username,
        isNull,
        reason: '$client has no key yet',
      );
      expect(
        records.map((r) => r.message),
        contains(
          'Did not send $client:username.$pump.sshnp$daemon: $client has no'
          ' post-quantum key, so nothing was sent to it;'
          ' this program does not allow legacy encryption'
          ' (--no-allow-legacy-encryption), so it does not send'
          ' with the encryption earlier releases use',
        ),
      );

      await v6Client(harness, flag: false);
      final watch = Stopwatch()..start();
      while (unasked(harness, client).username == null) {
        if (watch.elapsed > const Duration(seconds: 60)) {
          fail(
            'the username was not sent within 60 seconds of $client'
            ' publishing its key, at_client remembering for 30 seconds that'
            ' it had none',
          );
        }
        await Future.delayed(const Duration(milliseconds: 100));
      }
      sealedTo(harness, unasked(harness, client).username!, client, 'sshnp');

      await Future.delayed(const Duration(milliseconds: 2500));
      expect(
        harness.server[client].received.where(
          (n) => n.key == '$client:username.$pump.sshnp$daemon',
        ),
        hasLength(1),
        reason: 'two more shares of its device info send it no more',
      );
    }, timeout: long);

    test('With "--no-allow-legacy-encryption", a daemon sends its username'
        ' again to each manager still owed it, and to none already sent it', () async {
      const dave = '@dave';
      final harness = NoPortsHarness.create(
        atSigns: {client, daemon, relay, carol, dave},
      );
      final echo = await startEchoServer();
      await v6Client(harness, atSign: carol, flag: false);
      await v6Daemon(
        harness,
        echo: echo,
        managers: const [client, carol, dave],
        deviceInfo: true,
        configure: (daemon) =>
            daemon.deviceInfoInterval = const Duration(seconds: 1),
      );
      expect(unasked(harness, carol).username, isNotNull);
      expect(unasked(harness, client).username, isNull);
      expect(unasked(harness, dave).username, isNull);

      await v6Client(harness, flag: false);
      await v6Client(harness, atSign: dave, flag: false);
      final watch = Stopwatch()..start();
      while (unasked(harness, client).username == null ||
          unasked(harness, dave).username == null) {
        if (watch.elapsed > const Duration(seconds: 60)) {
          fail('the username did not reach both managers still owed it');
        }
        await Future.delayed(const Duration(milliseconds: 100));
      }
      await Future.delayed(const Duration(milliseconds: 2500));

      expect(
        {
          for (final manager in [client, carol, dave])
            manager: harness.server[manager].received
                .where((n) => n.key == '$manager:username.$pump.sshnp$daemon')
                .length,
        },
        {client: 1, carol: 1, dave: 1},
        reason: 'each manager is sent it once',
      );
    }, timeout: long);

    /// A policy service's client of [policy], started with legacy encryption
    /// allowed when [flag], [daemon] publishing a v6 key at "sshnp" beside it.
    Future<AtClient> policyBeside(NoPortsHarness harness, bool flag) async {
      final atClient = await harness.openClient(
        policy,
        namespace: DefaultArgs.namespace,
        enrollment: enroll(harness, policy, 'npa', const {'sshnp': 'rw'}),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: flag),
      );
      await completePostQuantumStartUp(
        atClient,
        program: 'policy service',
        publishes: policyServicePostQuantumNamespaces,
      );
      await v6Client(harness, atSign: daemon, flag: false);
      kidsAt(harness, daemon, 'sshnp');
      return atClient;
    }

    /// What a policy service on [atClient] writes of scenario 31, by name,
    /// as it writes it: its policy log, its heartbeat record, a user group
    /// created and then changed, each kind of policy rule, and the events
    /// config it shares with [daemon]. Each holds the `appMetadata` of the
    /// record as it was written, and the notification it was sent as, where
    /// there is one.
    Future<Map<String, ({Map? written, FakeNotification? sent})>> writeRecords(
      NoPortsHarness harness,
      AtClient atClient,
    ) async {
      final written = <String, ({Map? written, FakeNotification? sent})>{};
      Map? appMetadataAt(String atSign, String key) {
        final record = harness.server[atSign].recordAt(key);
        expect(record, isNotNull, reason: '$atSign holds $key');
        return Map.of(record!.metadata['appMetadata'] as Map);
      }

      FakeNotification? lastTo(String to, String key) =>
          harness.server[to].received.where((n) => n.key == key).lastOrNull;

      await PolicyInfoRpcRequestHandler(
        policyAtsign: policy.toAtsign(),
        namespace: DefaultArgs.namespace,
        handler: _Rules({daemon.toAtsign()}),
        atClient: atClient,
        onEvent: (_) async {},
      ).handleRequest(
        AtRpcReq.create(
          NPAAuthCheckRequest(
            daemonAtsign: daemon,
            daemonDeviceName: pump,
            daemonDeviceGroupName: 'default',
            clientAtsign: client,
          ).toJson(),
        ),
        daemon,
      );
      written['policy log'] = (
        written: null,
        sent: harness.server[policy].received
            .where(
              (n) => RegExp(
                '^$policy:\\d+\\.logs\\.policy\\.sshnp$policy\$',
              ).hasMatch(n.key),
            )
            .lastOrNull,
      );

      expect(
        await writePolicyHeartbeat(
          atClient,
          at: DateTime.now(),
          interval: const Duration(seconds: 60),
        ),
        isTrue,
      );
      written['heartbeat record'] = (
        written: appMetadataAt(policy, 'heartbeat.sshnp$policy'),
        sent: null,
      );

      const groupKey = '1.groups.policy.sshnp$policy';
      final groups = PolicyServiceWithAtClient(atClient: atClient);
      final group = await groups.createUserGroup(
        UserGroup.empty(name: 'admins', description: ''),
      );
      written['user group, created'] = (
        written: appMetadataAt(policy, groupKey),
        sent: lastTo(policy, '$policy:$groupKey'),
      );
      await groups.updateUserGroup(group..userAtSigns.add(client));
      written['user group, changed'] = (
        written: appMetadataAt(policy, groupKey),
        sent: lastTo(policy, '$policy:$groupKey'),
      );
      expect(
        written['user group, changed']!.sent,
        isNot(same(written['user group, created']!.sent)),
        reason: 'the change is sent as a notification of its own',
      );

      final hooks = nppOperationHooksForAtServer(
        atClient: atClient,
        domainNamespace: 'policy_v2',
        baseNamespace: DefaultArgs.namespace,
      );
      await hooks.prePutClient!(
        npp.Client(id: 'c1', name: 'A', atSign: client),
      );
      await hooks.prePutClientGroup!(npp.ClientGroup(id: 'g1', name: 'G'));
      await hooks.prePutClientGroupMember!(
        npp.ClientGroupMember(id: 'm1', clientId: 'c1', clientGroupId: 'g1'),
      );
      await hooks.prePutDaemon!(npp.Daemon(id: 'd1', atSign: daemon));
      await hooks.prePutService!(
        npp.Service(
          id: 's1',
          daemonId: 'd1',
          deviceName: pump,
          deviceGroupName: '__none__',
        ),
      );
      await hooks.prePutServiceACL!(
        npp.ServiceACL(
          id: 'a1',
          serviceId: 's1',
          clientGroupId: 'g1',
          permitOpen: 'localhost:22',
        ),
      );
      for (final (kind, id) in [
        ('client', 'c1'),
        ('client_group', 'g1'),
        ('client_group_member', 'm1'),
        ('daemon', 'd1'),
        ('service', 's1'),
        ('service_acl', 'a1'),
      ]) {
        written['policy rule $kind'] = (
          written: appMetadataAt(policy, '$id.$kind.policy_v2.sshnp$policy'),
          sent: null,
        );
      }

      await NPAImpl(
        atClient: atClient,
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign()}),
        eventLoggingAtsign: null,
      ).shareEventLoggingConfigWithAtsigns(
        config: AtEventConfig(
          atSign: '@events'.toAtsign(),
          topic: 'abcdefgh.events.logging.sshnp',
          ttln: 60000,
        ),
        atSigns: [daemon.toAtsign()],
        namespace: DefaultArgs.eventLoggingNamespace,
      );
      written['events config'] = (
        written: appMetadataAt(
          policy,
          '$daemon:config.events.logging.sshnp$policy',
        ),
        sent: lastTo(daemon, '$daemon:config.events.logging.sshnp$policy'),
      );
      return written;
    }

    test('31. By default, a v6 policy service, np_admin or npp command writes'
        ' its own Atsign\'s records and the events config legacy', () async {
      final harness = NoPortsHarness.create(
        atSigns: {client, daemon, relay, policy},
      );
      final atClient = await policyBeside(harness, true);

      final written = await writeRecords(harness, atClient);

      expect(written.keys, hasLength(11));
      for (final MapEntry(key: what, value: (:written, :sent))
          in written.entries) {
        if (written != null) {
          expect(
            written['providerId'],
            legacyCryptoProviderId,
            reason: 'the $what is written with legacy encryption',
          );
        }
        if (what == 'policy log' || what.startsWith('user group')) {
          expect(sent, isNotNull, reason: 'the $what was sent');
        }
        if (sent != null) legacy(sent);
      }
    }, timeout: long);

    test('32. With "--no-allow-legacy-encryption", a v6 policy service,'
        ' np_admin or npp command writes those records post-quantum',
        () async {
      final harness = NoPortsHarness.create(
        atSigns: {client, daemon, relay, policy},
      );
      final atClient = await policyBeside(harness, false);

      final written = await writeRecords(harness, atClient);

      expect(written.keys, hasLength(11));
      for (final MapEntry(key: what, value: (:written, :sent))
          in written.entries) {
        if (written != null) {
          expect(
            written['providerId'],
            aesGcm,
            reason: 'the $what is written with post-quantum encryption',
          );
          expect(
            written['ckNs'],
            'sshnp',
            reason: 'the $what is sealed to a key at "sshnp"',
          );
        }
        if (what == 'events config') {
          expect(sent, isNotNull, reason: 'the events config reached @d');
          sealedTo(harness, sent!, daemon, 'sshnp');
          continue;
        }
        if (what == 'policy log' || what.startsWith('user group')) {
          expect(sent, isNotNull, reason: 'the $what was sent');
        }
        if (sent != null) sealedToOwn(harness, sent, policy, 'sshnp');
      }
    }, timeout: long);
  });

  group('A send nothing waits on says at SHOUT when it is not sent', () {
    const events = '@events';
    const refused =
        'has no post-quantum key, so nothing was sent to it;'
        ' this program does not allow legacy encryption'
        ' (--no-allow-legacy-encryption), so it does not send'
        ' with the encryption earlier releases use';

    /// Waits until [records] hold a message [matches] accepts, at most 20
    /// seconds, and answers the first.
    Future<LogRecord> logged(
      List<LogRecord> records,
      bool Function(String message) matches,
    ) async {
      final watch = Stopwatch()..start();
      while (true) {
        for (final r in [...records]) {
          if (matches(r.message)) return r;
        }
        if (watch.elapsed > const Duration(seconds: 20)) {
          fail('nothing logged it: ${records.map((r) => r.message)}');
        }
        await Future.delayed(const Duration(milliseconds: 100));
      }
    }

    test('an event, to an events Atsign with no post-quantum key', () async {
      final harness = NoPortsHarness.create(
        atSigns: {client, daemon, relay, events},
      );
      final echo = await startEchoServer();
      final records = logsFromStart();
      final sshnpd = await v6Daemon(harness, echo: echo);
      final config = AtEventConfig(
        atSign: events.toAtsign(),
        topic: 'abc12345.events.logging.sshnp',
        ttln: 60000,
      );
      for (final event in ['first', 'second']) {
        await sshnpd.logEvent(config, {'event': event});
      }
      await sshnpd.closeEventLogger();

      const line =
          'Did not send event'
          ' $events:abc12345.events.logging.sshnp$daemon: $events $refused';
      expect(
        [
          for (final r in records)
            if (r.message.startsWith('Did not send event'))
              (r.level, r.message),
        ],
        [(Level.SHOUT, line)],
        reason: 'it says so once a minute, not for each event',
      );
      expect(harness.server[events].received, isEmpty);
    }, timeout: long);

    test('the session logging config, to a relay with no post-quantum'
        ' key', () async {
      final harness = NoPortsHarness.create(
        atSigns: {client, daemon, relay, events},
      );
      final echo = await startEchoServer();
      final records = logsFromStart();
      await harness.startRelay();
      await v6Daemon(
        harness,
        echo: echo,
        configure: (daemon) => daemon.elc = AtEventConfig(
          atSign: events.toAtsign(),
          topic: 'abc12345.events.logging.sshnp',
          ttln: 60000,
        ),
      );
      final alice = await v6Client(harness, flag: true);

      await sessionOpens(alice, echo);

      final said = await logged(
        records,
        (m) => RegExp(
          '^Did not send $relay:\\S+$daemon: $relay ${RegExp.escape(refused)}\$',
        ).hasMatch(m),
      );
      expect(said.level, Level.SHOUT);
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

/// Rules letting every client of [daemons] in.
class _Rules implements NPARequestHandler {
  _Rules(this.daemons);

  final Set<Atsign> daemons;

  @override
  bool hasRulesFor(Atsign daemonAtsign) => daemons.contains(daemonAtsign);

  @override
  Future<NPAAuthCheckResponse> doAuthCheck(NPAAuthCheckRequest request) async =>
      NPAAuthCheckResponse(
        authorized: true,
        message: 'allowed',
        permitOpen: ['*:*'],
      );
}
