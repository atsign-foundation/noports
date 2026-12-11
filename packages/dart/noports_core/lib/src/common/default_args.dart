import 'package:noports_core/src/common/io_types.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/srv.dart';

class DefaultArgs {
  static const String namespace = 'sshnp';
  @Deprecated("No longer used")
  static const String storagePathSubDirectory = '.sshnp';
  static const SupportedSshAlgorithm sshAlgorithm =
      SupportedSshAlgorithm.ed25519;
  static const bool verbose = false;
  static const bool quiet = false;
  static const String rootDomain = 'root.atsign.org';
  static const SrvGenerator srvGenerator = Srv.exec;
  static const int remoteSshdPort = 22;

  /// value in seconds after which idle ssh tunnels will be closed
  static const int idleTimeout = 15;
  static const bool help = false;
  static const bool addForwardsToTunnel = false;
  static final bool allowLocalFileSystem =
      Platform.isLinux || Platform.isMacOS || Platform.isWindows;
  static const bool authenticateClientToRvd = true;
  static const bool authenticateDeviceToRvd = true;
  static const bool encryptRvdTraffic = true;

  /// Default relay auth mode. ESCR (the strongest) is the default: the relay
  /// authenticates each side by its own mode, so a client can use its best
  /// without knowing the daemon's capabilities in advance. Legacy remains
  /// available as an explicit override (`--relay-auth-mode payload`).
  static const RelayAuthMode relayAuthMode = RelayAuthMode.escr;

  /// How long a daemon or relay holds the lock that makes one instance of
  /// several sharing an atSign handle a session request.
  static const Duration sessionMutexTtl = Duration(seconds: 30);

  /// How long a client should wait for response after pinging a NoPorts daemon
  static const int daemonPingTimeoutSeconds = 20;
  static const Duration daemonPingTimeoutDuration = Duration(
    seconds: daemonPingTimeoutSeconds,
  );

  /// How long a client should wait for response from a NoPorts relay
  static const int relayResponseTimeoutSeconds = 20;
  static const Duration relayResponseTimeoutDuration = Duration(
    seconds: relayResponseTimeoutSeconds,
  );

  /// How long srv should stay running if SocketConnector has no connections
  static const int srvTimeoutInSeconds = 30;
  static const Duration srvTimeout = Duration(seconds: srvTimeoutInSeconds);

  /// How frequently to send heartbeats over the control channel.
  ///
  /// Heartbeats are an attempt to persuade over-zealous network
  /// intermediaries that the control channel shouldn't be closed due to lack
  /// of activity.
  static const int controlChannelHeartbeatIntervalMins = 5;
  static const Duration controlChannelHeartbeatInterval = Duration(
    minutes: controlChannelHeartbeatIntervalMins,
  );

  /// namespace for event logging
  static const String eventLoggingNamespace = 'events.logging.sshnp';

  /// The namespace of the events config shared for [device] alone, beneath
  /// [namespace] so that the device's own grant covers it.
  static String deviceEventLoggingNamespace(String device) =>
      'events.logging.$device.$namespace';
}

class DefaultSshnpArgs {
  static const String device = 'default';
  static const int localPort = 0;
  static const bool sendSshPublicKey = false;
  static const List<String> localSshOptions = <String>[];
  static const bool listDevices = false;
  static const SupportedSshClient sshClient = SupportedSshClient.openssh;
}

class DefaultSshnpdArgs {
  static const SupportedSshClient sshClient = SupportedSshClient.openssh;
  static const int localSshdPort = 22;
  static const String deviceGroupName = '__none__';
  static const String sshPublicKeyPermissions = "";
  static const Duration policyHeartbeatFrequency = Duration(minutes: 5);
  static const String permitOpen = 'localhost:22,localhost:3389';
  static const int clientKeyCheckSecs = 10;
}
