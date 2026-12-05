import 'dart:async';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/at_client_mixins.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/features.dart';
import 'package:noports_core/src/common/mixins/async_completion.dart';
import 'package:noports_core/src/common/mixins/async_initialization.dart';
import 'package:noports_core/src/common/validation_utils.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show daemonSendRouting, whyNotSent;
import 'package:noports_core/src/common/enrollment_signature.dart'
    show signAndWrapRequest;
import 'package:noports_core/src/sshnp/impl/notification_request_message.dart';
import 'package:noports_core/src/sshnp/util/sshnp_ssh_key_handler/sshnp_ssh_key_handler.dart';
import 'package:noports_core/src/sshnp/util/sshnpd_channel/daemon_ping_record.dart';
import 'package:noports_core/src/sshnp/util/sshnpd_channel/sshnpd_channel.dart';
import 'package:noports_core/src/sshnp/util/srvd_channel/srvd_channel.dart';
import 'package:noports_core/sshnp.dart';
import 'package:uuid/uuid.dart';

// If you've never seen an abstract implementation before, here it is :P
@protected
abstract class SshnpCore
    with
        AsyncInitialization,
        AsyncDisposal,
        AtClientBindings,
        SshnpKeyHandler,
        ApkamSigning
    implements Sshnp {
  // * AtClientBindings members
  /// The logger for this class
  @override
  final AtSignLogger logger = AtSignLogger('Sshnp');

  /// The [AtClient] to use for this instance
  @override
  final AtClient atClient;

  // * Main Parameters

  /// The parameters supplied for this instance
  @override
  final SshnpParams params;

  /// The session ID for this instance (UUID v4)
  final String sessionId;

  /// The namespace for this instance ('[params.device].sshnp')
  final String namespace;

  // * Volatile State
  /// The local port to use for the initial tunnel's sshd forwarding
  /// If this is 0, then a spare port will be found and set
  int localPort;

  /// The remote username to use for the ssh session
  String? remoteUsername;

  /// The username to use for the initial ssh tunnel session
  String? tunnelUsername;

  // * Communication Channels

  /// The channel to communicate with the srvd (host)
  @protected
  SrvdChannel get srvdChannel;

  /// The channel to communicate with the sshnpd (daemon)
  @protected
  SshnpdChannel get sshnpdChannel;

  /// Signs this session's ssh_request, naming the relay and the port it
  /// assigned the daemon, and sends it to the daemon.
  @visibleForTesting
  @protected
  Future<void> sendSshRequestToSshnpd() async {
    final sessionRequest = SshnpSessionRequest(
      direct: true,
      sessionId: sessionId,
      host: srvdChannel.rvdHost,
      port: srvdChannel.daemonPort,
      authenticateToRvd: params.authenticateDeviceToRvd,
      relayAuthMode: srvdChannel.daemonRelayAuthMode(
        daemonSupportsEscr: sshnpdChannel.daemonSupportsRelayAuthEscr,
      ),
      relayAuthAesKey: srvdChannel.relayAuthAesKey,
      clientNonce: srvdChannel.clientNonce,
      rvdNonce: srvdChannel.rvdNonce,
      encryptRvdTraffic: params.encryptRvdTraffic,
      clientEphemeralPK: params.sessionKP.atPublicKey.publicKey,
      clientEphemeralPKType: params.sessionKPType.name,
      twinKeys: sshnpdChannel.twinKeys,
      relayAtsign: srvdChannel.supportsEventLogging
          ? params.srvdAtSign.toAtsign()
          : null,
    );
    final notifyPayload = await signAndWrapRequest(
      atClient,
      this,
      sessionRequest.toJson(),
    );
    logger.info(
      'Sending ssh_request for session $sessionId to ${params.sshnpdAtSign}',
    );

    final routing = await daemonSendRouting(
      atClient,
      daemonAtSign: params.sshnpdAtSign,
      device: params.device,
    );
    final NotificationResult sent = await notify(
      AtKey()
        ..key = 'ssh_request'
        ..namespace = namespace
        ..sharedBy = params.clientAtSign
        ..sharedWith = params.sshnpdAtSign
        ..metadata = (Metadata()..ttl = 10000),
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
    );
    if (why != null) throw SshnpError(why);
  }

  final StreamController<String> _progressStreamController =
      StreamController<String>.broadcast();

  /// Yields a string every time something interesting happens with regards to
  /// progress towards establishing the ssh connection.
  @override
  Stream<String>? get progressStream => _progressStreamController.stream;

  /// Yields every log message that is written to [stderr]
  @override
  final Stream<String>? logStream;

  /// Subclasses should use this method to generate progress messages
  sendProgress(String message) {
    _progressStreamController.add(message);
  }

  /// the uri (e.g. public:foo.bar.baz@atsign) of this enrollment's public
  /// signing key
  @override
  String get publicSigningKeyUri;

  SshnpCore({required this.atClient, required this.params, this.logStream})
    : sessionId = Uuid().v4(),
      namespace = '${params.device}.${DefaultArgs.namespace}',
      localPort = params.localPort {
    logger.level = params.verbose ? 'info' : 'shout';

    /// Set the namespace to the device's namespace
    AtClientPreference preference =
        atClient.getPreferences() ?? AtClientPreference();
    preference.namespace = namespace;
    atClient.setPreferences(preference);
  }

  @override
  @mustCallSuper
  Future<void> initialize() async {
    if (!isSafeToInitialize) return;

    logger.info('Initializing SshnpCore');

    try {
      await loadEnvelopeSigningKey(atClient);
    } catch (e) {
      logger.warning('Could not load the envelope signing key: $e');
    }

    /// Start the sshnpd payload handler
    await sshnpdChannel.callInitialization();

    List<DaemonFeature> requiredFeatures = [];
    if (params.authenticateDeviceToRvd) {
      requiredFeatures.add(DaemonFeature.srAuth);
    }
    if (params.encryptRvdTraffic) {
      requiredFeatures.add(DaemonFeature.srE2ee);
    }
    if (params.sendSshPublicKey) {
      requiredFeatures.add(DaemonFeature.acceptsPublicKeys);
    }
    // NOTE: not DaemonFeature.supportsRamEscr: a daemon that cannot do ESCR
    // uses legacy on its own side
    sendProgress('Sending daemon feature check request');

    Future<List<(DaemonFeature feature, bool supported, String reason)>>
    featureCheckFuture = sshnpdChannel.featureCheck(
      requiredFeatures,
      timeout: params.daemonPingTimeout,
    );
    // NOTE: it can fail before the first await below reaches it, or never be
    // awaited when an earlier step throws, so its error must not go
    // unhandled; the awaits below still see it.
    featureCheckFuture.ignore();
    final Future<DaemonRelayAuthSupport?> knownFuture =
        sshnpdChannel.knownRelayAuthSupport();

    /// Set the remote username to use for the ssh session
    sendProgress('Resolving remote username for user session');
    remoteUsername = await sshnpdChannel.resolveRemoteUsername();

    /// Set the username to use for the initial ssh tunnel
    sendProgress('Resolving remote username for tunnel session');
    tunnelUsername = await sshnpdChannel.resolveTunnelUsername(
      remoteUsername: remoteUsername,
    );

    /// Shares the public key if required
    if (params.sendSshPublicKey) {
      sendProgress('Sharing ssh public key');
    }
    await sshnpdChannel.sharePublicKeyIfRequired(identityKeyPair);

    final DaemonRelayAuthSupport? known = await knownFuture;
    if (known == null) {
      sendProgress('Waiting for daemon feature check response');
      await featureCheckFuture;
    } else {
      await sshnpdChannel.pingSent;
    }
    srvdChannel.daemonRelayAuthSupport =
        known ?? sshnpdChannel.liveRelayAuthSupport;

    /// Retrieve the srvd host and port pair
    sendProgress('Fetching host and port from srvd');
    await srvdChannel.callInitialization();
    sendProgress('Received host and port from srvd');

    if (known != null) {
      sendProgress('Waiting for daemon feature check response');
    }
    List<(DaemonFeature, bool, String)> features = await featureCheckFuture;
    sendProgress('Received daemon feature check response');

    final bool recordCurrent = await sshnpdChannel.refreshPingRecord();

    await Future.delayed(Duration(milliseconds: 1));
    for (final (DaemonFeature _, bool supported, String reason) in features) {
      if (!supported) throw SshnpError(reason);
    }
    sendProgress('Required daemon features are supported');

    srvdChannel.failIfDaemonContradictsRequest(
      sshnpdChannel.liveRelayAuthSupport,
      recordCurrent: recordCurrent,
    );

    if (SrvdChannel.escrRequestedButUnreconcilable(
      explicitEscr: params.relayAuthModeExplicit &&
          params.relayAuthMode == RelayAuthMode.escr,
      only443: params.only443,
      authenticateDeviceToRvd: params.authenticateDeviceToRvd,
      autoDetect: srvdChannel.autoDetectsRelayAuth,
      daemonSupportsEscr: sshnpdChannel.daemonSupportsRelayAuthEscr,
    )) {
      throw SshnpError(
        'This session requires ESCR relay auth on the device daemon (either'
        ' --only-port 443, or --relay-auth-mode escr through a relay that does'
        ' not auto-detect), but the daemon does not support ESCR. Upgrade the'
        ' daemon, or retry without --only-port 443 / --relay-auth-mode escr.',
      );
    }

    await srvdChannel.sendDefinitiveAuthModes(
      daemonSupportsEscr: sshnpdChannel.daemonSupportsRelayAuthEscr,
    );
  }

  @override
  Future<void> dispose() async {
    completeDisposal();
  }

  @override
  Future<SshnpDeviceList> listDevices({
    Duration waitDuration = Sshnp.defaultListDevicesWaitTime,
  }) => sshnpdChannel.listDevices(waitDuration: waitDuration);
}
