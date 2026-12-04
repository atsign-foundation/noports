import 'package:noports_core/srv.dart';

typedef SrvGenerator<T> = Srv<T> Function(
  String,
  int, {
  int? localPort,
  bool? bindLocalPort,
  String? localHost,
  required RelayAuthenticator? relayAuthenticator,
  String? aesC2D,
  String? ivC2D,
  String? aesD2C,
  String? ivD2C,
  bool multi,
  bool detached,
  Duration timeout,
  Duration? controlChannelHeartbeat,
});

enum SupportedSshClient {
  openssh(cliArg: 'openssh'),
  dart(cliArg: 'dart');

  final String _cliArg;

  const SupportedSshClient({required String cliArg}) : _cliArg = cliArg;

  factory SupportedSshClient.fromString(String cliArg) {
    return SupportedSshClient.values.firstWhere(
      (arg) => arg._cliArg == cliArg.toLowerCase(),
      orElse: () => throw ArgumentError('Unsupported SSH client: $cliArg'),
    );
  }

  @override
  String toString() => _cliArg;
}

enum SupportedSshAlgorithm {
  ed25519(cliArg: 'ssh-ed25519'),
  rsa(cliArg: 'ssh-rsa');

  final String _cliArg;

  const SupportedSshAlgorithm({required String cliArg}) : _cliArg = cliArg;

  factory SupportedSshAlgorithm.fromString(String cliArg) {
    return SupportedSshAlgorithm.values.firstWhere(
      (arg) => arg._cliArg == cliArg,
      orElse: () => throw ArgumentError('Unsupported SSH algorithm: $cliArg'),
    );
  }

  @override
  String toString() => _cliArg;
}

enum RelayAuthMode {
  /// simple payload - signed response to implicit challenge
  payload,

  /// encrypted signed response to explicit challenge
  escr,
}

/// The relay auth mode of each side of a session, as a session request names
/// them in its `relayAuthModes`.
typedef RelayAuthModesBySide = ({RelayAuthMode sideA, RelayAuthMode sideB});

/// How long a tunnelled connection stays open with nothing relayed once one
/// end has finished sending, at every hop: client, relay and daemon.
///
/// A client which shuts down the write half of its socket once its request
/// is sent is still relayed the answer. Without this each hop closed the
/// connection as soon as either end finished, and the answer was lost unless
/// it had already arrived (socket_connector issue 47).
const Duration tunnelHalfCloseTimeout = Duration(minutes: 2);

/// [timeout], once checked to be a half-close timeout a relay may use: not
/// negative, and no longer than [tunnelHalfCloseTimeout], since the client
/// and daemon wait no longer than that and a longer wait would gain nothing.
Duration checkedHalfCloseTimeout(Duration timeout) {
  if (timeout.isNegative || timeout > tunnelHalfCloseTimeout) {
    throw ArgumentError.value(
      timeout,
      'halfCloseTimeout',
      'must be from zero to $tunnelHalfCloseTimeout',
    );
  }
  return timeout;
}
