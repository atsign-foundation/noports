import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/at_client_mixins.dart';
import 'package:noports_core/events.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_core/src/events/noports_event_types.dart';

final AtSignLogger _logger = AtSignLogger('NPAImpl');

class NPAImpl
    with AtClientBindings, AtEventLogger, AtEventListener
    implements NPA {
  @override
  final AtSignLogger logger = _logger;

  @override
  late AtClient atClient;

  @override
  final String homeDirectory;

  @override
  Atsign get policyAtsign => atClient.getCurrentAtSign()!.toAtsign();

  @override
  final Atsign? eventLoggingAtsign;

  AtEventConfig? elc;

  final Set<Atsign> _sharedElcWith = {};

  /// How long a device's events config this service shares lasts, on the
  /// daemon's atServer as on this one, unless shared again.
  static const Duration eventsConfigTtl = Duration(hours: 24);

  /// How old this service's last share of a device's events config must be
  /// before a report shares it again.
  static const Duration eventsConfigReshareAfter = Duration(hours: 12);

  /// The most devices of one Atsign this service shares a per-device events
  /// config with, per run of the service.
  final int deviceConfigsPerAtsign;

  /// When this service last shared each device's events config, by Atsign
  /// and device.
  final Map<Atsign, Map<String, DateTime>> _sharedDeviceElcAt = {};

  /// The time now, for deciding whether a share is old enough to share
  /// again.
  final DateTime Function() _now;

  /// The Atsigns whose device limit has been logged.
  final Set<Atsign> _deviceLimitLogged = {};

  @override
  final NPARequestHandler handler;

  NPAImpl({
    // final fields
    required this.atClient,
    required this.homeDirectory,
    required this.handler,
    required this.eventLoggingAtsign,
    @visibleForTesting this.deviceConfigsPerAtsign = 1000,
    @visibleForTesting DateTime Function() now = DateTime.now,
  }) : _now = now {
    logger.hierarchicalLoggingEnabled = true;
    logger.logger.level = Level.SHOUT;
  }

  static Future<NPA> fromCommandLineArgs(
    List<String> args, {
    required NPARequestHandler handler,
    AtClient? atClient,
    FutureOr<AtClient> Function(NPAParams)? atClientGenerator,
    void Function(Object, StackTrace)? usageCallback,
  }) async {
    try {
      final NPAParams p;
      try {
        p = await NPAParams.fromArgs(args);
      } on FormatException catch (e) {
        throw ArgumentError(e.message);
      }

      // Check atKeyFile selected exists
      if (!await File(p.atKeysFilePath).exists()) {
        throw ArgumentError('Unable to find .atKeys file: ${p.atKeysFilePath}');
      }

      AtSignLogger.root_level = 'SHOUT';
      if (p.verbose) {
        AtSignLogger.root_level = 'INFO';
      }

      if (atClient == null && atClientGenerator == null) {
        throw StateError('atClient and atClientGenerator are both null');
      }

      atClient ??= await atClientGenerator!(p);

      var sshnpa = NPAImpl(
        atClient: atClient,
        homeDirectory: p.homeDirectory,
        handler: handler,
        eventLoggingAtsign: p.eventLoggingAtsign?.toAtsign(),
      );

      if (p.verbose) {
        sshnpa.logger.logger.level = Level.INFO;
      }

      return sshnpa;
    } on ArgumentError catch (e, s) {
      usageCallback?.call(e, s);
      rethrow;
    }
  }

  @override
  Future<void> run() async {
    if (eventLoggingAtsign != null) {
      try {
        elc = await getEventLoggingConfig(
          atSign: eventLoggingAtsign!,
          namespace: DefaultArgs.eventLoggingNamespace,
        );
      } catch (e) {
        throw EventLoggingConfigException(eventLoggingAtsign!, e);
      }
      logger.shout(
        'Fetched AtEventLogger config $elc from $eventLoggingAtsign',
      );
    }

    _startPolicyInfoRpcServer();

    subscribe(regex: r'.*\.devices\.policy\.sshnp', shouldDecrypt: true).listen(
      (AtNotification n) async {
        if (n.value == null || elc == null) return;
        final Atsign from = n.from.toAtsign();
        if (!handler.hasRulesFor(from)) return;

        if (_sharedElcWith.add(from)) {
          try {
            logger.info('Sharing event logging config with $from');
            await shareEventLoggingConfigWithAtsigns(
              config: elc!,
              atSigns: [from],
              namespace: DefaultArgs.eventLoggingNamespace,
            );
          } catch (e) {
            _sharedElcWith.remove(from);
            logger.warning(
              'Failed to share event logging config with $from: $e',
            );
          }
        }

        final ({String device, bool asks})? report = _deviceReport(n);
        if (report != null) {
          await _shareDeviceEventsConfig(from, report.device, report.asks);
        }
      },
    );
  }

  static final RegExp _deviceReportName = RegExp(
    '^report\\.($sshnpDeviceNameRegex)\\.devices\\.policy'
    '\\.${DefaultArgs.namespace}\$',
  );

  /// The device a heartbeat [n] names, and whether it asks for an events
  /// config, when it is a device-named report,
  /// `report.<device>.devices.policy.sshnp`, holding JSON; null otherwise.
  ({String device, bool asks})? _deviceReport(AtNotification n) {
    var name = n.key.toLowerCase();
    name = name.substring(name.indexOf(':') + 1);
    final int at = name.lastIndexOf('@');
    if (at >= 0) name = name.substring(0, at);
    final match = _deviceReportName.firstMatch(name);
    if (match == null) return null;
    try {
      final Object? heartbeat = jsonDecode(n.value!);
      if (heartbeat is! Map) return null;
      return (
        device: match.group(1)!,
        asks: heartbeat['needEventLoggingConfig'] == true,
      );
    } on FormatException {
      return null;
    }
  }

  /// Whether a config last shared at [sharedAt], or never, is due to be
  /// shared again.
  bool _dueForShare(DateTime? sharedAt) =>
      sharedAt == null ||
      _now().difference(sharedAt) > eventsConfigReshareAfter;

  /// Puts [device]'s time in [times] back to [before], or removes it when
  /// there was none.
  static void _restore(
    Map<String, DateTime> times,
    String device,
    DateTime? before,
  ) {
    if (before == null) {
      times.remove(device);
    } else {
      times[device] = before;
    }
  }

  /// Shares the events config with [atSign] for [device] alone: when the
  /// report [asks] for one and this run has not shared it, or when this
  /// run's last share is older than [eventsConfigReshareAfter]; and only
  /// while [atSign] has fewer than [deviceConfigsPerAtsign] devices shared.
  Future<void> _shareDeviceEventsConfig(
    Atsign atSign,
    String device,
    bool asks,
  ) async {
    final shared = _sharedDeviceElcAt.putIfAbsent(atSign, () => {});
    final DateTime? sharedAt = shared[device];
    if (sharedAt == null ? !asks : !_dueForShare(sharedAt)) return;
    if (sharedAt == null && shared.length >= deviceConfigsPerAtsign) {
      if (_deviceLimitLogged.add(atSign)) {
        logger.shout(
          'Not sharing an events config for device $device with $atSign:'
          ' it has one for $deviceConfigsPerAtsign devices, the most shared'
          ' with one Atsign',
        );
      }
      return;
    }
    shared[device] = _now();
    try {
      logger.info('Sharing the events config for device $device with $atSign');
      await shareEventLoggingConfigWithAtsigns(
        config: elc!,
        atSigns: [atSign],
        namespace: DefaultArgs.deviceEventLoggingNamespace(device),
        ttl: eventsConfigTtl,
      );
    } catch (e) {
      _restore(shared, device, sharedAt);
      logger.warning(
        'Failed to share the events config for device $device'
        ' with $atSign: $e',
      );
    }
  }

  @override
  Future<void> sendEvent(Map<String, dynamic> event) async {
    if (elc == null) return;
    try {
      await logEvent(elc!, event);
    } catch (e) {
      logger.shout('Failed to log event ${event['event']}: $e');
    }
  }

  @override
  Future<void> flushEvents({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      await closeEventLogger().timeout(timeout);
    } on TimeoutException {
      logger.shout('Gave up waiting for events to be sent after $timeout');
    }
  }

  late final AtRpc _policyInfoRpcServer;

  /// The answering half for auth checks a daemon names for its device,
  /// one label beneath [DefaultArgs.namespace].
  late final AtRpc _deviceAuthCheckServer;

  void _startPolicyInfoRpcServer() {
    _policyInfoRpcServer = _authCheckServer(serveAskersBeneath: false);
    _deviceAuthCheckServer = _authCheckServer(serveAskersBeneath: true);

    _policyInfoRpcServer.start();
    _deviceAuthCheckServer.start();

    logger.info(
      'Listening for requests at'
      ' ${_policyInfoRpcServer.domainNameSpace}'
      '.${_policyInfoRpcServer.rpcsNameSpace}'
      '.${_policyInfoRpcServer.baseNameSpace}'
      ' and one device label beneath it',
    );
  }

  AtRpc _authCheckServer({required bool serveAskersBeneath}) => AtRpc(
        atClient: atClient,
        baseNameSpace: DefaultArgs.namespace,
        domainNameSpace: 'auth_checks',
        callbacks: PolicyInfoRpcRequestHandler(
          policyAtsign: policyAtsign,
          namespace: DefaultArgs.namespace,
          handler: handler,
          atClient: atClient,
          onEvent: sendEvent,
        ),
        allowList: _DaemonsWithRules(handler),
        allowAll: false,
        isClient: false,
        isServer: true,
        enableRequestMutex: true,
        serveAskersBeneath: serveAskersBeneath,
      );
}

class PolicyInfoRpcRequestHandler
    with AtClientBindings
    implements AtRpcCallbacks {
  @override
  final AtClient atClient;
  @override
  final AtSignLogger logger = AtSignLogger('PolicyInfoRpcRequestHandler');

  final Atsign policyAtsign;
  final String namespace;
  final NPARequestHandler handler;

  /// Receives each policy event.
  final Future<void> Function(Map<String, dynamic> event) onEvent;

  PolicyInfoRpcRequestHandler({
    required this.policyAtsign,
    required this.namespace,
    required this.handler,
    required this.atClient,
    required this.onEvent,
  });

  /// Builds an event with [build] and hands it to [onEvent]. A failure in
  /// either is logged and swallowed: the event log must never change the
  /// answer a daemon gets.
  Future<void> _sendEvent(Map<String, dynamic> Function() build) async {
    try {
      await onEvent(build());
    } catch (e) {
      logger.warning('Failed to log policy event: $e');
    }
  }

  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
    logger.info(
      'Received request from $fromAtSign: '
      '${jsonPrettyPrinter.convert(request.toJson())}',
    );

    NPAAuthCheckRequest authCheckRequest = NPAAuthCheckRequest.fromJson(
      request.payload,
    );
    final Atsign sender = fromAtSign.toAtsign();
    final bool aboutItself = sender == authCheckRequest.daemonAtsign.toAtsign();
    final String? arrivedUnder = request.arrivedUnder?.toLowerCase();
    final bool aboutItsDevice = arrivedUnder == null ||
        arrivedUnder ==
            '${authCheckRequest.daemonDeviceName}.$namespace'.toLowerCase();
    final bool refused = !aboutItself || !aboutItsDevice;
    NPAAuthCheckResponse answer;
    String? failure;
    if (!aboutItself) {
      logger.warning(
        'Refusing a check from $fromAtSign'
        ' about ${authCheckRequest.daemonAtsign}',
      );
      answer = NPAAuthCheckResponse(
        authorized: false,
        message: 'A daemon may ask only about itself',
        permitOpen: [],
      );
    } else if (!aboutItsDevice) {
      logger.warning(
        'Refusing a check from $fromAtSign under ${jsonEncode(arrivedUnder)}'
        ' about device ${jsonEncode(authCheckRequest.daemonDeviceName)}',
      );
      answer = NPAAuthCheckResponse(
        authorized: false,
        message: 'A device may ask only about itself',
        permitOpen: [],
      );
    } else {
      try {
        answer = await handler.doAuthCheck(authCheckRequest);
      } catch (e, st) {
        logger.shout('Exception: $e : StackTrace : \n$st');
        failure = '$e';
        answer = NPAAuthCheckResponse(
          authorized: false,
          message: 'Exception: $e',
          permitOpen: [],
        );
      }
    }
    final AtRpcResp rpcResponse = AtRpcResp(
      reqId: request.reqId,
      respType: AtRpcRespType.success,
      payload: answer.toJson(),
    );

    await _sendEvent(() {
      final String? error = failure;
      if (refused) {
        return PolicyEvent.requestRefused(
          policyAtsign: policyAtsign,
          fromAtsign: sender,
          request: authCheckRequest,
          response: answer,
          arrivedUnder: arrivedUnder,
        );
      } else if (error != null) {
        return PolicyEvent.policyCheckFailed(
          policyAtsign: policyAtsign,
          fromAtsign: sender,
          request: authCheckRequest,
          error: error,
        );
      } else if (answer.authorized) {
        return PolicyEvent.clientAdmitted(
          policyAtsign: policyAtsign,
          fromAtsign: sender,
          request: authCheckRequest,
          response: answer,
        );
      } else {
        return PolicyEvent.clientRejected(
          policyAtsign: policyAtsign,
          fromAtsign: sender,
          request: authCheckRequest,
          response: answer,
        );
      }
    });

    // We will send a 'log' notification to ourselves
    var logKey = AtKey()
      ..key = '${DateTime.now().millisecondsSinceEpoch}.logs.policy'
      ..sharedBy = policyAtsign
      ..sharedWith = policyAtsign
      ..namespace = namespace
      ..metadata = (Metadata()
        ..isPublic = false
        ..isEncrypted = true
        ..namespaceAware = true);
    sentOrSaidWhy(
      logger,
      atClient,
      await notify(
        logKey,
        jsonEncode({
          'daemon': fromAtSign,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'payload': {'request': request, 'response': rpcResponse},
        }),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
        ttln: Duration(hours: 1),
        cryptoProviderId: unaskedSendProvider(atClient),
      ),
      what: '$logKey',
      peer: policyAtsign,
    );
    return rpcResponse;
  }

  /// We're not sending any RPCs so we don't implement `handleResponse`
  @override
  Future<void> handleResponse(AtRpcResp response) {
    throw UnimplementedError();
  }
}

/// The daemons [handler] has rules for, as the allow list [AtRpc] checks each
/// request's sender against; it answers only whether it holds an atSign.
class _DaemonsWithRules extends SetBase<String> {
  _DaemonsWithRules(this.handler);

  final NPARequestHandler handler;

  @override
  bool contains(Object? element) {
    final atSign = element is String ? canonicalAtsign(element) : null;
    return atSign != null && handler.hasRulesFor(atSign);
  }

  @override
  String? lookup(Object? element) =>
      contains(element) ? element as String : null;

  @override
  Iterator<String> get iterator =>
      throw UnsupportedError('The daemons with rules are not listed');

  @override
  int get length =>
      throw UnsupportedError('The daemons with rules are not counted');

  @override
  bool add(String value) =>
      throw UnsupportedError('The daemons with rules come from the rules');

  @override
  bool remove(Object? value) =>
      throw UnsupportedError('The daemons with rules come from the rules');

  @override
  Set<String> toSet() =>
      throw UnsupportedError('The daemons with rules are not listed');

  @override
  String toString() => 'daemons with policy rules';
}
