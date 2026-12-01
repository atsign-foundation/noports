import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:noports_core/src/srvd/srvd_session_params.dart';
import 'package:noports_core/src/sshnp/util/srvd_channel/relay_messages.dart';
import 'package:noports_core/srvd.dart';
import 'package:noports_core/sshnp_foundation.dart';

/// A relay notification's key, read as [SrvdUtilMixin.relayKeyOf] reads it.
typedef RelayKey = ({String namespace, String messageType, List<String> topic});

mixin SrvdUtilMixin {
  AtSignLogger get logger;

  AtClient get atClient;

  /// [n]'s key as the relay reads it, lower-cased: the relay namespace it
  /// ends in before its sender, the label before that (the message type) and
  /// the labels before the type; null when it ends in no relay namespace.
  RelayKey? relayKeyOf(AtNotification n) {
    var key = n.key.toLowerCase();
    final recipient = '${n.to.toLowerCase()}:';
    if (key.startsWith(recipient)) key = key.substring(recipient.length);
    final sender = n.from.toLowerCase();
    for (final namespace in Srvd.namespaces) {
      final tail = '.$namespace$sender';
      if (key.endsWith(tail)) {
        final labels = key.substring(0, key.length - tail.length).split('.');
        final messageType = labels.removeLast();
        return (namespace: namespace, messageType: messageType, topic: labels);
      }
    }
    return null;
  }

  /// In either relay namespace:
  /// - `<device>.request_ports`
  /// - `<device>.auth_modes`
  /// - `discover_request`
  ///
  /// and session logging: `logging.<sessionId>.sessions.sshrvd`, or
  /// `logging.<sessionId>.<device>.sessions.relays.sshnp`.
  bool wellFormedRequest(AtNotification n, {bool throwIfFalse = true}) {
    if (n.value == null) {
      if (throwIfFalse) {
        throw ArgumentError('No content in notification ${n.key}');
      }
      return false;
    }
    try {
      final RelayKey? key = relayKeyOf(n);
      if (key == null) {
        if (throwIfFalse) {
          throw ArgumentError('malformed notification key ${n.key}');
        }
        return false;
      }
      final topic = key.topic;

      switch (key.messageType) {
        case 'request_ports':
          return topic.length <= 1;
        case 'auth_modes':
          return topic.length <= 1;
        case 'sessions':
          final bool sessionsWellFormed = key.namespace == Srvd.namespace
              ? topic.length == 2 && topic[0] == 'logging'
              : topic.length == 3 &&
                    topic[0] == 'logging' &&
                    RegExp('^$sshnpDeviceNameRegex\$').hasMatch(topic[2]);
          if (!sessionsWellFormed && throwIfFalse) {
            throw ArgumentError(
              'Invalid sessions sub-topic ${topic.join('.')}',
            );
          }
          return sessionsWellFormed;
        case 'discover_request':
          return true;

        default:
          if (throwIfFalse) {
            throw ArgumentError(
              'unknown "${key.messageType}" request received from ${n.from}',
            );
          }
          return false;
      }
    } catch (e, st) {
      logger.shout(
        'Exception $e while checking if notification should be accepted\n'
        'Stack Trace:\n'
        '$st',
      );
      if (throwIfFalse) {
        rethrow;
      }
      return false;
    }
  }

  /// The device name a session request's key names, its first segment
  /// lower-cased as [wellFormedRequest] lower-cases the key, when it matches
  /// [sshnpDeviceNameRegex] in full; null otherwise.
  String? deviceNameFromRequestKey(AtNotification n) {
    final RelayKey? key = relayKeyOf(n);
    if (key == null ||
        key.messageType != 'request_ports' ||
        key.topic.length != 1) {
      return null;
    }
    final name = key.topic.single;
    return RegExp('^$sshnpDeviceNameRegex\$').hasMatch(name) ? name : null;
  }

  /// Reads a session request's fields, from clients v4 onwards, without
  /// looking anything up; [withPayloadKeys] adds the public keys a
  /// payload-mode session needs.
  ///
  /// Throws [FormatException] when [encodedJson] is not JSON, and
  /// [ArgumentError] when it is not a map with a string sessionId. Once the
  /// session id is read, throws [SrvdRequestRefused] when a field is missing
  /// or malformed, naming the field and why, including when the session id
  /// is not a UUID, atSignA or atSignB is not a valid Atsign, relayAuthModes
  /// does not name a relay auth mode for both sides, or a side whose mode is
  /// ESCR has no relayAuthAesKey.
  SrvdSessionParams srvdSessionParamsFromJson(String encodedJson) {
    final Object? json = jsonDecode(encodedJson);
    if (json is! Map || json['sessionId'] is! String) {
      throw ArgumentError('A session request must be a map with a sessionId');
    }
    // NOTE: folded, so that every comparison and record key agrees on it
    final String sessionId = (json['sessionId'] as String).toLowerCase();

    Never refuse(String reason) => throw SrvdRequestRefused(
          sessionId: sessionId,
          multipleAcksOk: json['multipleAcksOk'] == true,
          reason: reason,
        );
    if (!isValidSessionId(sessionId)) {
      refuse('Parameter sessionId must be a UUID');
    }
    T required<T>(String name, String what) {
      final Object? v = json[name];
      return v is T ? v : refuse('Parameter $name must be $what');
    }

    T? optional<T>(String name, String what) {
      final Object? v = json[name];
      if (v is T?) return v;
      refuse('Parameter $name must be $what when present');
    }

    Atsign atsign(String name) {
      final String value = required<String>(name, 'a String');
      try {
        return value.toAtsign();
      } on InvalidAtSignException catch (e) {
        refuse('Parameter $name is not a valid Atsign: ${e.message}');
      }
    }

    final Atsign atSignA = atsign('atSignA');
    final Atsign atSignB = atsign('atSignB');
    final String clientNonce = required<String>('clientNonce', 'a String');
    final bool authenticateSocketA =
        required<bool>('authenticateSocketA', 'a bool');
    final bool authenticateSocketB =
        required<bool>('authenticateSocketB', 'a bool');
    final String relayAuthModeName =
        optional<String>('relayAuthMode', 'a String') ??
            RelayAuthMode.payload.name;
    final RelayAuthMode relayAuthMode =
        RelayAuthMode.values.asNameMap()[relayAuthModeName] ??
            refuse('Parameter relayAuthMode must name a relay auth mode');
    final RelayAuthModesBySide? relayAuthModes =
        switch (optional<Map>('relayAuthModes', 'a map')) {
      null => null,
      final Map named => (
          sideA: _namedMode(named, 'sideA', refuse),
          sideB: _namedMode(named, 'sideB', refuse),
        ),
    };
    final List preFetch =
        optional<List>('preFetch', 'a list of strings') ?? const [];
    if (preFetch.any((e) => e is! String)) {
      refuse('Parameter preFetch must be a list of strings');
    }

    final params = SrvdSessionParams(
      sessionId: sessionId,
      sessionIdAsSent: json['sessionId'] as String,
      atSignA: atSignA,
      atSignB: atSignB,
      authenticateSocketA: authenticateSocketA,
      authenticateSocketB: authenticateSocketB,
      rvdNonce: DateTime.now().toIso8601String(),
      clientNonce: clientNonce,
      relayAuthMode: relayAuthMode,
      relayAuthAesKey: optional<String>('relayAuthAesKey', 'a String'),
      relayAuthModes: relayAuthModes,
      only443: optional<bool>('only443', 'a bool') ?? false,
      multipleAcksOk: optional<bool>('multipleAcksOk', 'a bool') ?? false,
      preFetch: List<String>.from(preFetch),
      sendJsonResponse: optional<bool>('sendJsonResponse', 'a bool') ?? false,
    );
    if (params.relayAuthAesKey == null &&
        (params.sideAMode == RelayAuthMode.escr ||
            params.sideBMode == RelayAuthMode.escr)) {
      refuse(
        'Parameter relayAuthAesKey is required for a side whose mode is'
        ' ESCR',
      );
    }
    return params;
  }

  static RelayAuthMode _namedMode(
    Map named,
    String side,
    Never Function(String) refuse,
  ) {
    final Object? name = named[side];
    if (name == null) {
      refuse('Parameter relayAuthModes must name a mode for $side');
    }
    return (name is String ? RelayAuthMode.values.asNameMap()[name] : null) ??
        refuse('Parameter relayAuthModes must name a relay auth mode for'
            ' $side');
  }

  /// [params] with the public key of each side that authenticates and may
  /// authenticate by legacy: a side whose mode is legacy, or is left to the
  /// client; [params] itself when there is none. An ESCR side looks its
  /// signing key up at socket-auth time instead.
  Future<SrvdSessionParams> withPayloadKeys(SrvdSessionParams params) async {
    final bool fetchA = params.authenticateSocketA &&
        params.sideAMode != RelayAuthMode.escr;
    final bool fetchB = params.authenticateSocketB &&
        params.sideBMode != RelayAuthMode.escr;
    if (!(fetchA || fetchB)) {
      return params;
    }
    return SrvdSessionParams(
      sessionId: params.sessionId,
      sessionIdAsSent: params.sessionIdAsSent,
      atSignA: params.atSignA,
      atSignB: params.atSignB,
      authenticateSocketA: params.authenticateSocketA,
      authenticateSocketB: params.authenticateSocketB,
      publicKeyA: fetchA ? await _fetchPublicKey(params.atSignA) : null,
      publicKeyB: fetchB ? await _fetchPublicKey(params.atSignB) : null,
      rvdNonce: params.rvdNonce,
      clientNonce: params.clientNonce,
      relayAuthMode: params.relayAuthMode,
      relayAuthAesKey: params.relayAuthAesKey,
      relayAuthModes: params.relayAuthModes,
      only443: params.only443,
      multipleAcksOk: params.multipleAcksOk,
      preFetch: params.preFetch,
      sendJsonResponse: params.sendJsonResponse,
    );
  }

  /// The answer to a port request for [sessionParams]: JSON listing
  /// [servedNamespaces] when the request asks for JSON, else the CSV form.
  String createResponseValue(
    String ipAddress,
    int portA,
    int portB,
    SrvdSessionParams sessionParams, {
    required List<String> servedNamespaces,
  }) {
    if (sessionParams.sendJsonResponse) {
      return jsonEncode(
        RelayResponse(
          address: ipAddress,
          portA: portA,
          portB: portB,
          rvdNonce: sessionParams.rvdNonce,
          supportsEventLogging: true,
          // NOTE: a client sends auth_modes, which a side the request left
          // to it waits for, only when this is true.
          autoDetectsRelayAuth: true,
          appliedRelayAuthModes: sessionParams.relayAuthModes != null,
          namespaces: servedNamespaces,
        ),
      );
    } else {
      return '$ipAddress,$portA,$portB,${sessionParams.rvdNonce}';
    }
  }

  Future<String?> _fetchPublicKey(String atSign) =>
      getRemotePK(atClient: atClient, atSign: atSign);
}
