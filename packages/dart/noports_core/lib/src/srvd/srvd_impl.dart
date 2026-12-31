import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show min;
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:noports_core/events.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:noports_core/src/common/enrollment_signature.dart';
import 'package:noports_core/src/common/handle_server_events.dart';
import 'package:noports_core/src/common/noports_exception.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/src/common/public_lookup.dart';
import 'package:noports_core/src/common/types.dart'
    show RelayAuthMode, tunnelHalfCloseTimeout;
import 'package:noports_core/src/common/validation_utils.dart';
import 'package:noports_core/src/events/noports_event_types.dart';
import 'package:noports_core/src/srvd/build_env.dart';
import 'package:noports_core/src/srvd/isolates/port_pair_isolate.dart';
import 'package:noports_core/src/srvd/isolates/shared_single_port_isolate.dart';
import 'package:noports_core/src/srvd/loop_lag.dart';
import 'package:noports_core/src/srvd/session_info.dart';
import 'package:noports_core/src/srvd/srvd.dart';
import 'package:noports_core/src/srvd/srvd_params.dart';
import 'package:noports_core/src/srvd/srvd_util_mixin.dart';
import 'package:noports_core/src/srvd/telemetry/opted_in_list.dart';
import 'package:noports_core/src/srvd/telemetry/relay_telemetry.dart';
import 'package:noports_core/src/srvd/telemetry/relay_telemetry_names.dart';
import 'package:noports_core/src/version.dart';
import 'package:at_telemetry/at_telemetry.dart'
    show AtTelemetryNotificationExporter;
import 'package:socket_connector/socket_connector.dart';

import 'isolates/types.dart';
import 'srvd_session_params.dart';

@protected
class SrvdImpl
    with AtClientBindings, AtEventLogger, SrvdUtilMixin
    implements Srvd {
  @override
  final AtSignLogger logger = AtSignLogger(' srvd main ');
  @override
  AtClient atClient;
  @override
  final Atsign atSign;
  @override
  final String homeDirectory;
  @override
  final String atKeysFilePath;
  @override
  final String managerAtsign;
  @override
  final String ipAddress;
  @override
  final bool logTraffic;
  @override
  final bool bind443;
  @override
  final int localBindPort443;

  /// The port this relay's discover answer names when set, in place of 443
  /// with [bind443] and none without it.
  @visibleForTesting
  int? discoverPort;

  /// How often to re-check that the signing keys each live session's ESCR
  /// sockets were accepted with haven't been withdrawn; [Duration.zero] turns
  /// the check off, [reportedSigningKeyCheckInterval]'s included.
  final Duration signingKeyCheckInterval;

  /// How often to re-check the client data signing keys of the sessions
  /// [telemetry] reports, as well as every [signingKeyCheckInterval];
  /// [Duration.zero] leaves them to that re-check alone.
  final Duration reportedSigningKeyCheckInterval;

  /// How long the [reportedKeyLookup] srvd builds gives each lookup, finding
  /// the atServer's address included.
  final Duration reportedSigningKeyCheckDeadline;

  /// The [reportedSigningKeyCheckDeadline] srvd runs with.
  static const defaultReportedSigningKeyCheckDeadline = Duration(seconds: 2);

  /// The longest an atServer may take to answer for a reported session's
  /// key without that key's re-checks being spaced out.
  final Duration reportedSigningKeyPromptAnswer;

  /// The [reportedSigningKeyPromptAnswer] srvd runs with.
  static const defaultReportedSigningKeyPromptAnswer = Duration(seconds: 1);

  /// How many lookups the [reportedKeyLookup] srvd builds makes at once.
  static const reportedKeyLookupsAtOnce = 64;

  /// How many lookups the [reportedKeyLookup] srvd builds makes at once to
  /// one Atsign.
  static const reportedKeyLookupsPerAtSign = 8;

  /// How this relay looks up the `_apsk` records sockets sign with.
  final PublicLookup publicLookup;

  final PublicLookup? _reportedKeyLookup;

  /// How this relay looks up the keys of the sessions [telemetry] reports
  /// when it re-checks them every [reportedSigningKeyCheckInterval]: as
  /// [publicLookup] does and through its cache of atServer addresses, with
  /// connections and limits of its own, so that these re-checks and
  /// [publicLookup]'s lookups never wait on each other, and with
  /// [reportedSigningKeyCheckDeadline] for each lookup. A [publicLookup] of
  /// another kind serves both, and tells [reportedKeyAnswered] nothing.
  PublicLookup get reportedKeyLookup =>
      _builtReportedKeyLookup ??= _reportedKeyLookup ??
          switch (publicLookup) {
            final DirectPublicLookup direct => direct.sharingAddresses(
                timeout: reportedSigningKeyCheckDeadline,
                timeoutCoversAddress: true,
                maxConcurrent: reportedKeyLookupsAtOnce,
                maxPerAtSign: reportedKeyLookupsPerAtSign,
                onAnswered: reportedKeyAnswered,
              ),
            _ => publicLookup,
          };
  PublicLookup? _builtReportedKeyLookup;

  /// The telemetry this relay sends about its sessions; null when it was
  /// given no collector Atsign.
  final RelayTelemetry? telemetry;

  /// How often to log the event-loop lag; [Duration.zero] logs none.
  final Duration reportLoopLag;

  /// How long a relayed connection stays open with nothing relayed once one
  /// end has finished sending; zero closes it as soon as either end finishes.
  /// At most [tunnelHalfCloseTimeout].
  final Duration halfCloseTimeout;
  LoopLagProbe? _loopLag;

  Timer? _signingKeyCheckTimer;
  Timer? _reportedSigningKeyCheckTimer;
  final Set<String> _keysBeingChecked = {};

  /// What the re-checks of [checkReportedSigningKeys] have found, key by key.
  final Map<String, _ReportedKey> _reportedKeys = {};

  /// How many times [checkReportedSigningKeys] has run.
  int _reportedPasses = 0;

  @override
  bool verbose = false;

  @override
  @visibleForTesting
  bool initialized = false;

  Map<String, SessionInfo> sessions = {};

  /// The relay namespaces this relay's enrollment lets it serve, which a
  /// discover answer lists and outside which it handles no message; [init]
  /// sets them, and they stay for the whole run.
  @visibleForTesting
  List<String> servedNamespaces = const [Srvd.namespace];

  /// The subscription regex matching a key in any of [Srvd.namespaces].
  static final String subscriptionRegex =
      '\\.(?:${Srvd.namespaces.map(RegExp.escape).join('|')})@';

  final Set<String> _startingSessions = {};

  Isolate? isolate443;
  SendPort? toIsolate443;
  PortPair portPair443 = (443, 443);

  final List<StreamSubscription> _subscriptions = [];

  /// The relay isolates still running: where to send them requests, when
  /// they exit, and which sessions each carries.
  final Map<
      Isolate,
      ({
        Future<SendPort> toWorker,
        Future<void> exited,
        Iterable<String> Function() carries,
      })> _workers = {};

  bool _stopped = false;

  /// How long a worker has to exit after being told to stop before it is
  /// killed, which bounds the closes a stop waits for.
  @visibleForTesting
  static const workerStopTimeout = Duration(seconds: 5);

  @visibleForTesting
  int get runningWorkers => _workers.length;

  SrvdImpl({
    required this.atClient,
    required this.atSign,
    required this.homeDirectory,
    required this.atKeysFilePath,
    required this.managerAtsign,
    required this.ipAddress,
    required this.logTraffic,
    required this.verbose,
    required this.bind443,
    required this.localBindPort443,
    required this.signingKeyCheckInterval,
    this.reportedSigningKeyCheckInterval =
        defaultReportedSigningKeyCheckInterval,
    this.reportedSigningKeyCheckDeadline =
        defaultReportedSigningKeyCheckDeadline,
    this.reportedSigningKeyPromptAnswer =
        defaultReportedSigningKeyPromptAnswer,
    PublicLookup? publicLookup,
    PublicLookup? reportedKeyLookup,
    this.telemetry,
    this.reportLoopLag = Duration.zero,
    this.halfCloseTimeout = tunnelHalfCloseTimeout,
  })  : publicLookup = publicLookup ?? DirectPublicLookup(atClient),
        _reportedKeyLookup = reportedKeyLookup {
    if (halfCloseTimeout.isNegative ||
        halfCloseTimeout > tunnelHalfCloseTimeout) {
      throw ArgumentError.value(
        halfCloseTimeout,
        'halfCloseTimeout',
        'must be from zero to $tunnelHalfCloseTimeout',
      );
    }
    logger.hierarchicalLoggingEnabled = true;
    logger.logger.level = Level.SHOUT;
  }

  static Future<Srvd> fromCommandLineArgs(
    List<String> args, {
    AtClient? atClient,
    FutureOr<AtClient> Function(SrvdParams)? atClientGenerator,
    void Function(Object, StackTrace)? usageCallback,
    String version = packageVersion,
  }) async {
    try {
      SrvdParams p;
      try {
        p = await SrvdParams.fromArgs(args);
      } on FormatException catch (e) {
        throw ArgumentError(e.message);
      }

      if (!await File(p.atKeysFilePath).exists()) {
        throw ArgumentError('Unable to find .atKeys file: ${p.atKeysFilePath}');
      }

      AtSignLogger.root_level = 'SHOUT';
      if (p.verbose) {
        AtSignLogger.root_level = 'INFO';
      }
      if (p.debug) {
        AtSignLogger.root_level = 'FINEST';
      }

      if (atClient == null && atClientGenerator == null) {
        throw StateError('atClient and atClientGenerator are both null');
      }

      atClient ??= await atClientGenerator!(p);

      final String? collector = p.telemetryCollectorAtsign;
      var srvd = SrvdImpl(
        telemetry: collector == null
            ? null
            : relayTelemetryFor(
                atClient: atClient,
                collector: collector,
                version: version,
              ),
        atClient: atClient,
        atSign: p.atSign.toAtsign(),
        homeDirectory: p.homeDirectory,
        atKeysFilePath: p.atKeysFilePath,
        managerAtsign: p.managerAtsign,
        ipAddress: p.ipAddress,
        logTraffic: p.logTraffic,
        verbose: p.verbose,
        bind443: p.bind443,
        localBindPort443: p.localBindPort443,
        signingKeyCheckInterval: Duration(seconds: p.signingKeyCheckSecs),
        reportedSigningKeyCheckInterval:
            Duration(seconds: p.reportedSigningKeyCheckSecs),
        reportLoopLag: Duration(seconds: p.reportLoopLagSecs),
        halfCloseTimeout: Duration(seconds: p.halfCloseTimeoutSecs),
      );

      if (p.verbose) {
        srvd.logger.logger.level = Level.INFO;
      }
      return srvd;
    } on ArgumentError catch (e, s) {
      usageCallback?.call(e, s);
      rethrow;
    }
  }

  @override
  Future<void> init() async {
    if (initialized) {
      throw StateError('Cannot init() - already initialized');
    }

    servedNamespaces = await _learnServedNamespaces();
    await completePostQuantumStartUp(
      atClient,
      program: 'relay',
      publishes: servedNamespaces,
      publishesIfAble: [
        if (telemetry != null) AtTelemetryNotificationExporter.namespace,
      ],
    );

    if (bind443) {
      final r = await spawnNewSinglePortIsolate(
        ipAddress,
        false,
        localBindPort443,
      );
      portPair443 = r.$1;
      isolate443 = r.$2;
      toIsolate443 = r.$3;
    }

    initialized = true;
  }

  /// The keys a relay reads or writes in relay namespace [namespace], one of
  /// each shape.
  static List<String> relayKeysIn(String namespace) => [
        'device.request_ports.$namespace',
        'device.auth_modes.$namespace',
        'discover_request.$namespace',
        'logging.session.device.sessions.$namespace',
        'session.$namespace',
        'nack.session.$namespace',
        'discover_response.$namespace',
        'session.session_mutexes.$namespace',
      ];

  /// The relay namespaces this relay's own grants let it serve:
  /// [Srvd.namespace], and [Srvd.sshnpNamespace] as well when they let it
  /// write every relay key there.
  ///
  /// Throws when its grants cannot be learnt, or do not let it write every
  /// relay key in [Srvd.namespace].
  Future<List<String>> _learnServedNamespaces() async {
    final grants = await learnOwnGrants(atClient, program: 'relay');
    List<String> notCovered(String namespace) => [
          for (final key in relayKeysIn(namespace))
            if (!writesAll(grants.namespaces, [key], atSign: atSign)) key,
        ];

    final List<String> lacking = notCovered(Srvd.namespace);
    if (lacking.isNotEmpty) {
      throw SshnpException(
        'This relay\'s enrollment cannot write ${lacking.join(', ')}.'
        ' A relay needs ${Srvd.namespace}:rw.',
      );
    }
    final List<String> lackingSshnp = notCovered(Srvd.sshnpNamespace);
    if (lackingSshnp.isNotEmpty) {
      logger.shout(
        'This relay\'s enrollment cannot write ${lackingSshnp.join(', ')},'
        ' so it serves ${Srvd.namespace} alone and logs no events for devices'
        ' enrolled for their own namespaces. Enrol it with'
        ' ${Srvd.sshnpNamespace}:rw as well as ${Srvd.namespace}:rw.',
      );
      return const [Srvd.namespace];
    }
    logger.shout('Serving relay namespaces ${Srvd.namespaces.join(', ')}');
    return Srvd.namespaces;
  }

  @override
  Future<void> run() async {
    if (_stopped) {
      logger.shout('Not running: srvd has been stopped');
      return;
    }
    if (!initialized) {
      throw StateError('Cannot run() - not initialized');
    }
    NotificationService notificationService = atClient.notificationService;

    _subscriptions.add(handlePublicKeyChangedEvent(atClient, atSign));

    _subscriptions.add(
      notificationService
          .subscribe(regex: subscriptionRegex, shouldDecrypt: true)
          .listen(notificationHandler),
    );

    if (signingKeyCheckInterval > Duration.zero) {
      _signingKeyCheckTimer = Timer.periodic(
        signingKeyCheckInterval,
        (_) => unawaited(checkSigningKeys()),
      );
    }
    if (_reportedSessionsHaveTheirOwnCheck) {
      _reportedSigningKeyCheckTimer = Timer.periodic(
        reportedSigningKeyCheckInterval,
        (_) => unawaited(checkReportedSigningKeys()),
      );
    }

    telemetry?.start();
    if (reportLoopLag > Duration.zero) {
      _loopLag = LoopLagProbe(
        reportEvery: reportLoopLag,
        onReport: (String report) => logger.shout(report),
      )..start();
    }
  }

  /// Telemetry sent as notifications to [collector] through [atClient],
  /// reporting the sessions of the Atsigns on the opted-in list [collector]
  /// shares with this relay.
  static RelayTelemetry relayTelemetryFor({
    required AtClient atClient,
    required String collector,
    required String version,
  }) {
    final AtSignLogger telemetryLogger = AtSignLogger(' srvd telemetry ');
    var refusalLogged = false;
    final exporter = AtTelemetryNotificationExporter(
      notify: (String idAndNamespace, String value) async {
        try {
          await atClient.notificationService.send(
            to: collector.toAtsign(),
            idAndNamespace: idAndNamespace,
            body: value,
            shouldEncrypt: true,
          );
          refusalLogged = false;
        } catch (e) {
          final String? refusal = postQuantumRefusal(
            atClient,
            e,
            peer: 'The telemetry collector ${collector.toAtsign()}',
          );
          if (refusal != null && !refusalLogged) {
            refusalLogged = true;
            telemetryLogger.shout(
              '$refusal. This relay\'s telemetry batches, sealed to'
              ' "${AtTelemetryNotificationExporter.namespace}", are not sent'
              ' and, past the backlog limit, the oldest are dropped',
            );
          }
          rethrow;
        }
      },
      enrollmentId: () => atClient.enrollmentId,
      flushInterval: const Duration(seconds: 1),
      shutdownTimeout: RelayTelemetry.defaultShutdownTimeout,
    );
    return RelayTelemetry(
      exporter: exporter,
      backlog: () => exporter.unsentBatches,
      serviceVersion: version,
      logger: telemetryLogger,
      list: OptedInListPoller(
        source: CollectionOptedInListSource.forCollector(
          atClient: atClient,
          collector: collector,
        ),
        onWarning: telemetryLogger.shout,
        onRead: telemetryLogger.info,
      ),
    );
  }

  /// Handles one of the reports both kinds of worker send about a session:
  /// newConnection, connectionClosed, progress and sessionComplete.
  @visibleForTesting
  Future<void> handleWorkerReport(IIRequest msg) async {
    switch (msg.type) {
      case 'newConnection':
        await _handleNewConnection(msg);
      case 'connectionClosed':
        telemetry?.connectionClosed(msg.payload['sessionId'], msg.payload);
      case 'progress':
        telemetry?.progress(msg.payload['sessionId'], msg.payload);
      case 'sessionComplete':
        await _handleSessionComplete(msg);
    }
  }

  Future<void>? _stopping;

  /// Runs once; every call shares the first call's future.
  @override
  Future<void> stop() => _stopping ??= _stop().timeout(
        Srvd.stopBound,
        onTimeout: () {
          logger.shout(
            'Stop did not finish within ${Srvd.stopBound.inSeconds}s;'
            ' killing every relay isolate',
          );
          for (final worker in _workers.keys.toList()) {
            worker.kill(priority: Isolate.immediate);
          }
          sessions.clear();
        },
      );

  /// Stops every worker at once, so each closes its connections and reports
  /// its sessions complete, and forgets the sessions once every worker has
  /// exited or been killed.
  Future<void> _stop() async {
    _stopped = true;
    _loopLag?.stop();
    _signingKeyCheckTimer?.cancel();
    _reportedSigningKeyCheckTimer?.cancel();
    publicLookup.close();
    final PublicLookup? reportedKeyLookup = _builtReportedKeyLookup;
    if (!identical(reportedKeyLookup, publicLookup)) {
      reportedKeyLookup?.close();
    }
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await Future.wait([
      for (final MapEntry(key: worker, value: (:toWorker, :exited, :carries))
          in _workers.entries.toList())
        _stopWorker(worker, toWorker, exited, carries),
    ]);
    await telemetry?.stop();
    sessions.clear();
  }

  /// [_register], for a test that supplies a worker of its own.
  @visibleForTesting
  void trackWorker(
    Isolate worker,
    ReceivePort fromWorker,
    ReceivePort exitPort,
    Future<SendPort> toWorker, {
    String? sessionId,
  }) =>
      _register(worker, fromWorker, exitPort, toWorker,
          carries: () => [if (sessionId != null) sessionId]);

  /// Tracks [worker] until [exitPort] reports it has exited, then closes
  /// [fromWorker]. A worker registered after [stop] is stopped at once.
  void _register(
    Isolate worker,
    ReceivePort fromWorker,
    ReceivePort exitPort,
    Future<SendPort> toWorker, {
    required Iterable<String> Function() carries,
  }) {
    final exited = exitPort.first.then((_) {
      exitPort.close();
      fromWorker.close();
      _endOrphans(carries());
    });
    _workers[worker] = (toWorker: toWorker, exited: exited, carries: carries);
    if (_stopped) {
      unawaited(_stopWorker(worker, toWorker, exited, carries));
    }
  }

  /// Ends each of [sessionIds] its worker never reported complete, in main
  /// and in telemetry.
  void _endOrphans(Iterable<String> sessionIds) {
    for (final String id in sessionIds.toList()) {
      final SessionInfo? si = sessions[id];
      if (si == null) continue;
      logger.shout('The worker carrying session $id exited without'
          ' reporting it complete');
      telemetry?.sessionLost(
        id,
        _stopped
            ? RelaySessionEndReason.relayStopping
            : RelaySessionEndReason.workerExited,
      );
      sessions.remove(id);
    }
  }

  /// Asks [worker] to stop, so that it closes its own sockets, and kills it
  /// only if it hasn't exited within [workerStopTimeout], naming the
  /// sessions it [carries].
  Future<void> _stopWorker(
    Isolate worker,
    Future<SendPort> toWorker,
    Future<void> exited,
    Iterable<String> Function() carries,
  ) async {
    try {
      await Future.any([
        exited,
        toWorker.then((port) {
          port.send(IIRequest.create('stop', null));
          return exited;
        }),
      ]).timeout(workerStopTimeout);
    } on TimeoutException {
      final List<String> ids = carries().toList();
      logger.shout(
        'The relay isolate carrying'
        ' ${ids.isEmpty ? 'no session' : 'session ${ids.join(', ')}'}'
        ' did not stop within ${workerStopTimeout.inSeconds}s,'
        ' so it was killed; its sockets may stay open',
      );
      worker.kill(priority: Isolate.immediate);
    }
  }

  Future<void> notificationHandler(AtNotification n) async {
    logger.info('Received notification: ${n.key} from ${n.from} to ${n.to}');
    try {
      final RelayKey? key = relayKeyOf(n);
      final String? why = whyNotARequest(n, key);
      if (key == null || why != null) {
        logger.warning('Leaving ${n.key} from ${n.from} alone: $why');
        return;
      }

      final String messageType = key.messageType;
      if (!servedNamespaces.contains(key.namespace)) {
        logger.warning(
          'Ignoring ${n.key} from ${n.from}: this relay does not serve'
          ' ${key.namespace}',
        );
        return;
      }
      logger.shout('Notification key: ${n.key}');

      if (clientMessageTypes.contains(messageType) &&
          refusesLegacyAnswers(atClient) &&
          n.receivedUnder == legacyCryptoProviderId) {
        _warnLegacyRequestDropped(n, messageType);
        return;
      }
      if (clientMessageTypes.contains(messageType) &&
          !answersUnder(atClient, n)) {
        _warnUnknownEncryption(n, messageType);
        return;
      }

      logger.info('$messageType received from ${n.from}');
      switch (messageType) {
        case 'request_ports':
          return await handleRequestPorts(n);
        case 'auth_modes':
          return await handleAuthModes(n);
        case 'sessions':
          return await handleSessionMessages(key, n);
        case 'discover_request':
          logger.info('Received discover request from ${n.from}');
          return await handleDiscover(n);
      }
    } catch (e, st) {
      logger.shout(
        'Exception $e while handling notification ${n.key}'
        ' from ${n.from}\nStack Trace:\n$st',
      );
    }
  }

  /// The types of the messages clients send a relay.
  static const Set<String> clientMessageTypes = {
    'request_ports',
    'auth_modes',
    'discover_request',
  };

  /// When this relay has said it dropped a legacy request from each sender.
  @visibleForTesting
  LegacyRequestWarnings legacyRequestWarnings = LegacyRequestWarnings();

  void _warnLegacyRequestDropped(AtNotification n, String messageType) {
    final Atsign from = n.from.toAtsign();
    if (!legacyRequestWarnings.shouldWarn(from)) return;
    logger.shout(
      'Not answering $messageType from $from, which was sent with the'
      ' encryption earlier releases use; this relay does not allow'
      ' legacy encryption'
      ' (--no-${PostQuantumOptions.allowLegacyEncryptionOption}), so it does'
      ' not answer it',
    );
  }

  /// When this relay has said it dropped a request naming an encryption it
  /// does not have, from each sender.
  @visibleForTesting
  LegacyRequestWarnings unknownEncryptionWarnings = LegacyRequestWarnings();

  void _warnUnknownEncryption(AtNotification n, String messageType) {
    final Atsign from = n.from.toAtsign();
    if (!unknownEncryptionWarnings.shouldWarn(from)) return;
    logger.shout(
      'Not answering $messageType from $from, which named an encryption this'
      ' relay does not have ("${shownEncryption(n)}")',
    );
  }

  /// Handles session message [key], which [n] carries:
  /// `logging.<sessionId>` in [Srvd.namespace], or
  /// `logging.<sessionId>.<device>` in [Srvd.sshnpNamespace], whose device
  /// must be the one the session's request named.
  Future<void> handleSessionMessages(RelayKey key, AtNotification n) async {
    final parts = key.topic;
    final String topic = parts.join('.');
    final int expectedParts = key.namespace == Srvd.namespace ? 2 : 3;
    if (parts.length != expectedParts) {
      logger.warning('Invalid sessions sub-topic $topic');
      return;
    }
    String sessionsMessageType = parts[0];
    String sessionId = parts[1];

    if (!isValidSessionId(sessionId)) {
      logger.warning(
        'Ignoring a sessions message from ${n.from}'
        ' about a session whose id is not a UUID',
      );
      return;
    }
    if (sessions[sessionId] == null) {
      logger.info('This relay does not know about session $sessionId');
      return;
    }

    final SessionInfo sessionInfo = sessions[sessionId]!;

    if (n.from.toAtsign() != sessionInfo.atSignB) {
      logger.warning(
        'Ignoring $topic from ${n.from},'
        ' which is not the daemon ${sessionInfo.atSignB}',
      );
      return;
    }
    if (parts.length == 3 && parts[2] != sessionInfo.deviceName) {
      logger.warning(
        'Ignoring $topic from ${n.from}: it names device ${parts[2]}, not'
        ' ${sessionInfo.deviceName}, the device the session was requested for',
      );
      return;
    }

    switch (sessionsMessageType) {
      case 'logging':
        if (sessionInfo.eventLoggingConfig != null) {
          logger.warning(
            'We already have session logging config for $sessionId',
          );
          return;
        }
        final elc = AtEventConfig.fromJson(jsonDecode(n.value!));
        if (!await validAtsign(elc.atSign)) {
          logger.warning('Invalid eventLoggingAtsign ${elc.atSign}');
          return;
        }
        sessionInfo.eventLoggingConfig = elc;

        // The first connection will usually already have happened before
        // the relay receives the eventLoggingConfig, in which case we need
        // to now send the "connected" event
        if (sessionInfo.stats != null) {
          await logEvent(
            sessionInfo.eventLoggingConfig!,
            SessionEvent.connected(
              sessionId: sessionId,
              stats: sessionInfo.stats!,
            ),
          );
        }

        break;
      default:
        logger.warning(
          'unknown "$sessionsMessageType" sessions received from ${n.from}',
        );
    }
  }

  Future<bool> validAtsign(String? atSign) async {
    if (atSign == null || !(atSign.startsWith('@'))) {
      return false;
    }
    try {
      final addr = await atClient
          .getRemoteSecondary()
          ?.atLookUp
          .secondaryAddressFinder
          .findSecondary(atSign);
      return addr != null;
    } catch (e) {
      logger.warning('$e while looking up address for atSign $atSign');
      return false;
    }
  }

  Future<void> handleRequestPorts(AtNotification n) async {
    // NOTE: a relay with a manager reads, answers and NACKs only the
    // manager's requests.
    if (managerAtsign != 'open' && !sameAtsign(managerAtsign, n.from)) {
      logger.shout(
        'A session request from ${n.from} is denied:'
        ' only the manager may request sessions',
      );
      return;
    }
    final String namespace = relayKeyOf(n)?.namespace ?? Srvd.namespace;
    SrvdSessionParams sessionParams;
    try {
      sessionParams = srvdSessionParamsFromJson(n.value!);

      if (n.from.toAtsign() != sessionParams.atSignA) {
        logger.shout(
          'Session ${sessionParams.sessionId}'
          ' for ${sessionParams.atSignA}'
          ' requested by ${n.from} is denied',
        );
        return;
      }
      if (sessions.containsKey(sessionParams.sessionId) ||
          _startingSessions.contains(sessionParams.sessionId)) {
        logger.shout(
          'Session ${sessionParams.sessionId} requested by ${n.from}'
          ' is denied: a session with that id is already live',
        );
        return;
      }
    } on SrvdRequestRefused catch (e) {
      logger.shout('Unable to provide the socket pair for ${n.from}: $e');
      if (e.nackOk) await _tryNack(n, e.sessionId, e.reason, namespace);
      return;
    } on FormatException {
      logger.shout(
        'Unable to provide the socket pair for ${n.from}:'
        ' the request is not JSON',
      );
      return;
    } catch (e) {
      logger.shout(
          'Unable to provide the socket pair for ${n.from} due to: $e');
      return;
    }

    if (sessionParams.only443) {
      final refusal = SinglePortWorker.whyRefused(sessionParams);
      if (refusal != null) {
        logger.shout(
          'Session ${sessionParams.sessionId} requested by ${n.from}'
          ' is denied: $refusal',
        );
        if (sessionParams.multipleAcksOk) {
          await _tryNack(n, sessionParams.sessionId, refusal, namespace);
        }
        return;
      }
    }

    _startingSessions.add(sessionParams.sessionId);
    try {
      final SrvdSessionParams withKeys;
      try {
        withKeys = await withPayloadKeys(sessionParams);
      } catch (e) {
        logger.shout('Unable to provide the socket pair due to: $e');
        return;
      }
      await _startSession(n, withKeys, namespace);
    } finally {
      _startingSessions.remove(sessionParams.sessionId);
    }
  }

  /// Allocates ports for [sessionParams], which [n] requested in relay
  /// namespace [namespace], records the session and sends the requester its
  /// ports in that namespace.
  Future<void> _startSession(
    AtNotification n,
    SrvdSessionParams sessionParams,
    String namespace,
  ) async {
    logger.info(
      'New session request ${sessionParams.sessionId}'
      ' for ${sessionParams.atSignA} to ${sessionParams.atSignB}',
    );

    PortPair ports;
    // ignore: unused_local_variable
    Isolate? ppiSpawned;
    SendPort? ppiSendToSpawned;

    try {
      if (sessionParams.only443) {
        ports = (443, 443);
      } else {
        (ports, ppiSpawned, ppiSendToSpawned) = await spawnNewPortPairIsolate(
          sessionParams,
        );
      }
    } catch (e) {
      logger.shout('_spawnSocketConnector exception: $e');
      return;
    }

    if (sessionParams.multipleAcksOk) {
      // client can handle multiple acks, no need to lock a mutex
      logger.shout(
        '😎 Will handle request from ${n.from}'
        ' which can handle multiple acks (no mutex required)',
      );
    } else {
      // client cannot handle multiple acks, so we need to lock a mutex
      final mutexName = '${sessionParams.sessionId}'
          '.session_mutexes.$namespace'
          '${atClient.getCurrentAtSign()!}';
      try {
        final lease = await atClient.tryAcquireServerMutex(
          AtKey.fromString(mutexName),
          ttl: DefaultArgs.sessionMutexTtl,
        );
        if (lease == null) {
          logger.shout(
            '🤷‍♂️ Will not handle request from ${n.from}'
            '; did not acquire mutex $mutexName',
          );
          ppiSendToSpawned?.send(IIRequest.create('stop', null));
          return;
        }
        logger.shout(
          '😎 Will handle request from ${n.from}'
          '; acquired mutex $mutexName',
        );
      } catch (err) {
        logger.shout(
          'Will not handle; did not acquire mutex $mutexName : $err',
        );
        ppiSendToSpawned?.send(IIRequest.create('stop', null));
        return;
      }
    }

    if (_stopped) {
      logger.shout(
        'Not starting session ${sessionParams.sessionId}: srvd is stopping',
      );
      ppiSendToSpawned?.send(IIRequest.create('stop', null));
      return;
    }

    if (sessionParams.only443 && !bind443) {
      var message =
          'Client requested port 443'
          ' but this relay is not bound to port 443';
      logger.shout(message);
      if (sessionParams.multipleAcksOk) {
        await _tryNack(n, sessionParams.sessionId, message, namespace);
      }
      return;
    }

    sessions[sessionParams.sessionId] = SessionInfo(
      params: sessionParams,
      connector: null,
      toWorker: ppiSendToSpawned,
    )..deviceName = deviceNameFromRequestKey(n);
    if (sessionParams.only443) {
      toIsolate443!.send(IIRequest.create('start', sessionParams));
    }

    var (portA, portB) = ports;
    logger.shout(
      'Started session ${sessionParams.sessionId}'
      ' for ${sessionParams.atSignA} to ${sessionParams.atSignB}'
      ' using ports $ports',
    );

    var metaData = Metadata()
      ..isPublic = false
      ..isEncrypted = true
      ..ttl = 10000;

    var atKey = relayKey(sessionParams.sessionId, n.from, namespace, metaData);

    String responseVal = createResponseValue(
      ipAddress,
      portA,
      portB,
      sessionParams,
    );

    logger.shout(
      'Sending response data'
      ' for requested session ${sessionParams.sessionId} :'
      ' [$responseVal]',
    );

    try {
      await _answerOrSay(n, atKey, responseVal, namespace);
    } catch (e) {
      logger.shout("Error sending response to client");
    }

    final fetched = preFetched[sessionParams.sessionId] = {};
    await Future.wait([
      for (final s in sessionParams.preFetch)
        () async {
          try {
            fetched[s] = await _lookupPublic(s);
          } catch (e) {
            logger.shout('$e while preFetching $s');
          }
        }(),
    ]);
    unawaited(
      Future.delayed(
        Duration(seconds: 30),
      ).whenComplete(() => preFetched.remove(sessionParams.sessionId)),
    );
  }

  /// A requesting client names side B's relay auth mode in this
  /// notification once it has learnt, from the daemon ping, which mode the
  /// daemon will use. The relay gives that mode to every side B socket still
  /// waiting for one, and to every later one, when the session's request left
  /// side B's mode to the client (a payload request carrying a
  /// relayAuthAesKey, and no relayAuthModes). The rest is ignored and, where
  /// it differs from what the request set, logged: side A's mode always, and
  /// side B's when the request set it. Only the session's requester (side A)
  /// may send it.
  ///
  /// Several relay instances share this atSign and all receive this
  /// notification, but only one is actually handling the session — the one
  /// whose response the client accepted. We match on that response's [rvdNonce]
  /// (unique per relay instance's response) so the others ignore it. (When the
  /// client cannot handle multiple acks, only the mutex-winning relay records
  /// the session at all, so this is a belt-and-braces check there.)
  Future<void> handleAuthModes(AtNotification n) async {
    if (n.value == null) {
      logger.warning('Received auth_modes with empty value from ${n.from}');
      return;
    }
    final Map decoded;
    try {
      decoded = jsonDecode(n.value!);
    } catch (_) {
      logger.warning('Malformed auth_modes request from ${n.from}');
      return;
    }

    final Object? sessionId = decoded['sessionId'];
    if (!isValidSessionId(sessionId)) {
      logger.warning(
        'auth_modes request from ${n.from} names no session by a UUID',
      );
      return;
    }

    final String id = (sessionId as String).toLowerCase();
    final SessionInfo? si = sessions[id];
    if (si == null) {
      logger.info('auth_modes: this relay does not know session $id');
      return;
    }
    if (!sameAtsign(n.from, si.params.atSignA)) {
      logger.shout(
        'auth_modes: ${n.from} is not the requester (${si.params.atSignA})'
        ' of session $id',
      );
      return;
    }
    if (decoded['rvdNonce'] != si.params.rvdNonce) {
      logger.info(
        'auth_modes: rvdNonce (${decoded['rvdNonce']}) is not this relay\'s'
        ' rvdNonce (${si.params.rvdNonce}) for $id'
        ' — another instance is handling it; ignoring',
      );
      return;
    }

    final Map<String, RelayAuthMode?> named = {};
    for (final String side in ['sideA', 'sideB']) {
      final Object? mode = decoded[side];
      final RelayAuthMode? m =
          mode is String ? RelayAuthMode.values.asNameMap()[mode] : null;
      if (mode != null && m == null) {
        logger.warning(
          'auth_modes from ${n.from} for $id names no relay auth mode'
          ' for $side; ignoring',
        );
        return;
      }
      named[side] = m;
    }

    for (final (String side, RelayAuthMode? applied) in [
      ('sideA', si.params.sideAMode),
      ('sideB', si.params.sideBMode),
    ]) {
      final RelayAuthMode? m = named[side];
      if (applied != null && m != null && m != applied) {
        logger.warning(
          'auth_modes from ${n.from} for $id names ${m.name} for $side,'
          ' whose mode the request set to ${applied.name}; ignoring it',
        );
      }
    }

    if (si.params.sideBMode != null) return;
    final RelayAuthMode? sideB = named['sideB'];
    if (sideB == null) {
      logger.warning(
        'auth_modes from ${n.from} for $id names no mode for sideB, which'
        ' waits for one; ignoring it',
      );
      return;
    }

    final SendPort? toWorker = si.toWorker;
    if (toWorker == null) {
      logger.warning(
        'auth_modes from ${n.from} for $id: no worker isolate to give side B'
        ' ${sideB.name}; ignoring it',
      );
      return;
    }

    toWorker.send(IIRequest.create('auth_modes', {'sideB': sideB.name}));
    logger.info(
      'Forwarded side B auth mode for $id to worker: ${sideB.name}',
    );
  }

  Future<void> handleDiscover(AtNotification n) async {
    final metadata = Metadata()
      ..isPublic = false
      ..isEncrypted = true;

    if (n.value == null) {
      logger.info('Received discover request with an empty value. Ignoring.');
      return;
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(n.value!);
    } catch (_) {
      decoded = null;
    }
    if (decoded is! Map || decoded['items'] is! List) {
      logger.warning('Malformed discover request from ${n.from}. Ignoring.');
      return;
    }

    final requestedItems = decoded['items'] as List;
    final response = <String, dynamic>{};
    for (final item in requestedItems) {
      switch (item) {
        case 'ipaddr':
          response['ipaddr'] = ipAddress;
        case 'port':
          response['port'] = discoverPort ?? (bind443 ? 443 : null);
        case 'namespaces':
          response['namespaces'] = servedNamespaces;
      }
    }

    final String namespace = relayKeyOf(n)?.namespace ?? Srvd.namespace;
    final atKey = relayKey('discover_response', n.from, namespace, metadata);

    await _answerOrSay(n, atKey, jsonEncode(response), namespace);
  }

  /// Answers [request], made in relay namespace [namespace], with [value]
  /// under [atKey], sealed as [answerRouting] says, to the asker's key at
  /// [relayAnswerNamespace].
  Future<NotificationResult> _answer(
    AtNotification request,
    AtKey atKey,
    String value,
    String namespace,
  ) {
    final routing = answerRouting(
      request,
      askerNamespace: relayAnswerNamespace(namespace),
    );
    return atClient.notificationService.notify(
      NotificationParams.forUpdate(
        atKey,
        value: value,
        notificationExpiry: Duration(minutes: 1),
        cryptoProviderId: routing.cryptoProviderId,
        sealToNamespace: routing.sealToNamespace,
      ),
      waitForFinalDeliveryStatus: false,
      checkForFinalDeliveryStatus: false,
    );
  }

  /// Why [result], an answer to [request], was not sent, or null when it
  /// was.
  String? _whyNotAnswered(AtNotification request, NotificationResult result) {
    final AtClientException? failure = result.atClientException;
    if (failure == null) return null;
    return postQuantumRefusal(atClient, failure, peer: request.from) ??
        '$failure';
  }

  /// Answers [request] as [_answer] does, saying so when it is not sent.
  Future<void> _answerOrSay(
    AtNotification request,
    AtKey atKey,
    String value,
    String namespace,
  ) async {
    final String? why = _whyNotAnswered(
      request,
      await _answer(request, atKey, value, namespace),
    );
    if (why != null) logger.shout('Did not send $atKey: $why');
  }

  Map<String, Map<String, dynamic>> preFetched = {};

  /// The value of the public record [key], whether or not it is written with
  /// its `public:` prefix. Throws when it can't be found.
  Future<String> _lookupPublic(String key) async {
    final uri = key.startsWith('public:') ? key : 'public:$key';
    logger.info('Looking up $uri');
    return await publicLookup.lookup(uri) ??
        (throw AtKeyNotFoundException('$uri does not exist'));
  }

  @override
  Future<void> lookup(IIRequest msg, SendPort toSpawned) async {
    try {
      logger.info('request: "lookup" : ${msg.payload}');
      String sessionId = msg.payload['sessionId'];
      String key = msg.payload['key'];
      String value;
      String fromPreFetch = '';
      if (preFetched[sessionId]?[key] != null) {
        value = preFetched[sessionId]![key];
        fromPreFetch = ' (pre-fetched)';
      } else {
        value = await _lookupPublic(key);
      }
      logger.info('request: "lookup" : success$fromPreFetch: $value');
      toSpawned.send(
        IIResponse(id: msg.id, isError: false, payload: value),
      );
    } catch (err) {
      logger.info('request: "lookup" : error $err');
      toSpawned.send(
        IIResponse(id: msg.id, isError: true, payload: err.toString()),
      );
    }
  }

  Future<void> _handleSessionComplete(IIRequest msg) async {
    final sessionId = msg.payload['sessionId'];
    logger.info('_handleSessionComplete $sessionId');
    SessionInfo? si = sessions[sessionId];
    telemetry?.sessionCompleted(
      sessionId,
      msg.payload,
      _stopped
          ? RelaySessionEndReason.relayStopping
          : (si?.ending ?? false)
              ? RelaySessionEndReason.signingKeyWithdrawn
              : RelaySessionEndReason.connectionsClosed,
    );
    logger.info(
      'sessionInfo:'
      ' $si eventLoggingConfig: ${si?.eventLoggingConfig}',
    );
    sessions.remove(sessionId);
    if (si != null && si.eventLoggingConfig != null) {
      await logEvent(
        si.eventLoggingConfig!,
        SessionEvent.done(
          sessionId: sessionId,
          stats: msg.payload['stats'] as Stats,
        ),
      );
    }
  }

  /// Forgets a session the single-port isolate refused to start, which would
  /// otherwise stay recorded with nothing left to remove it.
  void _handleStartRefused(IIRequest msg) {
    final String sessionId = msg.payload['sessionId'];
    logger.warning(
      'Single-port isolate refused to start session $sessionId:'
      ' ${msg.payload['reason']}',
    );
    sessions.remove(sessionId);
  }

  /// The most distinct signing keys recorded for one session. Each side of a
  /// session signs with one enrollment's key.
  static const maxSigningKeysPerSession = 4;

  /// Records that a socket of session [sessionId] was accepted with a
  /// signature from the `_apsk` record [signingKeyUri], in the canonical form
  /// an atServer stores it under, so spellings of one record count once.
  @visibleForTesting
  void recordSigningKey(String sessionId, String signingKeyUri) {
    final si = sessions[sessionId];
    if (si == null) return;
    final key = canonicalSigningKeyUri(signingKeyUri);
    if (si.signingKeys.contains(key)) return;
    if (si.signingKeys.length >= maxSigningKeysPerSession) {
      logger.warning(
        'Not recording signing key $key for session $sessionId, which already'
        ' has ${si.signingKeys.length}',
      );
      return;
    }
    si.signingKeys.add(key);
  }

  /// Looks up afresh, each from its own atServer, every `_apsk` record a live
  /// session's ESCR sockets were accepted with, and ends each session one of
  /// them has been withdrawn from: moved by its atServer to `r.__e` (the
  /// enrollment was revoked or superseded) or `d.__e` (deleted or expired). A
  /// key that is merely missing, and a lookup that fails any other way, keep
  /// the session, so an atServer that is unreachable or being restored ends
  /// nothing. A key whose last re-check hasn't finished is left out, so a
  /// slow atServer delays only the re-checks of its own keys.
  @visibleForTesting
  Future<void> checkSigningKeys() async {
    final keys = {
      for (final si in sessions.values)
        if (!si.ending) ...si.signingKeys,
    }.difference(_keysBeingChecked);
    await Future.wait([for (final key in keys) _recheck(key)]);
  }

  Future<void> _recheck(String key) async {
    _keysBeingChecked.add(key);
    try {
      final withdrawnTo = await _whereWithdrawn(
        key,
        lookup: publicLookup,
        keeps: logger.warning,
      );
      if (withdrawnTo != null) _endSessionsSignedWith(key, withdrawnTo);
    } finally {
      _keysBeingChecked.remove(key);
    }
  }

  /// As [checkSigningKeys], and besides it, for the sessions [telemetry]
  /// reports, through [reportedKeyLookup].
  ///
  /// A key has one of these re-checks under way at most, whatever
  /// [checkSigningKeys] is doing with it, and one that outlasts the interval
  /// still ends the key's sessions when it finds the key withdrawn. A key
  /// whose re-check fails, or whose atServer takes longer than
  /// [reportedSigningKeyPromptAnswer], is next re-checked after one
  /// interval, then two, then four, doubling up to once a minute, and every
  /// interval again once a re-check is answered promptly. A key's failures
  /// are said at this relay's default log level once a minute at most, and
  /// so is its being re-checked again.
  @visibleForTesting
  Future<void> checkReportedSigningKeys() async {
    _reportedPasses++;
    final keys = {
      for (final MapEntry(key: sessionId, value: si) in sessions.entries)
        if (!si.ending && _reported(sessionId)) ...si.signingKeys,
    };
    _reportedKeys.removeWhere(
      (key, found) => !found.beingChecked && !keys.contains(key),
    );
    await Future.wait([
      for (final key in keys)
        if (_reportedKeys.putIfAbsent(key, _ReportedKey.new).due())
          _recheckReported(key, _reportedKeys[key]!),
    ]);
  }

  /// Whether the sessions [telemetry] reports are re-checked on their own,
  /// every [reportedSigningKeyCheckInterval].
  bool get _reportedSessionsHaveTheirOwnCheck =>
      telemetry != null &&
      signingKeyCheckInterval > Duration.zero &&
      reportedSigningKeyCheckInterval > Duration.zero;

  bool _reported(String sessionId) =>
      _reportedSessionsHaveTheirOwnCheck &&
      telemetry!.reporting(sessionId) == true;

  /// How many of [checkReportedSigningKeys]'s intervals make a minute.
  int get _reportedRechecksAMinute {
    final int n = (const Duration(minutes: 1).inMicroseconds /
            reportedSigningKeyCheckInterval.inMicroseconds)
        .ceil();
    return n < 1 ? 1 : n;
  }

  /// How many intervals pass between a key's re-checks once [notPrompt] of
  /// them in a row failed or were answered late.
  int _intervalsBetweenRechecks(int notPrompt) => notPrompt < 1
      ? 1
      : min(1 << min(notPrompt - 1, 30), _reportedRechecksAMinute);

  /// Tells this relay that the atServer holding the record [uri] took [took]
  /// to answer a lookup of [reportedKeyLookup].
  @visibleForTesting
  void reportedKeyAnswered(String uri, Duration took) {
    if (took > reportedSigningKeyPromptAnswer) {
      _reportedKeys[uri]?.answeredLate = true;
    }
  }

  Future<void> _recheckReported(String key, _ReportedKey found) async {
    found
      ..beingChecked = true
      ..answeredLate = false;
    bool failed = false;
    try {
      final withdrawnTo = await _whereWithdrawn(
        key,
        lookup: reportedKeyLookup,
        keeps: (String why) {
          failed = true;
          _reportedKeyKept(found, why);
        },
      );
      if (withdrawnTo != null) _endSessionsSignedWith(key, withdrawnTo);
    } finally {
      found.beingChecked = false;
      if (!failed && found.failures > 0) {
        found.failures = 0;
        if (found.owesAgain && !_stopped) {
          found.owesAgain = false;
          logger.shout('Client data signing key $key can be re-checked again');
        }
      }
      found.notPrompt = failed || found.answeredLate ? found.notPrompt + 1 : 0;
      found.toSkip = _intervalsBetweenRechecks(found.notPrompt) - 1;
    }
  }

  /// Says why a reported session's key kept its sessions, unless it said so
  /// of that key in the last minute.
  void _reportedKeyKept(_ReportedKey found, String why) {
    found.failures++;
    if (_stopped) return;
    final int? saidAt = found.saidAt;
    if (saidAt != null && _reportedPasses - saidAt < _reportedRechecksAMinute) {
      return;
    }
    found
      ..saidAt = _reportedPasses
      ..owesAgain = true;
    logger.shout(
      found.failures == 1
          ? why
          : '$why (re-check ${found.failures} in a row to end so)',
    );
  }

  void _endSessionsSignedWith(String key, String withdrawnTo) {
    for (final MapEntry(key: sessionId, value: si)
        in sessions.entries.toList()) {
      if (!si.ending && si.signingKeys.contains(key)) {
        _endSession(sessionId, si, key, withdrawnTo);
      }
    }
  }

  /// Where [lookup] finds [key] withdrawn to, or null when it is still
  /// published, merely missing, or a lookup fails, all of which keep its
  /// sessions. [keeps] is told why whenever the sessions are kept without
  /// [key] having been found published.
  Future<String?> _whereWithdrawn(
    String key, {
    required PublicLookup lookup,
    required void Function(String why) keeps,
  }) async {
    try {
      if (await lookup.lookupDirect(key) != null) return null;
    } catch (e) {
      keeps(
        'Could not re-check signing key $key, so the sessions it signed'
        ' carry on: $e',
      );
      return null;
    }
    try {
      final withdrawnTo = await lookup.withdrawnTo(key);
      if (withdrawnTo == null) {
        keeps(
          'Signing key $key is missing but has not been withdrawn, so the'
          ' sessions it signed carry on',
        );
      }
      return withdrawnTo;
    } catch (e) {
      keeps(
        'Could not tell whether signing key $key was withdrawn, so the'
        ' sessions it signed carry on: $e',
      );
      return null;
    }
  }

  void _endSession(
    String sessionId,
    SessionInfo si,
    String signingKey,
    String withdrawnTo,
  ) {
    si.ending = true;
    logger.shout(
      'Ending session $sessionId (${si.atSignA} to ${si.atSignB}):'
      ' signing key $signingKey has been withdrawn to $withdrawnTo',
    );
    if (si.toWorker != null) {
      si.toWorker!.send(IIRequest.create('end', null));
    } else if (si.params.only443) {
      toIsolate443?.send(IIRequest.create('endSession', sessionId));
    }
  }

  Future<void> _handleNewConnection(IIRequest msg) async {
    final sessionId = msg.payload['sessionId'];
    logger.info('_handleNewConnection $sessionId');
    SessionInfo? si = sessions[sessionId];
    if (si == null) {
      return;
    }
    telemetry?.connectionOpened(sessionId, si, msg.payload);
    // If we've already got stats then this isn't the first connection, and we
    // only really care about the first connection in order to send the
    // "connected" event.
    if (si.stats != null) {
      return;
    }
    si.stats = msg.payload['stats'];

    // If we already have received an eventLoggingConfig then let's send the
    // "connected" event. If the eventLoggingConfig arrives later than the
    // first connection, then the "connected" event is sent at that time.
    if (si.eventLoggingConfig != null) {
      await logEvent(
        si.eventLoggingConfig!,
        SessionEvent.connected(sessionId: sessionId, stats: si.stats!),
      );
    }
  }

  /// This function spawns a new socketConnector in a background isolate
  /// once the socketConnector has spawned and is ready to accept connections
  /// it sends back the port numbers to the main isolate
  /// then the port numbers are returned from this function
  @override
  Future<(PortPair, Isolate, SendPort)> spawnNewPortPairIsolate(
    SrvdSessionParams sessionParams,
  ) async {
    /// Spawn an isolate and wait for it to send back the issued port numbers
    ReceivePort fromSpawned = ReceivePort(sessionParams.sessionId);

    PortPairIsolateParams parameters = (
      fromSpawned.sendPort, // spawned will use this to communicate with main
      BuildEnv.enableSnoop && logTraffic,
      verbose,
      sessionParams.sessionId,
      halfCloseTimeout,
    );

    logger.info(
      "Spawning socket connector isolate"
      " with parameters $parameters",
    );

    /// This function is meant to be run in a separate isolate
    /// It starts the socket connector, and sends back the assigned ports to the main isolate
    /// It then waits for socket connector to die before shutting itself down
    void portPairIsolateEntryPoint(
      PortPairIsolateParams connectorParams,
    ) async {
      PortPairWorker worker = PortPairWorker(
        toMain: connectorParams.$1,
        logTraffic: connectorParams.$2,
        verbose: connectorParams.$3,
        loggingTag: connectorParams.$4,
        halfCloseTimeout: connectorParams.$5,
      );

      await worker.run();
    }

    final exitPort = ReceivePort();
    Isolate spawned = await Isolate.spawn<PortPairIsolateParams>(
      portPairIsolateEntryPoint,
      parameters,
      onExit: exitPort.sendPort,
    );
    final toWorker = Completer<SendPort>();
    SendPort? workerPort;
    _register(spawned, fromSpawned, exitPort, toWorker.future,
        carries: () => [
              for (final MapEntry(key: id, value: si) in sessions.entries)
                if (workerPort != null && si.toWorker == workerPort) id,
            ]);

    Completer receivedSendToSpawned = Completer();
    late SendPort toSpawned;
    Completer receivedPortPair = Completer();
    // NOTE the worker can exit with nothing awaiting this, so its error must
    // not surface as uncaught.
    receivedPortPair.future.ignore();
    late PortPair ports;

    logger.info('Waiting for isolate to send its port pair info');
    fromSpawned.listen((msg) async {
      if (msg is SendPort) {
        toSpawned = msg;
        workerPort = msg;
        toWorker.complete(msg);
        receivedSendToSpawned.complete();
        return;
      }
      if (msg is PortPair) {
        ports = msg;
        receivedPortPair.complete();
        return;
      }
      if (msg is IIRequest) {
        switch (msg.type) {
          case 'lookup':
            await lookup(msg, toSpawned);
            break;
          case 'signingKey':
            recordSigningKey(msg.payload['sessionId'], msg.payload['key']);
            break;
          case 'newConnection' ||
              'connectionClosed' ||
              'progress' ||
              'sessionComplete':
            await handleWorkerReport(msg);
            break;
          default:
            toSpawned.send(
              IIResponse(
                id: msg.id,
                isError: true,
                payload: 'Unknown request type ${msg.type}',
              ),
            );
            break;
        }
        return;
      }

      if (msg is IIResponse) {
        // find the corresponding request
      }

      logger.shout(
        'Unknown message from isolate -'
        ' type: ${msg.runtimeType} message: $msg',
      );
    }, onDone: () {
      _workers.remove(spawned);
      if (!receivedPortPair.isCompleted) {
        receivedPortPair.completeError(
          StateError('relay isolate exited before reporting its ports'),
        );
      }
    });

    // Wait to receive the SendPort from the spawned isolate
    try {
      await receivedSendToSpawned.future.timeout(
        Duration(milliseconds: isolateStartTimeoutMs),
      );
    } on TimeoutException catch (_) {
      throw TimeoutException(
        'No sendPort received after ${isolateStartTimeoutMs}ms',
      );
    }

    // Ask the spawned isolate to start the session
    toSpawned.send(IIRequest.create('start', sessionParams));

    // Wait to receive the PortPair from the spawned isolate
    try {
      await receivedPortPair.future.timeout(
        Duration(milliseconds: isolateBindPortsTimeoutMs),
      );
    } on TimeoutException catch (_) {
      throw TimeoutException(
        'No sendPort received after ${isolateBindPortsTimeoutMs}ms',
      );
    }

    logger.shout(
      'Received ports $ports in main isolate'
      ' for session ${sessionParams.sessionId}',
    );

    if (_stopped) {
      throw StateError('srvd stopped while starting ${sessionParams.sessionId}');
    }
    return (ports, spawned, toSpawned);
  }

  /// Spawns an isolate which:
  /// - Binds to the required port
  /// - Waits for requests about new sessions from the main isolate
  ///   - --> sessionID, sideA atSign, sideB atSign
  /// - Makes SocketConnector objects for new sessions
  /// - Assigns sockets to SocketConnectors once they have completed auth
  /// (Part of the socket auth job now is to determine the session ID and the atSign)
  @override
  Future<(PortPair, Isolate, SendPort)> spawnNewSinglePortIsolate(
    String address,
    bool useTLS,
    int bindPort,
  ) async {
    /// Spawn the isolate and wait for it to send back the issued port numbers
    ReceivePort fromSpawned = ReceivePort('port $bindPort');

    SinglePortIsolateParams parameters = (
      fromSpawned.sendPort, // spawned will use this to communicate with main
      BuildEnv.enableSnoop && logTraffic, // logTraffic
      verbose, // verbose logging
      '$address:$bindPort', // logging tag
      address,
      useTLS,
      bindPort,
      halfCloseTimeout,
    );

    /// This function is meant to be run in a separate isolate
    /// It starts the socket connector, and sends back the assigned ports to the main isolate
    /// It then waits for socket connector to die before shutting itself down
    void singlePortIsolateEntryPoint(SinglePortIsolateParams params) async {
      SinglePortWorker worker = SinglePortWorker(
        toMain: params.$1,
        logTraffic: params.$2,
        verbose: params.$3,
        loggingTag: params.$4,
        address: params.$5,
        useTLS: params.$6,
        bindPort: params.$7,
        halfCloseTimeout: params.$8,
      );

      await worker.run();
    }

    logger.info("Spawning single-port isolate for port $bindPort");

    // Spawn the isolate
    final exitPort = ReceivePort();
    Isolate spawned = await Isolate.spawn<SinglePortIsolateParams>(
      singlePortIsolateEntryPoint,
      parameters,
      onExit: exitPort.sendPort,
    );
    final toWorker = Completer<SendPort>();
    _register(spawned, fromSpawned, exitPort, toWorker.future,
        carries: () => [
              for (final MapEntry(key: id, value: si) in sessions.entries)
                if (si.params.only443) id,
            ]);

    Completer receivedSendToSpawned = Completer();
    late SendPort toSpawned;

    logger.info('Listening for messages from spawned isolate');
    fromSpawned.listen((msg) async {
      if (msg is SendPort) {
        toSpawned = msg;
        toWorker.complete(msg);
        receivedSendToSpawned.complete();
        return;
      }
      if (msg is IIRequest) {
        switch (msg.type) {
          case 'lookup':
            await lookup(msg, toSpawned);
            break;
          case 'signingKey':
            recordSigningKey(msg.payload['sessionId'], msg.payload['key']);
            break;
          case 'newConnection' ||
              'connectionClosed' ||
              'progress' ||
              'sessionComplete':
            await handleWorkerReport(msg);
            break;
          case 'startRefused':
            _handleStartRefused(msg);
            break;
          case 'handleIsolateFailure':
            logger.shout('');
            logger.shout('Single-port isolate failed: ${msg.payload}');
            logger.shout('');
            toSpawned.send(IIRequest.create('stop', false));
            await Future.delayed(Duration(milliseconds: 5));
            logger.shout('');
            logger.shout('Exiting');
            exit(1);
          default:
            toSpawned.send(
              IIResponse(
                id: msg.id,
                isError: true,
                payload: 'Unknown request type ${msg.type}',
              ),
            );
            break;
        }
        return;
      }

      logger.shout(
        'Unknown message from isolate -'
        ' type: ${msg.runtimeType} message: $msg',
      );
    }, onDone: () => _workers.remove(spawned));

    // Wait to receive the SendPort from the spawned isolate
    try {
      logger.info('Waiting for isolate to send its port pair info');
      await receivedSendToSpawned.future.timeout(
        Duration(milliseconds: isolateStartTimeoutMs),
      );
    } on TimeoutException catch (_) {
      throw TimeoutException(
        'No sendPort received after ${isolateStartTimeoutMs}ms',
      );
    }

    if (_stopped) {
      throw StateError('srvd stopped while starting the 443 listener');
    }
    return (portPair443, spawned, toSpawned);
  }

  Future<void> _tryNack(
    AtNotification request,
    String sessionId,
    String message,
    String namespace,
  ) async {
    Object? failure;
    try {
      failure = _whyNotAnswered(
        request,
        await sendNack(
          request: request,
          sessionId: sessionId,
          message: message,
          namespace: namespace,
        ),
      );
    } catch (e) {
      failure = e;
    }
    if (failure != null) {
      logger.shout('The NACK for session $sessionId to ${request.from} was not'
          ' sent: $failure');
    }
  }

  /// The key [name] in relay namespace [namespace], shared with [to], with
  /// [metadata]. It is not namespace-aware, so at_client sends it in
  /// [namespace] rather than folding it into this client's own.
  @visibleForTesting
  AtKey relayKey(String name, String to, String namespace, Metadata metadata) =>
      AtKey()
        ..key = name
        ..sharedBy = atSign
        ..sharedWith = to
        ..namespace = namespace
        ..metadata = (metadata..namespaceAware = false);

  /// Notifies the sender of [request], made in relay namespace [namespace],
  /// that session [sessionId] was refused, and why, as [_answer] answers;
  /// the result says whether the notification failed.
  Future<NotificationResult> sendNack({
    required AtNotification request,
    required String sessionId,
    required String message,
    required String namespace,
  }) {
    var metaData = Metadata()
      ..isPublic = false
      ..isEncrypted = true;

    var atKey = relayKey('nack.$sessionId', request.from, namespace, metaData);

    return _answer(request, atKey, message, namespace);
  }
}

/// What srvd keeps, between re-checks, about one key of a session it
/// reports.
class _ReportedKey {
  bool beingChecked = false;

  /// Whether the key's atServer answered late in the re-check under way.
  bool answeredLate = false;

  /// The re-checks in a row that failed or were answered late.
  int notPrompt = 0;

  /// The re-checks in a row that could not tell where the key is.
  int failures = 0;

  /// The intervals still to let pass before the key's next re-check.
  int toSkip = 0;

  /// The pass at which a failure of the key was last said.
  int? saidAt;

  /// Whether a failure was said that no later good answer has been.
  bool owesAgain = false;

  /// Whether to re-check the key now, at an interval's end.
  bool due() {
    if (beingChecked) return false;
    if (toSkip == 0) return true;
    toSkip--;
    return false;
  }
}
