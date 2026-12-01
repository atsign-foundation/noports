import 'package:noports_core/src/srvd/srvd.dart' show Srvd;
import 'package:noports_core/utils.dart';
import 'package:at_commons/atsign.dart';

/// The payload of a client's `ssh_request` notification to a daemon.
/// Construction throws an [ArgumentError] if a field is invalid, including a
/// [sessionId] which is not a UUID.
class SshnpSessionRequest {
  final bool direct;
  final String sessionId;
  final String host;
  final int port;
  final bool? authenticateToRvd;
  final RelayAuthMode relayAuthMode;
  final String? relayAuthAesKey;
  final String? clientNonce;
  final String? rvdNonce;
  final bool? encryptRvdTraffic;
  final String? clientEphemeralPK;
  final String? clientEphemeralPKType;
  final String? username;
  final int? remoteForwardPort;
  final String? privateKey;
  final bool twinKeys;
  final Atsign? relayAtsign;

  /// The relay namespaces the session's relay serves, as
  /// [Srvd.namespacesFrom] reads them; null when the request has no
  /// namespace list.
  final List<String>? relayNamespaces;

  SshnpSessionRequest({
    required this.direct,
    required this.sessionId,
    required this.host,
    required this.port,
    // optional params
    this.authenticateToRvd,
    required this.relayAuthMode,
    required this.relayAuthAesKey,
    this.clientNonce,
    this.rvdNonce,
    this.encryptRvdTraffic,
    this.clientEphemeralPK,
    this.clientEphemeralPKType,
    // required for reverse (direct = false)
    this.username,
    this.remoteForwardPort,
    this.privateKey,
    required this.twinKeys,
    required this.relayAtsign,
    required this.relayNamespaces,
  }) {
    // sessionId, host (of the rvd) and port (of the rvd) are required.
    assertValidSessionId(sessionId);
    assertValidValue('host', host, String);
    assertValidValue('port', port, int);

    // v5+ params are not required but must be valid if supplied
    assertNullOrValidValue('authenticateToRvd', authenticateToRvd, bool);
    assertNullOrValidValue('clientNonce', clientNonce, String);
    assertNullOrValidValue('rvdNonce', rvdNonce, String);
    assertNullOrValidValue('encryptRvdTraffic', encryptRvdTraffic, bool);
    assertNullOrValidValue('clientEphemeralPK', clientEphemeralPK, String);
    assertNullOrValidValue(
      'clientEphemeralPKType',
      clientEphemeralPKType,
      String,
    );

    // If a reverse ssh (v3, LEGACY BEHAVIOUR) is being requested, then we
    // also require a username (to ssh back to the client), a privateKey (for
    // that ssh) and a remoteForwardPort, to set up the ssh tunnel back to
    // this device from the client side.
    if (!direct) {
      assertValidValue('username', username, String);
      assertValidValue('remoteForwardPort', remoteForwardPort, int);
      assertValidValue('privateKey', privateKey, String);
    }
  }

  static SshnpSessionRequest fromJson(Map<String, dynamic> json) {
    return SshnpSessionRequest(
      direct: json['direct'],
      sessionId: json['sessionId'],
      host: json['host'],
      port: json['port'],
      authenticateToRvd: json['authenticateToRvd'],
      relayAuthMode: json['relayAuthMode'] == null
          ? RelayAuthMode.payload
          : RelayAuthMode.values.byName(json['relayAuthMode']),
      relayAuthAesKey: json['relayAuthAesKey'],
      clientNonce: json['clientNonce'],
      rvdNonce: json['rvdNonce'],
      encryptRvdTraffic: json['encryptRvdTraffic'],
      clientEphemeralPK: json['clientEphemeralPK'],
      clientEphemeralPKType: json['clientEphemeralPKType'],
      twinKeys: json['twinKeys'] ?? false,
      relayAtsign: json['relayAtsign'],
      relayNamespaces: Srvd.namespacesFrom(json['relayNamespaces']),
    );
  }

  /// NB: Do not change any existing names as this will break all previous daemons
  Map<String, dynamic> toJson() => {
    'direct': direct,
    'sessionId': sessionId,
    'host': host,
    'port': port,
    'authenticateToRvd': authenticateToRvd,
    'relayAuthMode': relayAuthMode.name,
    'relayAuthAesKey': relayAuthAesKey,
    'clientNonce': clientNonce,
    'rvdNonce': rvdNonce,
    'encryptRvdTraffic': encryptRvdTraffic,
    'clientEphemeralPK': clientEphemeralPK,
    'clientEphemeralPKType': clientEphemeralPKType,
    'twinKeys': twinKeys,
    'relayAtsign': relayAtsign,
    if (relayNamespaces != null) 'relayNamespaces': relayNamespaces,
  };
}

/// The payload of a client's `npt_request` notification to a daemon.
/// Construction throws an [ArgumentError] if [sessionId] is not a UUID.
class NptSessionRequest {
  static const int defaultTimeout = 1000 * 60;
  final String sessionId;
  final String rvdHost;
  final int rvdPort;
  final String requestedHost;
  final int requestedPort;
  final bool authenticateToRvd;
  final RelayAuthMode relayAuthMode;
  final String? relayAuthAesKey;
  final String clientNonce;
  final String rvdNonce;
  final bool encryptRvdTraffic;
  final String clientEphemeralPK;
  final String clientEphemeralPKType;
  final Duration timeout;
  final bool twinKeys;
  final Atsign? relayAtsign;

  /// The relay namespaces the session's relay serves, as
  /// [Srvd.namespacesFrom] reads them; null when the request has no
  /// namespace list.
  final List<String>? relayNamespaces;

  NptSessionRequest({
    required this.sessionId,
    required this.rvdHost,
    required this.rvdPort,
    required this.requestedHost,
    required this.requestedPort,
    required this.authenticateToRvd,
    required this.relayAuthMode,
    required this.relayAuthAesKey,
    required this.clientNonce,
    required this.rvdNonce,
    required this.encryptRvdTraffic,
    required this.clientEphemeralPK,
    required this.clientEphemeralPKType,
    required this.timeout,
    required this.twinKeys,
    required this.relayAtsign,
    required this.relayNamespaces,
  }) {
    assertValidSessionId(sessionId);
  }

  static NptSessionRequest fromJson(Map<String, dynamic> json) {
    return NptSessionRequest(
      sessionId: json['sessionId'],
      rvdHost: json['rvdHost'],
      rvdPort: json['rvdPort'],
      requestedHost: json['requestedHost'],
      requestedPort: json['requestedPort'],
      authenticateToRvd: json['authenticateToRvd'],
      relayAuthMode: json['relayAuthMode'] == null
          ? RelayAuthMode.payload
          : RelayAuthMode.values.byName(json['relayAuthMode']),
      relayAuthAesKey: json['relayAuthAesKey'],
      clientNonce: json['clientNonce'],
      rvdNonce: json['rvdNonce'],
      encryptRvdTraffic: json['encryptRvdTraffic'],
      clientEphemeralPK: json['clientEphemeralPK'],
      clientEphemeralPKType: json['clientEphemeralPKType'],
      timeout: Duration(milliseconds: json['timeout'] ?? defaultTimeout),
      twinKeys: json['twinKeys'] ?? false,
      relayAtsign: json['relayAtsign'],
      relayNamespaces: Srvd.namespacesFrom(json['relayNamespaces']),
    );
  }

  /// NB: Do not change any existing names as this will break all previous daemons
  Map<String, dynamic> toJson() => {
    'sessionId': sessionId,
    'rvdHost': rvdHost,
    'rvdPort': rvdPort,
    'requestedPort': requestedPort,
    'requestedHost': requestedHost,
    'authenticateToRvd': authenticateToRvd,
    'relayAuthMode': relayAuthMode.name,
    'relayAuthAesKey': relayAuthAesKey,
    'clientNonce': clientNonce,
    'rvdNonce': rvdNonce,
    'encryptRvdTraffic': encryptRvdTraffic,
    'clientEphemeralPK': clientEphemeralPK,
    'clientEphemeralPKType': clientEphemeralPKType,
    'timeout': timeout.inMilliseconds,
    'twinKeys': twinKeys,
    'relayAtsign': relayAtsign,
    if (relayNamespaces != null) 'relayNamespaces': relayNamespaces,
  };
}
