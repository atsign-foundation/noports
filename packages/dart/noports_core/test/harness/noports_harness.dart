import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/memory.dart';
import 'package:noports_core/src/common/features.dart';
import 'package:noports_core/src/common/public_lookup.dart';
import 'package:noports_core/srvd.dart';
import 'package:noports_core/src/srvd/srvd_impl.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/srv.dart' show Srv;
import 'package:noports_core/utils.dart' show PostQuantumOptions;
import 'package:test/test.dart';

import 'fake_atserver.dart';

/// A client, a daemon and a relay, each its own atSign on one
/// [FakeAtServer], with real NoPorts components on top, torn down after the
/// test that built them.
class NoPortsHarness {
  NoPortsHarness._(this.server, this.home);

  final FakeAtServer server;

  /// A home directory for the daemon, so nothing touches the real `~/.ssh`.
  final Directory home;

  static const clientAtSign = '@alice';
  static const daemonAtSign = '@bob';
  static const relayAtSign = '@relay';
  static const device = 'harness';

  /// A harness whose atSigns exist but whose daemon and relay aren't running:
  /// [clientAtSign], [daemonAtSign] and [relayAtSign], or [atSigns] when
  /// given.
  static NoPortsHarness create({Set<String>? atSigns}) {
    // NOTE: a client keeps each daemon device's live ping answer for the life
    // of the process, so each harness starts as a new process would
    SshnpdChannel.forgetLiveAnswers();
    final server = FakeAtServer();
    for (final atSign in atSigns ?? {clientAtSign, daemonAtSign, relayAtSign}) {
      server.addAtSign(atSign);
    }
    final home = Directory.systemTemp.createTempSync('noports_harness');
    final harness = NoPortsHarness._(server, home);
    final loggingHandler = AtSignLogger.defaultLoggingHandler;
    addTearDown(() async {
      await harness._tearDown();
      AtSignLogger.defaultLoggingHandler = loggingHandler;
      home.deleteSync(recursive: true);
      expect(
        harness.refused,
        isEmpty,
        reason: 'a daemon reached for what its test did not allow',
      );
    });
    return harness;
  }

  /// What a daemon this harness started was stopped from reaching: an ssh
  /// session its test did not allow, or a connection anywhere but a loopback
  /// port other than 22.
  final List<String> refused = [];

  /// Runs [body] where a daemon's connections reach only loopback ports
  /// other than 22, noting in [refused] each it is stopped from making.
  Future<void> _onLoopbackOnly(Future<void> Function() body) {
    final Zone outside = Zone.current;

    /// Null when a daemon may connect to [host]:[port], else why not.
    SocketException? refusal(dynamic host, int port) {
      // NOTE: a unix socket never leaves the machine, which is all this
      // zone polices, so it counts as loopback.
      if (host is InternetAddress && host.type == InternetAddressType.unix) {
        return null;
      }
      final bool loopback = host is InternetAddress
          ? host.isLoopback
          : host == 'localhost' ||
              (InternetAddress.tryParse('$host')?.isLoopback ?? false);
      if (loopback && port != 22) return null;
      refused.add('a connection to $host:$port');
      return SocketException('a harness daemon connects to $host:$port only'
          ' when its test allows it');
    }

    return IOOverrides.runZoned(
      body,
      socketConnect: (host, port, {sourceAddress, sourcePort = 0, timeout}) {
        final SocketException? why = refusal(host, port);
        if (why != null) return Future.error(why);
        return outside.run(
          () => Socket.connect(
            host,
            port,
            sourceAddress: sourceAddress,
            sourcePort: sourcePort,
            timeout: timeout,
          ),
        );
      },
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
        final SocketException? why = refusal(host, port);
        if (why != null) return Future.error(why);
        return outside.run(
          () => Socket.startConnect(
            host,
            port,
            sourceAddress: sourceAddress,
            sourcePort: sourcePort,
          ),
        );
      },
    );
  }

  final List<AtClient> _clients = [];
  final List<FakeHttpSurface> _surfaces = [];
  final List<SshnpdImpl> _daemons = [];
  SrvdImpl? relay;

  /// The last daemon started.
  SshnpdImpl? get daemon => _daemons.lastOrNull;

  /// The public records the relay has asked for over HTTP.
  late final FakeHttpSurface relayHttp;

  /// A loopback port that accepts connections and closes them, standing in
  /// for the relay's own listener when its latency is measured.
  ServerSocket? relayListener;

  /// The public records the last daemon started has asked for over HTTP.
  late FakeHttpSurface daemonHttp;

  /// A [DirectPublicLookup] for [atClient] that finds every atSign on
  /// [surface], with each lookup giving up after [timeout].
  DirectPublicLookup lookupOn(
    FakeHttpSurface surface,
    AtClient atClient, {
    Duration timeout = DirectPublicLookup.defaultTimeout,
  }) =>
      DirectPublicLookup(
        atClient,
        addressFinder: surface.addressFinder,
        timeout: timeout,
        scheme: 'http',
      );

  /// A client for [atSign], authenticated as [enrollment] (by default its
  /// first) from [keys] when given, under [posture], or with the preference
  /// [postQuantum] makes when given.
  Future<AtClient> openClient(
    String atSign, {
    required String namespace,
    FakeEnrollment? enrollment,
    WrittenAtKeysIo? keys,
    PqPosture posture = PqPosture.legacy,
    Set<SigningAlgoType>? dataSigningKeyAlgorithms,
    PostQuantumOptions? postQuantum,
  }) async {
    final fake = server[atSign];
    final client = await Atsign(atSign).open(
      keys: keys ??
          InMemoryAtKeysIo.holding(
            atSign,
            (enrollment ?? fake.firstEnrollment).keys,
          ),
      preference: (postQuantum?.preference() ??
          AtClientPreference(
            posture: posture,
            dataSigningKeyAlgorithms: dataSigningKeyAlgorithms,
          ))
        ..namespace = namespace
        ..rootDomain = 'fake.atserver.test'
        ..notificationReplay = const NotificationReplay.connect()
        ..atClientParticulars = (AtClientParticulars()
          ..appName = 'noports_harness'),
      storage: InMemoryAtClientStorage(atSign: atSign),
      lookUps: server.lookUps,
      secondaryAddressFinder: server.addressFinder,
      serviceFactory: server.serviceFactory,
    );
    _clients.add(client);
    return client;
  }

  /// Starts srvd on [atSign] as [enrollment] (by default its first), with
  /// the preference [postQuantum] makes when given, re-checking live
  /// sessions' client data signing keys every [signingKeyCheckInterval],
  /// and looking public records up over HTTP on
  /// [relayHttp], each lookup giving up after [lookupTimeout]. Its discover
  /// answer names [relayListener]'s port, so clients and daemons can measure
  /// it. With [telemetryCollector] it sends telemetry to that atSign.
  Future<SrvdImpl> startRelay({
    String atSign = relayAtSign,
    FakeEnrollment? enrollment,
    PostQuantumOptions? postQuantum,
    PqPosture posture = PqPosture.legacy,
    Set<SigningAlgoType>? dataSigningKeyAlgorithms,
    Duration signingKeyCheckInterval = defaultSigningKeyCheckInterval,
    Duration lookupTimeout = DirectPublicLookup.defaultTimeout,
    String? telemetryCollector,
  }) async {
    final atClient = await openClient(
      atSign,
      namespace: Srvd.namespace,
      enrollment: enrollment,
      postQuantum: postQuantum,
      posture: posture,
      dataSigningKeyAlgorithms: dataSigningKeyAlgorithms,
    );
    relayHttp = await server.serveHttp();
    _surfaces.add(relayHttp);
    final listener = relayListener = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    listener.listen((socket) => socket.destroy());
    final relay = this.relay = SrvdImpl(
      atClient: atClient,
      atSign: atSign.toAtsign(),
      homeDirectory: home.path,
      atKeysFilePath: home.path,
      managerAtsign: 'open',
      ipAddress: '127.0.0.1',
      logTraffic: false,
      verbose: false,
      bind443: false,
      localBindPort443: 443,
      signingKeyCheckInterval: signingKeyCheckInterval,
      publicLookup: lookupOn(relayHttp, atClient, timeout: lookupTimeout),
      telemetry: telemetryCollector == null
          ? null
          : SrvdImpl.relayTelemetryFor(
              atClient: atClient,
              collector: telemetryCollector,
              version: '1.0.0',
            ),
    )..discoverPort = listener.port;
    await relay.init();
    await relay.run();
    return relay;
  }

  /// Starts sshnpd on [atSign] as [enrollment] (by default its first) or
  /// from [keys], with the preference [postQuantum] makes when given,
  /// managed by [managerAtsigns] (with
  /// [policyAtSign] as its policy service, when given) and permitted to open
  /// [permitOpen], sharing its device info with its managers when
  /// [makeDeviceInfoVisible]. With [advertisesEscr] false its ping names
  /// neither ESCR relay authentication nor a signing key URI, as a daemon
  /// that predates ESCR does;
  /// with [strict] it verifies each request's signature. It checks clients'
  /// enrollments every [clientKeyCheckInterval], and with
  /// [requireEnrollmentSignature] refuses requests not signed with one. With
  /// [inline] false it runs each session's srv as a process, as it does
  /// unless `SRV_INLINE` is set. It looks public records up over HTTP on
  /// [daemonHttp]. With [addSshPublicKeys] it adds the ssh public keys its
  /// clients send, with [sshPublicKeyPermissions]. It runs as [device].
  /// [configure] is handed the daemon before it reads its grants. It starts
  /// an ssh session only with [startsSsh], and connects only to loopback
  /// ports other than 22; [refused] notes what it was stopped from, and the
  /// test fails when that is anything, except an ssh session refused as
  /// [refusesSsh] says its test expects.
  Future<SshnpdImpl> startDaemon({
    required List<String> permitOpen,
    String atSign = daemonAtSign,
    String device = NoPortsHarness.device,
    List<String> managerAtsigns = const [clientAtSign],
    String? policyAtSign,
    FakeEnrollment? enrollment,
    WrittenAtKeysIo? keys,
    PostQuantumOptions? postQuantum,
    bool makeDeviceInfoVisible = false,
    bool advertisesEscr = true,
    bool strict = false,
    Duration clientKeyCheckInterval =
        const Duration(seconds: DefaultSshnpdArgs.clientKeyCheckSecs),
    bool requireEnrollmentSignature = false,
    bool unixSockets = false,
    bool inline = true,
    PqPosture posture = PqPosture.legacy,
    Set<SigningAlgoType>? dataSigningKeyAlgorithms,
    bool addSshPublicKeys = false,
    String sshPublicKeyPermissions = '',
    void Function(SshnpdImpl daemon)? configure,
    bool startsSsh = false,
    bool refusesSsh = false,
    SupportedSshClient? sshClient,
  }) async {
    if (!inline && Srv.localBinaryPathOverride == null) {
      throw StateError(
        'a harness daemon runs srv as a process only in place of a stand-in'
        ' set with Srv.localBinaryPathOverride',
      );
    }
    final atClient = await openClient(
      atSign,
      namespace: DefaultArgs.namespace,
      enrollment: enrollment,
      keys: keys,
      postQuantum: postQuantum,
      posture: posture,
      dataSigningKeyAlgorithms: dataSigningKeyAlgorithms,
    );
    daemonHttp = await server.serveHttp();
    _surfaces.add(daemonHttp);
    final daemon = SshnpdImpl(
      atClient: atClient,
      username: 'harness',
      homeDirectory: home.path,
      device: device,
      managerAtsigns: managerAtsigns,
      policyManagerAtsign: policyAtSign?.toAtsign(),
      sshClient: sshClient,
      makeDeviceInfoVisible: makeDeviceInfoVisible,
      addSshPublicKeys: addSshPublicKeys,
      localSshdPort: 22,
      sshPublicKeyPermissions: sshPublicKeyPermissions,
      ephemeralPermissions: '',
      sshAlgorithm: SupportedSshAlgorithm.ed25519,
      deviceGroup: 'default',
      version: '1.0.0',
      permitOpen: permitOpen,
      strict: strict,
      clientKeyCheckInterval: clientKeyCheckInterval,
      requireEnrollmentSignature: requireEnrollmentSignature,
      unixSockets: unixSockets,
      inline: inline,
      publicLookup: lookupOn(daemonHttp, atClient),
    );
    _daemons.add(daemon);
    (daemon.pingResponse['supportedFeatures'] as Map)[
        DaemonFeature.supportsRamEscr.name] = advertisesEscr;
    if (!advertisesEscr) daemon.pingResponse.remove('publicSigningKeyUri');
    if (!startsSsh) {
      daemon.beforeSshSession = (session) {
        if (!refusesSsh) refused.add(session);
        throw StateError('a harness daemon starts no $session unless its'
            ' test allows it');
      };
    }
    configure?.call(daemon);
    await _onLoopbackOnly(() async {
      await daemon.init();
      await daemon.run();
    });
    return daemon;
  }

  Future<void> _tearDown() async {
    for (final daemon in _daemons.reversed) {
      await daemon.stop();
    }
    await relay?.stop();
    await relayListener?.close();
    for (final surface in _surfaces) {
      await surface.close();
    }
    for (final client in _clients.reversed) {
      await client.stop();
    }
  }
}

/// A loopback server that writes back whatever it reads, closed after the
/// test that started it.
Future<ServerSocket> startEchoServer() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) => socket.listen(socket.add, onDone: socket.destroy));
  addTearDown(server.close);
  return server;
}
