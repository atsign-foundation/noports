import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/enrollment_signature.dart'
    show signAndWrapRequest;
import 'package:noports_core/src/sshnp/util/srvd_channel/srvd_exec_channel.dart';
import 'package:noports_core/sshnp.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/utils.dart';
import 'package:socket_connector/socket_connector.dart';
import 'package:uuid/uuid.dart';

import '../common/features.dart';
import '../common/mixins/async_completion.dart';
import '../common/mixins/async_initialization.dart';
import '../common/streaming_logging_handler.dart';
import '../sshnp/impl/notification_request_message.dart';
import '../sshnp/util/srvd_channel/srvd_channel.dart';
import '../sshnp/util/srvd_channel/srvd_dart_channel.dart';
import '../sshnp/util/sshnpd_channel/daemon_ping_record.dart';
import '../sshnp/util/sshnpd_channel/sshnpd_channel.dart';
import '../sshnp/util/sshnpd_channel/sshnpd_default_channel.dart';

abstract interface class Npt {
  AtClient get atClient;

  NptParams get params;

  String get sessionId;

  String get namespace;

  /// Yields a string every time something interesting happens with regards to
  /// progress towards establishing the connection.
  Stream<String>? get progressStream;

  /// Yields every log message that is written to [stderr]
  Stream<String>? get logStream;

  /// - Sends request to rvd
  /// - Sends request to npd
  /// - Waits for success or error response, or time out after 10 secs
  /// - Run local srv which will bind to some port and connect to the rvd
  /// - Return the port which the local srv is bound to
  Future<int> run();

  /// - Sends request to rvd
  /// - Sends request to npd
  /// - Waits for success or error response, or time out after 10 secs
  /// - Run local srv which will bind to some port and connect to the rvd
  /// - Return the SocketConnector created by Npt
  Future<SocketConnector> runInline({int? localRvPort});

  /// Ends this session, closing the tunnel [runInline] started, if any, and
  /// completing [done]. A [runInline] still starting then closes the tunnel it
  /// opens and throws. A teardown step that fails is
  /// logged and the rest still run, so this never throws.
  Future<void> close();

  /// Completes when the session has ended, or when it failed to start.
  ///
  /// [run] and [runInline] guarantee this by closing on their way out when
  /// startup throws, so callers may always await [done] without first having
  /// to call [close] themselves.
  Future get done;

  factory Npt.create({
    required NptParams params,
    required AtClient atClient,
    Stream<String>? logStream,
  }) {
    return _NptImpl(params: params, atClient: atClient, logStream: logStream);
  }

  static ArgParser createArgParser() {
    ArgParser parser = ArgParser(
      usageLineLength: stdout.hasTerminal ? stdout.terminalColumns : null,
    );

    return parser;
  }
}

abstract class NptBase implements Npt {
  @override
  final AtClient atClient;

  @override
  final NptParams params;

  @override
  final String sessionId;

  @override
  final String namespace;

  static final StreamingLoggingHandler _slh = StreamingLoggingHandler(
    AtSignLogger.defaultLoggingHandler,
  );

  final StreamController<String> _progressStreamController =
      StreamController<String>.broadcast();

  /// Subclasses should use this method to generate progress messages
  sendProgress(String message) {
    _progressStreamController.add(message);
  }

  /// Yields a string every time something interesting happens with regards to
  /// progress towards establishing the connection.
  @override
  Stream<String>? get progressStream => _progressStreamController.stream;

  /// Yields every log message that is written to [stderr]
  @override
  final Stream<String>? logStream;

  final logger = AtSignLogger(' Npt ');

  bool sendControlHeartbeats = false;

  NptBase({required this.params, required this.atClient, this.logStream})
    : sessionId = Uuid().v4(),
      namespace = '${params.device}.${DefaultArgs.namespace}' {
    AtSignLogger.defaultLoggingHandler = _slh;
    logger.level = params.verbose ? 'info' : 'shout';
  }
}

class _NptImpl extends NptBase
    with AsyncInitialization, AsyncDisposal, AtClientBindings {
  SshnpdDefaultChannel get sshnpdChannel => _sshnpdChannel;
  late final SshnpdDefaultChannel _sshnpdChannel;

  late final SrvdChannel _srvdChannel;

  final Completer _completer = Completer();

  SocketConnector? _inlineConnector;

  /// Set when [close] starts, so a startup still in flight can't hand back a
  /// tunnel afterwards.
  bool _closed = false;

  @override
  Future get done => _completer.future;

  _NptImpl({required super.params, required super.atClient, super.logStream}) {
    _sshnpdChannel = SshnpdDefaultChannel(
      atClient: atClient,
      params: params,
      sessionId: sessionId,
      namespace: namespace,
    );
    if (params.inline) {
      _srvdChannel = SrvdDartBindPortChannel(
        atClient: atClient,
        params: params,
        sessionId: sessionId,
      );
    } else {
      _srvdChannel = SrvdExecChannel(
        atClient: atClient,
        params: params,
        sessionId: sessionId,
      );
    }
  }

  @override
  Future<void> dispose() async {
    completeDisposal();
  }

  @override
  Future<void> close() async {
    _closed = true;
    Future<void> step(String name, FutureOr<void> Function() teardown) async {
      try {
        await teardown();
      } catch (e) {
        logger.warning('Session $sessionId: $name failed while closing: $e');
      }
    }

    await step('closing the tunnel', () => _inlineConnector?.close());
    await step(
      'cancelling the daemon channel',
      _sshnpdChannel.cancelSubscriptions,
    );
    await step(
      'cancelling the relay channel',
      _srvdChannel.cancelSubscriptions,
    );
    if (!_completer.isCompleted) {
      _completer.complete();
    }
  }

  @override
  @mustCallSuper
  Future<void> initialize() async {
    if (!isSafeToInitialize) return;

    logger.info('Initializing $runtimeType');

    try {
      await loadEnvelopeSigningKey(atClient);
    } catch (e) {
      logger.warning('Could not load the envelope signing key: $e');
    }

    /// Start the sshnpd payload handler
    await sshnpdChannel.callInitialization();

    List<DaemonFeature> requiredFeatures = [
      DaemonFeature.srAuth,
      DaemonFeature.srE2ee,
      DaemonFeature.supportsPortChoice,
      DaemonFeature.controlChannelHeartbeats,
    ];
    // NOTE: not DaemonFeature.supportsRamEscr: a daemon that cannot do ESCR
    // uses legacy on its own side
    if (!(params.timeout == DefaultArgs.srvTimeout)) {
      requiredFeatures.add(DaemonFeature.adjustableTimeout);
    }
    logger.info('Sending daemon feature check request');
    sendProgress('Sending daemon feature check request');

    Future<List<(DaemonFeature feature, bool supported, String reason)>>
    featureCheckFuture = sshnpdChannel.featureCheck(
      requiredFeatures,
      timeout: params.daemonPingTimeout,
    );
    // NOTE: it can fail before the first await below reaches it, or never be
    // awaited when an earlier step throws; an unhandled error kills the npt
    // binary, and the awaits below still see it.
    featureCheckFuture.ignore();

    final DaemonRelayAuthSupport? known = await sshnpdChannel
        .knownRelayAuthSupport();
    if (known == null) {
      sendProgress('Waiting for daemon feature check response');
      await featureCheckFuture;
    } else {
      await sshnpdChannel.pingSent;
    }
    _srvdChannel.daemonRelayAuthSupport =
        known ?? sshnpdChannel.liveRelayAuthSupport;

    /// Retrieve the srvd host and port pair
    sendProgress('Fetching host and port from srvd');
    await _srvdChannel.callInitialization();
    sendProgress('Received host and port from srvd');

    if (known != null) {
      sendProgress('Waiting for daemon feature check response');
    }
    List<(DaemonFeature, bool, String)> features = await featureCheckFuture;
    sendProgress('Received daemon feature check response');

    final bool recordCurrent = await sshnpdChannel.refreshPingRecord();

    await Future.delayed(Duration(milliseconds: 1));
    for (final (DaemonFeature feature, bool supported, String reason)
        in features) {
      if (feature == DaemonFeature.controlChannelHeartbeats) {
        if (supported) {
          sendProgress('Will send control channel heartbeats');
          sendControlHeartbeats = true;
        } else {
          sendProgress('Will not send control channel heartbeats');
          sendControlHeartbeats = false;
        }
        continue;
      }
      if (!supported) {
        if (reason.contains('timed out')) {
          throw TimeoutException('Ping to NoPorts daemon timed out');
        } else {
          throw SshnpError(reason);
        }
      }
    }

    sendProgress('Required daemon features are supported');

    _srvdChannel.failIfDaemonContradictsRequest(
      sshnpdChannel.liveRelayAuthSupport,
      recordCurrent: recordCurrent,
    );

    if (SrvdChannel.escrRequestedButUnreconcilable(
      explicitEscr:
          params.relayAuthModeExplicit &&
          params.relayAuthMode == RelayAuthMode.escr,
      only443: params.only443,
      authenticateDeviceToRvd: params.authenticateDeviceToRvd,
      autoDetect: _srvdChannel.autoDetectsRelayAuth,
      daemonSupportsEscr: sshnpdChannel.daemonSupportsRelayAuthEscr,
    )) {
      throw SshnpError(
        'This session requires ESCR relay auth on the device daemon (either'
        ' --only-port 443, or --relay-auth-mode escr through a relay that does'
        ' not auto-detect), but the daemon does not support ESCR. Upgrade the'
        ' daemon, or retry without --only-port 443 / --relay-auth-mode escr.',
      );
    }

    await _srvdChannel.sendDefinitiveAuthModes(
      daemonSupportsEscr: sshnpdChannel.daemonSupportsRelayAuthEscr,
    );

    completeInitialization();
  }

  /// Shared setup log for [run] and [runInline]
  /// returns [localRvPort]
  Future<int> _preRun() async {
    final String? hostProblem =
        UnixSocket.hostProblem(params.localHost) ??
        UnixSocket.hostProblem(params.remoteHost);
    if (hostProblem != null) {
      throw SshnpError(hostProblem);
    }

    /// Ensure that npt is initialized
    await callInitialization();

    var msg = 'Sending session request to the device daemon';
    logger.info(msg);
    sendProgress(msg);
    if (sshnpdChannel.twinKeys) {
      logger.info('Session will use twinned keys');
    }
    final sessionRequest = NptSessionRequest(
      sessionId: sessionId,
      rvdHost: _srvdChannel.rvdHost,
      rvdPort: _srvdChannel.daemonPort,
      authenticateToRvd: params.authenticateDeviceToRvd,
      relayAuthMode: _srvdChannel.daemonRelayAuthMode(
        daemonSupportsEscr: sshnpdChannel.daemonSupportsRelayAuthEscr,
      ),
      relayAuthAesKey: _srvdChannel.relayAuthAesKey,
      clientNonce: _srvdChannel.clientNonce,
      rvdNonce: _srvdChannel.rvdNonce,
      encryptRvdTraffic: params.encryptRvdTraffic,
      clientEphemeralPK: params.sessionKP.atPublicKey.publicKey,
      clientEphemeralPKType: params.sessionKPType.name,
      requestedPort: params.remotePort,
      requestedHost: params.remoteHost,
      timeout: params.timeout,
      twinKeys: sshnpdChannel.twinKeys,
      relayAtsign: _srvdChannel.supportsEventLogging
          ? params.srvdAtSign.toAtsign()
          : null,
    );
    final notifyPayload = await signAndWrapRequest(
      atClient,
      _srvdChannel,
      sessionRequest.toJson(),
    );
    logger.info(
      'Sending npt_request for session $sessionId to ${params.sshnpdAtSign}',
    );

    final routing = daemonSendRouting(atClient, device: params.device);
    final NotificationResult sent = await notify(
      AtKey()
        ..key = 'npt_request'
        ..namespace = namespace
        ..sharedBy = params.clientAtSign
        ..sharedWith = params.sshnpdAtSign
        ..metadata = deviceSendMetadata(ttl: 10000),
      notifyPayload,
      checkForFinalDeliveryStatus: false,
      waitForFinalDeliveryStatus: false,
      ttln: Duration(minutes: 1),
      sealToNamespace: routing.sealToNamespace,
      cryptoProviderId: routing.cryptoProviderId,
    );
    final String? why = whyNotSent(
      atClient,
      sent,
      what: 'its session request',
      peer: 'Device "${params.device}" on ${params.sshnpdAtSign}',
      device: params.device,
    );
    if (why != null) throw SshnpError(why);

    /// Wait for a response from sshnpd
    sendProgress('Waiting for response from the device daemon');
    SshnpdAck ack = await sshnpdChannel.waitForDaemonResponse();
    switch (ack) {
      case SshnpdAck.acknowledged:
        sendProgress('Received response from the device daemon');
      case SshnpdAck.acknowledgedWithErrors:
        throw SshnpError(
          'Error response from device daemon:'
          ' ${sshnpdChannel.errorReceived ?? ''}',
        );
      case SshnpdAck.notAcknowledged:
        throw SshnpError('No response from the device daemon');
    }

    int localRvPort;

    if (UnixSocket.isUnixHost(params.localHost)) {
      // A unix socket has no port
      sendProgress(
        'Will use local socket ${UnixSocket.pathOf(params.localHost!)}',
      );
      localRvPort = 0;
    } else if (params.localPort == 0) {
      sendProgress('Finding an available local port');

      /// Find a port to use - params.localHost is now a resolved IP address
      final bindAddress =
          InternetAddress.tryParse(params.localHost!) ??
          InternetAddress.loopbackIPv4; // Fallback if somehow not a valid IP

      final server = await ServerSocket.bind(bindAddress, 0);
      localRvPort = server.port;
      await server.close();
    } else {
      sendProgress('Will use local port ${params.localPort}');
      localRvPort = params.localPort;
    }

    return localRvPort;
  }

  @override
  Future<int> run() async {
    try {
      int localRvPort = await _preRun();

      /// Start srv
      if (params.inline) {
        // not detached
        await runInline(localRvPort: localRvPort);
      } else {
        sendProgress('Creating connection to socket rendezvous');

        await _srvdChannel.runSrv(
          localRvPort: localRvPort,
          aesC2D: sshnpdChannel.aesC2D,
          ivC2D: sshnpdChannel.ivC2D,
          aesD2C: sshnpdChannel.aesD2C,
          ivD2C: sshnpdChannel.ivD2C,
          multi: true,
          detached: true,
          timeout: params.timeout,
          controlChannelHeartbeat: sendControlHeartbeats
              ? params.controlChannelHeartbeat
              : null,
        );
        await close();
      }

      return localRvPort;
    } catch (_) {
      await close();
      rethrow;
    }
  }

  @override
  Future<SocketConnector> runInline({int? localRvPort}) async {
    try {
      localRvPort ??= await _preRun();
      sendProgress('Creating connection to socket rendezvous');
      if (!params.inline) {
        logger.warning(
          "WAT - runInline() was called but params.inline = false, running under the assumption that params.inline was meant to be true.",
        );
      }

      SocketConnector sc = await _srvdChannel.runSrv(
        localRvPort: localRvPort,
        aesC2D: sshnpdChannel.aesC2D,
        ivC2D: sshnpdChannel.ivC2D,
        aesD2C: sshnpdChannel.aesD2C,
        ivD2C: sshnpdChannel.ivD2C,
        multi: true,
        detached: false,
        timeout: params.timeout,
        controlChannelHeartbeat: sendControlHeartbeats
            ? params.controlChannelHeartbeat
            : null,
      );

      if (_closed) {
        sc.close();
        throw SshnpError('Session $sessionId was closed while it was starting');
      }
      _inlineConnector = sc;
      unawaited(
        sc.done.then((_) async {
          logger.info('SocketConnector done');
          await close();
        }),
      );

      return sc;
    } catch (_) {
      await close();
      rethrow;
    }
  }
}
