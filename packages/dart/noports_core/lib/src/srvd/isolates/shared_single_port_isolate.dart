import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:at_utils/at_logger.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/srv/srv_impl.dart';
import 'package:noports_core/src/srvd/isolates/connection_tracker.dart';
import 'package:noports_core/src/srvd/isolates/relay_worker.dart';
import 'package:noports_core/src/srvd/isolates/types.dart';
import 'package:noports_core/src/srvd/relay_auth_verifiers.dart';
import 'package:noports_core/src/srvd/session_info.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:socket_connector/socket_connector.dart';

/// - Binds to the required port (in [run])
/// - [startSession] handles requests from the main isolate to start sessions
///   (sessionID, sideA atSign, sideB atSign), and is responsible for
///   - creating the SocketConnector
///   - Creating a SessionInfo and adding to the [sessions] Map
///   - Removing from [sessions] when the SocketConnector is `done`
/// - [socketHandler] handles new sockets
///   - creates a RelayAuthVerifier for the new socket
///   - verifies the socket's authentication
///   - checks that the socket is for a currently live session
///   - checks the socket is signed by that session's atSign for the side it
///     claims
///   - Assigns verified sockets to that session's SocketConnector
class SinglePortWorker extends RelayWorker {
  final String address;
  final bool useTLS;
  final int bindPort;
  final Completer stopped = Completer();
  ServerSocket? _serverSocket;
  SecureServerSocket? _secureServerSocket;

  Map<String, SessionInfo> sessions = {};

  /// One per live session, completing once its connector is done and main
  /// has been sent its sessionComplete.
  final Set<Future<void>> _completions = {};

  /// The tracker of each live session, until it has reported the session
  /// complete.
  final Set<ConnectionTracker> _trackers = {};

  /// How long a side's close waits for its pending data before the side is
  /// destroyed.
  final Duration closeFlushTimeout;

  /// How often each session's progress is reported to main.
  final Duration progressInterval;

  /// Each connector's grace period: how long from its creation it waits for
  /// connections before closing itself once none is established.
  final Duration connectorTimeout;

  /// How long a connection stays open with nothing relayed once one of its
  /// sides has ended; zero closes it as soon as either side ends. The worker
  /// does not check it: `SrvdImpl` keeps it within zero to
  /// [tunnelHalfCloseTimeout], and `SocketConnector` refuses a value outside
  /// its own limits when the session starts. See
  /// [SocketConnector.halfCloseTimeout].
  final Duration halfCloseTimeout;

  SinglePortWorker({
    required super.toMain,
    required super.logTraffic,
    required super.verbose,
    required super.loggingTag,
    required this.address,
    required this.useTLS,
    required this.bindPort,
    this.closeFlushTimeout = SocketConnector.defaultCloseFlushTimeout,
    this.progressInterval = defaultProgressInterval,
    this.connectorTimeout = SocketConnector.defaultTimeout,
    required this.halfCloseTimeout,
  }) {
    reqHandlers['start'] = startSession;
    reqHandlers['stop'] = stop;
    reqHandlers['endSession'] = endSession;
  }

  /// Why a single-port session with [params] can't be started, or null if it
  /// can: the single port accepts only sockets that both authenticate with
  /// ESCR, by the modes the request applies to its sides.
  static String? whyRefused(SrvdSessionParams params) {
    if (params.sideAMode != RelayAuthMode.escr ||
        params.sideBMode != RelayAuthMode.escr) {
      return params.relayAuthModes == null
          ? 'relayAuthMode may not be "payload" on port 443'
          : 'relayAuthModes may not name "payload" on port 443';
    }
    if (!(params.authenticateSocketA && params.authenticateSocketB)) {
      return 'both sides must authenticate on port 443';
    }
    return null;
  }

  @override
  Future<String> lookup(String sessionId, String atKey) async {
    SessionInfo? si = sessions[sessionId];
    if (si == null) {
      throw StateError('Cannot lookup $atKey - session $sessionId has ended');
    }
    if (si.lookups[atKey] != null) {
      return si.lookups[atKey]!;
    } else {
      final resp = await rpcToMain(
        IIRequest.create('lookup', {'key': atKey, 'sessionId': sessionId}),
      );
      si.lookups[atKey] = resp.payload;
      return resp.payload;
    }
  }

  @override
  Future<bool> isSessionActive(String sessionId) async {
    return sessions.containsKey(sessionId);
  }

  @override
  Future<String> getRelayAuthAesKey(String sessionId) async {
    SessionInfo? si = sessions[sessionId];
    if (si == null) {
      throw StateError(
        'Cannot getRelayAuthAesKey'
        ' - session $sessionId has ended',
      );
    }
    return si.params.relayAuthAesKey!;
  }

  /// Try to bind a ServerSocket to [bindPort], then listen to it
  /// Wait until the isolate is stopped
  @override
  Future<void> run() async {
    try {
      // Try to bind to the port
      if (useTLS) {
        // We will create a SecureServerSocket with a security context which
        // expects certs etc to be in a particular place.
        throw UnimplementedError('Not yet implemented');
        // final _serverSocket = await SecureServerSocket.bind(....);
      } else {
        try {
          _serverSocket = await ServerSocket.bind(address, bindPort);
          _serverSocket!.listen(socketHandler);
        } catch (e) {
          toMain.send(IIRequest.create('handleIsolateFailure', e.toString()));
        }
      }

      // Wait until session is ended
      await stopped.future;
      logger.shout('Isolate exiting');
    } catch (e) {
      logger.shout('run() caught error $e - isolate will exit');
      await _stop();
    }

    Isolate.current.kill();
  }

  void socketHandler(Socket socket) async {
    String sockStr = 'new socket';
    try {
      // asking for remoteAddress and remotePort may throw an exception
      // hence we put it within the try-catch block
      sockStr = 'host ${socket.remoteAddress} port ${socket.remotePort}';
      final rav = RelayAuthVerifierESCR(
        'to port $bindPort from $sockStr',
        this,
      );
      if (verbose) {
        logger.info('New connection from $sockStr');
      }

      bool authenticated;
      Stream<Uint8List>? verifiedSocketStream;
      (authenticated, verifiedSocketStream) = await rav
          .verifySocketAuth(socket)
          .timeout(Duration(seconds: 10));
      if (authenticated) {
        logger.info(
          'Authenticated socket connection verified'
          ' for ${rav.atSign}'
          ' in session ${rav.sessionId!}',
        );
      } else {
        throw Exception(
          'verifySocketAuth did not throw an exception,'
          ' but authenticated is false',
        );
      }

      if (rav.sessionId == null || rav.atSign == null || rav.isSideA == null) {
        throw Exception(
          'Verified? But sessionId == ${rav.sessionId} and atSign == ${rav.atSign} and isSideA == ${rav.isSideA}',
        );
      }
      String sessionId = rav.sessionId!;
      String atSign = rav.atSign!;
      if (!(await isSessionActive(sessionId))) {
        throw Exception('Session not active: $sessionId');
      }
      SessionInfo si = sessions[sessionId]!;
      final expected = rav.isSideA! ? si.atSignA : si.atSignB;
      if (atSign != expected) {
        throw Exception(
          'Connection from $atSign'
          ' for side ${rav.isSideA! ? 'A' : 'B'} of session $sessionId,'
          ' which expects $expected',
        );
      }
      reportSigningKey(sessionId, rav.signingKeyUri!);
      Side side = Side(socket, rav.isSideA!);

      side.stream = verifiedSocketStream!;

      unawaited(
        si.connector!.handleSingleConnection(side).catchError((err) {
          side.socket.destroy();
        }),
      );
    } catch (e) {
      logger.info('Error "$e" while authenticating socket from $sockStr');
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  Future<void>? _stopping;

  /// Closes the listeners and every session, then waits for each session's
  /// sessionComplete to be sent before completing [stopped]; runs once.
  Future<void> _stop() => _stopping ??= _closeAll();

  Future<void> _closeAll() async {
    for (final tracker in _trackers) {
      tracker.stopping();
    }
    try {
      await _serverSocket?.close();
      await _secureServerSocket?.close();
    } catch (e) {
      logger.shout('Error $e while closing server socket');
    }
    // NOTE killing this isolate leaves its sockets open, so close them first.
    for (final si in sessions.values) {
      si.connector?.close();
    }
    await Future.wait(_completions.toList());
    stopped.complete();
  }

  @override
  Future<void> stop([IIRequest? req]) async {
    if (!stopped.isCompleted) {
      if (req?.payload != false) {
        logger.shout('Stopped by main');
      }
      await _stop();
    }
  }

  /// Ends the session whose id is the request's payload at once: destroys
  /// its sockets, then closes its connections, so that no side is given
  /// time to take its pending data.
  Future<void> endSession(IIRequest req) async {
    final SocketConnector? connector = sessions[req.payload]?.connector;
    if (connector == null) return;
    destroySockets(
      connector,
      _trackers.where((t) => t.sessionId == req.payload).firstOrNull,
    );
    connector.close();
  }

  Future<void> startSession(IIRequest req) async {
    SrvdSessionParams params = req.payload;
    logger.info(
      'Starting socket connector session ${params.sessionId}'
      ' for ${params.atSignA} to ${params.atSignB}',
    );

    // NOTE a start for a live id is refused without telling main, since
    // main's record of that id is the live session's.
    if (sessions.containsKey(params.sessionId)) {
      logger.shout('Cannot start; session ${params.sessionId} already started');
      return;
    }

    final refusal = whyRefused(params);
    if (refusal != null) {
      logger.shout('Not starting session ${params.sessionId}: $refusal');
      toMain.send(
        IIRequest.create('startRefused', {
          'sessionId': params.sessionId,
          'reason': refusal,
        }),
      );
      return;
    }

    AtSignLogger sessionLogger = AtSignLogger(
      ' relay session ${params.sessionId} ',
    );
    final connector = SocketConnector(
      verbose: verbose,
      logTraffic: logTraffic,
      logger: ioSinkForLogger(sessionLogger),
      timeout: connectorTimeout,
      closeFlushTimeout: closeFlushTimeout,
      halfCloseTimeout: halfCloseTimeout,
    );
    final tracker = ConnectionTracker(
      sessionId: params.sessionId,
      toMain: toMain,
      opened: connector.connectionStream,
      closed: connector.connectionClosedStream,
      stats: () => connector.stats,
      closeFlushTimeout: closeFlushTimeout,
      progressInterval: progressInterval,
    );
    _trackers.add(tracker);

    sessions[params.sessionId] = SessionInfo(
      params: params,
      connector: connector,
    );

    // When the session ends, we want to clean it up
    final Future<void> completion = connector.done.whenComplete(() async {
      logger.shout('sc.done for ${params.sessionId}');
      sessions.remove(params.sessionId);
      await tracker.complete();
      _trackers.remove(tracker);
    });
    _completions.add(completion);
    unawaited(completion.whenComplete(() => _completions.remove(completion)));
  }
}
