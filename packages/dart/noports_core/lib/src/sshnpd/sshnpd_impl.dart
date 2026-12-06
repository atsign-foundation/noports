import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_chops/at_chops.dart';
import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/at_client_mixins.dart';
import 'package:noports_core/events.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:file/local.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/at_ssh_key_util/authorized_public_key.dart';
import 'package:noports_core/src/common/features.dart';
import 'package:noports_core/src/common/handle_server_events.dart';
import 'package:noports_core/src/common/openssh_binary_path.dart';
import 'package:noports_core/src/common/relay_latency_checker.dart';
import 'package:noports_core/src/common/session_crypto.dart';
import 'package:noports_core/src/events/noports_event_types.dart';
import 'package:noports_core/src/srv/relay_authenticators.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:noports_core/src/common/enrollment_signature.dart'
    show ApskSignatureException, verifyEnrollmentSignature;
import 'package:noports_core/src/common/public_lookup.dart';
import 'package:noports_core/src/srv/srv.dart';
import 'package:noports_core/src/srv/srv_impl.dart' show SrvImplExec;
import 'package:noports_core/src/sshnp/impl/notification_request_message.dart';
import 'package:noports_core/src/sshnp/models/sshnp_result.dart'
    show SshnpError;
import 'package:noports_core/srvd.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_core/src/version.dart';
import 'package:socket_connector/socket_connector.dart';
import 'package:uuid/uuid.dart';

@protected
class SshnpdImpl
    with AtClientBindings, ApkamSigning, AtEventLogger
    implements Sshnpd {
  @override
  final AtSignLogger logger = AtSignLogger(' sshnpd ');

  @override
  late AtClient atClient;

  @override
  final String username;

  @override
  final String homeDirectory;

  @override
  final String device;

  @override
  Atsign get deviceAtsign => atClient.getCurrentAtSign()!.toAtsign();

  @override
  final List<String> managerAtsigns;

  @override
  final Atsign? policyManagerAtsign;

  @override
  final SupportedSshClient sshClient;

  @override
  final bool makeDeviceInfoVisible;

  @override
  final bool addSshPublicKeys;

  final String localSshdHost = "localhost";

  @override
  final int localSshdPort;

  @override
  final String sshPublicKeyPermissions;

  @override
  final String ephemeralPermissions;

  @override
  final SupportedSshAlgorithm sshAlgorithm;

  @override
  final String deviceGroup;

  @override
  @visibleForTesting
  bool initialized = false;

  /// The version of whatever program is using this library.
  @override
  final String version;

  @override
  final Future<void> Function(AtNotification)? notifPreProcessor;

  @override
  late final bool inline;

  @override
  late final bool strict;

  @override
  final Duration clientKeyCheckInterval;

  @override
  final bool requireEnrollmentSignature;

  /// How this daemon looks up the `_apsk` records clients sign requests with.
  final PublicLookup publicLookup;

  final Map<String, _ClientSession> _clientSessions = {};
  final Set<String> _keysBeingChecked = {};

  /// State variables used by [clientRequestNotificationHandler]
  String _privateKey = '';

  static const String commandToSend = 'sshd';

  static const Set<String> _requestTypes = {
    'privatekey',
    'sshpublickey',
    'sshd',
    'ping',
    'ssh_request',
    'npt_request',
    'relay_latency_request',
  };

  /// Decides whether a client that is not a manager may connect. A test seam:
  /// when none is given and there is a [policyManagerAtsign], [run] builds one
  /// that asks that policy service.
  AuthChecker? authChecker;

  /// Whether this daemon takes a session lock named for its device and
  /// learns its own grants in [init]: false only for a device name
  /// [reservedDeviceNameRule] refuses.
  late final bool deviceNamed = reservedDeviceNameRule(device) == null;

  /// Whether this daemon names its report, policy asks, events, events config
  /// and relay logging config for its device: only when [deviceNamed] and the
  /// grants [init] learns show its enrollment narrow; false until then.
  bool get narrow => _narrow;
  bool _narrow = false;

  /// Whether this daemon takes the session lock every device shares: false
  /// only for a [deviceNamed] daemon whose grants, learnt by [init], do not
  /// let it write that lock.
  bool _takesSharedLock = true;

  late final Map<String, dynamic> pingResponse;

  final List<String> permitOpen;

  @override
  AtEventConfig? elc;

  bool _loggedElcMiss = false;

  final List<Timer> _timers = [];

  /// How often this daemon shares its device info with its managers again.
  /// Only a test changes it.
  @visibleForTesting
  Duration deviceInfoInterval = const Duration(hours: 1);

  /// Called with `direct ssh` or `reverse ssh` before this daemon starts that
  /// session for a request; a throw stops it starting. Only a test sets it.
  @visibleForTesting
  void Function(String session)? beforeSshSession;

  final List<StreamSubscription> _subscriptions = [];

  final Map<String, ({Timer timer, Future<void> Function() deauthorize})>
  _pendingDeauthorizations = {};

  final Set<Future<void>> _deauthorizing = {};

  bool _stopped = false;

  void _addTimer(Timer timer) =>
      _stopped ? timer.cancel() : _timers.add(timer);

  void _addSubscription(StreamSubscription subscription) => _stopped
      ? unawaited(subscription.cancel())
      : _subscriptions.add(subscription);

  void _trackDeauthorization(Future<void> deauthorization) {
    late final Future<void> tracked;
    tracked = deauthorization
        .catchError(
          (e) => logger.warning('Failed to remove an ephemeral key: $e'),
        )
        .whenComplete(() => _deauthorizing.remove(tracked));
    _deauthorizing.add(tracked);
  }

  SshnpdImpl({
    // final fields
    required this.atClient,
    required this.username,
    required this.homeDirectory,
    required this.device,
    required this.managerAtsigns,
    this.policyManagerAtsign,
    required this.sshClient,
    this.makeDeviceInfoVisible = false,
    this.addSshPublicKeys = false,
    this.localSshdPort = DefaultSshnpdArgs.localSshdPort,
    String sshPublicKeyPermissions = DefaultSshnpdArgs.sshPublicKeyPermissions,
    required this.ephemeralPermissions,
    required this.sshAlgorithm,
    required this.deviceGroup,
    required this.version,
    required this.permitOpen,
    this.authChecker,
    bool? inline,
    this.notifPreProcessor,
    required this.strict,
    required this.clientKeyCheckInterval,
    required this.requireEnrollmentSignature,
    PublicLookup? publicLookup,
  }) : publicLookup = publicLookup ?? DirectPublicLookup(atClient),
       sshPublicKeyPermissions = _permissionsLeavingOutFrom(
         sshPublicKeyPermissions,
       ) {
    this.inline = inline ?? Platform.environment['SRV_INLINE'] == 'true';
    if (invalidDeviceName(device)) {
      throw ArgumentError(invalidDeviceNameMsg);
    }
    logger.hierarchicalLoggingEnabled = true;

    if (sshKeyPermissionsLeavingOutFrom(sshPublicKeyPermissions).fromLeftOut) {
      logger.warning(sshKeyPermissionsFromLeftOutMsg);
    }

    if (addSshPublicKeys) {
      logger.info(
        "Starting sshnpd with addSshPublicKeys on, using permissions: "
        "'${this.sshPublicKeyPermissions}'",
      );
    }

    pingResponse = {
      'devicename': device,
      'deviceGroupName': deviceGroup,
      'version': version,
      'corePackageVersion': packageVersion,
      'supportedFeatures': {
        DaemonFeature.srAuth.name: true,
        DaemonFeature.srE2ee.name: true,
        DaemonFeature.acceptsPublicKeys.name: addSshPublicKeys,
        DaemonFeature.supportsPortChoice.name: true,
        DaemonFeature.adjustableTimeout.name: true,
        DaemonFeature.controlChannelHeartbeats.name: true,
        DaemonFeature.supportsRamEscr.name: true,
        DaemonFeature.twinKeys.name: true,
      },
      'authModes': RelayAuthMode.values.map((c) => c.name).toList(),
      'allowedServices': permitOpen,
      'npCpVersion': DaemonFeature.latestVersion.toString(),
      'publicSigningKeyUri': publicSigningKeyUri,
    };
  }

  static String _permissionsLeavingOutFrom(String permissions) {
    if (RegExp(r'[\r\n]').hasMatch(permissions)) {
      throw ArgumentError(invalidSshKeyPermissionsMsg);
    }
    return sshKeyPermissionsLeavingOutFrom(permissions).permissions;
  }

  static Future<Sshnpd> fromCommandLineArgs(
    List<String> args, {
    AtClient? atClient,
    FutureOr<AtClient> Function(SshnpdParams)? atClientGenerator,
    void Function(Object, StackTrace)? usageCallback,
    void Function()? helpCallback,
    void Function()? versionCallback,
    Future<void> Function()? doctorCallback,
    required String version,
    Future<void> Function(AtNotification)? notifPreProcessor,
  }) async {
    try {
      SshnpdParams p;
      try {
        p = await SshnpdParams.fromArgs(
          args,
          helpCallback: helpCallback,
          versionCallback: versionCallback,
          doctorCallback: doctorCallback,
        );
      } on FormatException catch (e) {
        throw ArgumentError(e.message);
      }

      // Check atKeyFile selected exists
      if (!await File(p.atKeysFilePath).exists()) {
        throw ArgumentError('Unable to find .atKeys file: ${p.atKeysFilePath}');
      }

      AtSignLogger.root_level = 'SEVERE';
      if (p.debug) {
        AtSignLogger.root_level = 'FINEST';
      } else if (p.verbose) {
        AtSignLogger.root_level = 'INFO';
      }

      if (atClient == null && atClientGenerator == null) {
        throw StateError('atClient and atClientGenerator are both null');
      }

      atClient ??= await atClientGenerator!(p);

      var sshnpd = SshnpdImpl(
        atClient: atClient,
        username: p.username,
        homeDirectory: p.homeDirectory,
        device: p.device,
        managerAtsigns: p.managerAtsigns,
        policyManagerAtsign: p.policyManagerAtsign?.toAtsign(),
        sshClient: p.sshClient,
        makeDeviceInfoVisible: p.makeDeviceInfoVisible,
        addSshPublicKeys: p.addSshPublicKeys,
        localSshdPort: p.localSshdPort,
        sshPublicKeyPermissions: p.sshPublicKeyPermissions,
        ephemeralPermissions: p.ephemeralPermissions,
        sshAlgorithm: p.sshAlgorithm,
        deviceGroup: p.deviceGroup,
        version: version,
        permitOpen: p.permitOpen.split(',').map((e) => e.trim()).toList(),
        strict: p.strict,
        clientKeyCheckInterval: Duration(seconds: p.clientKeyCheckSecs),
        requireEnrollmentSignature: p.requireEnrollmentSignature,
        notifPreProcessor: notifPreProcessor,
      );

      if (p.debug) {
        sshnpd.logger.logger.level = Level.FINEST;
      } else if (p.verbose) {
        sshnpd.logger.logger.level = Level.INFO;
      }

      if (p.clearCachedPKs) {
        sshnpd.logger.shout('Clearing cached public keys');
        sshnpd.logger.shout(
          'Note: locally cached public keys are no longer'
          ' used by sshnpd',
        );
        await clearLocallyCachedPKs(
          logger: sshnpd.logger,
          fs: LocalFileSystem(),
          atClient: sshnpd.atClient,
        );
      }
      return sshnpd;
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

    if (deviceNamed) await _learnGrants();
    await completePostQuantumStartUp(
      atClient,
      program: 'daemon',
      publishes: postQuantumNamespaces,
    );
    final String? warning = _deviceKeyWarning;
    if (warning != null) logger.shout(warning);

    await publishPublicSigningKey();
    await _loadEnvelopeSigningKey();

    initialized = true;
  }

  /// The namespaces this daemon publishes the post-quantum keys its peers
  /// seal to: its device's, and `sshnp` as well unless it is [narrow]; `sshnp`
  /// alone when it is not [deviceNamed].
  List<String> get postQuantumNamespaces => [
        if (deviceNamed) '$device.${DefaultArgs.namespace}',
        if (!narrow) DefaultArgs.namespace,
      ];

  /// What [init] warns when this daemon's posture configures post-quantum
  /// providers but it is not [deviceNamed], so it publishes no key at
  /// [deviceKeyNamespace], the only one clients seal to; null otherwise.
  String? get _deviceKeyWarning {
    final String? rule = reservedDeviceNameRule(device);
    if (rule == null) return null;
    if (atClient.getPreferences()?.posture.configuresPqProviders != true) {
      return null;
    }
    const String flag = PostQuantumOptions.allowLegacyEncryptionOption;
    return 'This daemon\'s device name "$device" cannot name a post-quantum'
        ' key ($rule), so v6 clients reach it only when they and this daemon'
        ' run with --$flag; re-enrol it under another device name; see the v6'
        ' upgrade guide';
  }

  /// Sets [narrow] and whether this daemon takes the session lock every
  /// device shares from its own grants; throws when they cannot be learnt.
  Future<void> _learnGrants() async {
    final grants = await learnOwnGrants(atClient, program: 'daemon');
    bool writes(String key) => writesAll(
          grants.namespaces,
          [key],
          atSign: deviceAtsign,
        );
    _narrow = writes(_askKey('$device.${DefaultArgs.namespace}')) &&
        !writes(_askKey(DefaultArgs.namespace));
    _takesSharedLock = writes(_sharedLockKey);
    final String holding = grants.isPrimary
        ? 'it runs on its Atsign\'s primary keys'
        : 'its enrollment holds ${grants.namespaces}';
    final String names = _narrow
        ? 'Naming keys for device $device'
        : 'Using the key names every device shares';
    final String locks = _takesSharedLock
        ? 'taking the session lock for device $device, then the one every'
            ' device shares'
        : 'taking the session lock for device $device alone';
    logger.info('$names; $locks: $holding');
  }

  static String _askKey(String namespace) =>
      'request.1.auth_checks.__rpcs.$namespace';

  static const String _sharedLockKey =
      '1.session_mutexes.${DefaultArgs.namespace}';

  Future<void> _loadEnvelopeSigningKey() async {
    try {
      await loadEnvelopeSigningKey(atClient);
    } catch (e) {
      logger.warning('Could not load the envelope signing key: $e');
    }
  }

  @override
  Future<void> run() async {
    if (!initialized) {
      throw StateError('Cannot run() - not initialized');
    }

    if (policyManagerAtsign != null) {
      authChecker ??= _NPAAuthChecker(this);
    }

    await _shareUsername();

    logger.info('Starting heartbeat');
    startHeartbeats();

    if (clientKeyCheckInterval > Duration.zero) {
      _addTimer(
        Timer.periodic(
          clientKeyCheckInterval,
          (_) => unawaited(checkClientKeys()),
        ),
      );
    }

    _addSubscription(handlePublicKeyChangedEvent(atClient, deviceAtsign));

    String regex = '(^$device|\\.$device)\\.${DefaultArgs.namespace}@';
    logger.info('Subscribing to $regex');
    _addSubscription(
      atClient.notificationService
          .subscribe(regex: regex, shouldDecrypt: true)
          .listen(
            clientRequestNotificationHandler,
            onError: (e) => logger.severe('Notification Failed:$e'),
            onDone: () => logger.info('Notification listener stopped'),
          ),
    );

    // Refresh the device entry now, and every hour, sharing the username
    // again with each manager it was not sent to
    await _refreshDeviceEntry();
    if (makeDeviceInfoVisible) {
      _addTimer(
        Timer.periodic(deviceInfoInterval, (_) async {
          await _refreshDeviceEntry();
          if (_usernameNotSent.isNotEmpty) {
            await _shareUsername([..._usernameNotSent]);
          }
        }),
      );
    }

    await subscribeToPolicyUpdates();

    await _policyCycle();
    _addTimer(
      Timer.periodic(
        DefaultSshnpdArgs.policyHeartbeatFrequency,
        (_) async => await _policyCycle(),
      ),
    );

    logger.info('Daemon is running');
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    publicLookup.close();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    for (final pending in [..._pendingDeauthorizations.values]) {
      pending.timer.cancel();
      _trackDeauthorization(pending.deauthorize());
    }
    await Future.wait([..._deauthorizing]);
  }

  /// Removes [sessionId]'s ephemeral key from `authorized_keys` after [delay],
  /// or straight away once [stop] has been called.
  @visibleForTesting
  void deauthorizeAfter(
    Duration delay,
    String sessionId,
    LocalSshKeyUtil keyUtil,
  ) {
    Future<void> deauthorize() async {
      if (_pendingDeauthorizations.remove(sessionId) != null) {
        await keyUtil.deauthorizePublicKey(sessionId);
      }
    }

    _pendingDeauthorizations[sessionId] = (
      timer: Timer(
        _stopped ? Duration.zero : delay,
        () => _trackDeauthorization(deauthorize()),
      ),
      deauthorize: deauthorize,
    );
  }

  /// 1. Periodically send a 'noop' on the main atLookUp connection, so that
  /// the connection is kept alive in normal conditions.
  /// 2. Listen for notification listener currentState changes and log a
  /// message when it changes
  void startHeartbeats() {
    // 1. keep-alive on the main atLookUp connection
    _addTimer(
      Timer.periodic(Duration(seconds: 90), (timer) async {
        try {
          await atClient.getRemoteSecondary()?.atLookUp.executeCommand(
            'noop:0\n',
            auth: true,
          );
        } catch (_) {}
      }),
    );

    // 2. Log a message when notification listener state changes
    NotificationListenerState? lastState;
    _addSubscription(
      atClient.notificationService.currentListenerStateStream.listen((nls) {
        if (nls != lastState) {
          logger.shout('Notification listener state changed to $nls');
          lastState = nls;
        }
      }),
    );
  }

  /// Notification handler for requests from clients
  Future<void> clientRequestNotificationHandler(
    AtNotification notification,
  ) async {
    try {
      try {
        if (notifPreProcessor != null) {
          await notifPreProcessor!(notification);
        }
      } catch (e) {
        logger.shout(
          'Notification pre-processing failed with $e'
          ' for ${notification.key} from ${notification.from}',
        );
        return;
      }

      String messageType = notification.key
          .replaceAll('${notification.to}:', '')
          .replaceAll(
            '.$device.${DefaultArgs.namespace}${notification.from}',
            '',
          )
          // convert to lower case as the latest AtClient converts notification
          // keys to lower case when received
          .toLowerCase();

      // NOTE: only a type the switch below handles names a request.
      if (!_requestTypes.contains(messageType)) {
        if (_isOwnTraffic(notification, messageType)) {
          logger.finer(
            'Leaving $messageType from ${notification.from} to the listener'
            ' it is for',
          );
          return;
        }
        logger.warning(
          'Ignoring $messageType from ${notification.from},'
          ' which names no request this daemon handles',
        );
        return;
      }

      if (notification.receivedUnder == legacyCryptoProviderId &&
          refusesLegacyAnswers(atClient)) {
        _warnLegacyRequestDropped(notification, messageType);
        return;
      }
      if (!answersUnder(atClient, notification)) {
        _warnUnknownEncryption(notification, messageType);
        return;
      }

      NPAAuthCheckResponse auth = await authCheck(notification);
      if (!auth.authorized) {
        // TODO IF $someConditions apply then send a 'nice' error
        // TODO message notification back to the requester
        logger.shout(
          'Ignoring $messageType from ${notification.from},'
          ' which is not authorized: ${auth.message}',
        );

        return;
      }

      // For session-based requests, try to acquire mutex before processing
      if (['ssh_request', 'npt_request', 'sshd'].contains(messageType)) {
        if (!hasValidSessionId(notification, messageType)) {
          logger.warning(
            'Refusing $messageType request ${notification.id}'
            ' from ${notification.from}: its sessionId is missing or not a UUID',
          );
          return;
        }
        bool mutexAcquired = await tryAcquireSessionMutex(
          notification,
          messageType,
        );
        if (!mutexAcquired) {
          return;
        }
      }

      switch (messageType) {
        case 'privatekey':
          logger.info(
            'Private Key received from ${notification.from} notification id : ${notification.id}',
          );
          _privateKey = notification.value!;
          break;

        case 'sshpublickey':
          await _handlePublicKeyNotification(notification);
          break;

        case 'sshd':
          logger.info(
            'LEGACY $messageType request received from ${notification.from}',
          );
          _handleLegacySshRequestNotification(notification, auth);
          break;

        case 'ping':
          logger.info('$messageType received from ${notification.from}');
          _handlePingNotification(notification);
          break;

        case 'ssh_request':
          logger.info('$messageType received from ${notification.from}');
          _handleSshRequestNotification(notification, auth);
          break;

        case 'npt_request':
          logger.info('$messageType received from ${notification.from}');
          _handleNptRequestNotification(notification, auth);
          break;

        case 'relay_latency_request':
          logger.info('$messageType received from ${notification.from}');
          await _handleRelayLatencyCheckRequest(notification);
          break;
      }
    } catch (e, st) {
      logger.shout(
        'Unexpected exception handling client request notification'
        ' ${notification.key} from ${notification.from}',
      );
      logger.shout('Stack Trace:\n$st');
    }
  }

  /// When this daemon has said it dropped a legacy request from each sender.
  @visibleForTesting
  LegacyRequestWarnings legacyRequestWarnings = LegacyRequestWarnings();

  void _warnLegacyRequestDropped(
    AtNotification notification,
    String messageType,
  ) {
    final Atsign? from = canonicalAtsign(notification.from);
    if (from == null || !legacyRequestWarnings.shouldWarn(from)) return;
    logger.shout(
      'Not answering $messageType from $from, which was sent with the'
      ' encryption earlier releases use; this daemon answers it only when'
      ' started with --${PostQuantumOptions.allowLegacyEncryptionOption}',
    );
  }

  /// When this daemon has said it dropped a request naming an encryption it
  /// does not have, from each sender.
  @visibleForTesting
  LegacyRequestWarnings unknownEncryptionWarnings = LegacyRequestWarnings();

  void _warnUnknownEncryption(AtNotification notification, String messageType) {
    final Atsign? from = canonicalAtsign(notification.from);
    if (from == null || !unknownEncryptionWarnings.shouldWarn(from)) return;
    logger.shout(
      'Not answering $messageType from $from, which named an encryption this'
      ' daemon does not have ("${shownEncryption(notification)}")',
    );
  }

  /// Whether [messageType] from [notification]'s sender is traffic this
  /// daemon's device-named keys bring to its request subscription: its policy
  /// service's answers and events config share, or events it sends itself.
  bool _isOwnTraffic(AtNotification notification, String messageType) {
    final Atsign? from = canonicalAtsign(notification.from);
    if (from == null) return false;
    if (from == policyManagerAtsign &&
        (messageType.endsWith('.auth_checks.__rpcs') ||
            messageType == 'config.events.logging')) {
      return true;
    }
    return from == deviceAtsign && messageType.endsWith('.events.logging');
  }

  Future<void> _logEvent(Map<String, dynamic> event) async {
    if (elc != null) {
      await logEvent(
        narrow
            ? AtEventConfig(
                atSign: elc!.atSign,
                topic: deviceEventTopic(elc!.topic, device),
                ttln: elc!.ttln,
              )
            : elc!,
        event,
      );
    }
  }

  /// Whether [notification]'s sender may use this daemon: a manager without
  /// asking, otherwise the policy service's answer, denied when it cannot be
  /// asked or does not answer within 10 seconds.
  Future<NPAAuthCheckResponse> authCheck(AtNotification notification) async {
    const authTimeoutSeconds = 10;
    String clientAtsign = notification.from;

    if (managerAtsigns.contains(clientAtsign)) {
      return NPAAuthCheckResponse(
        authorized: true,
        message:
            'Approved without policy check;'
            ' client atSign $clientAtsign is a manager of this daemon',
        permitOpen: ['*:*'],
      );
    }

    if (authChecker == null) {
      return _denied('$clientAtsign is not in --managers list');
    }

    logger.info(
      'Asking $policyManagerAtsign'
      ' whether $clientAtsign may connect to this daemon',
    );
    try {
      return await authChecker!
          .mayConnect(clientAtsign: clientAtsign)
          .timeout(
            const Duration(seconds: authTimeoutSeconds),
            onTimeout: () => _denied(
              'Timed out waiting for authorizer response$_noAnswerUnder',
            ),
          );
    } on Exception catch (e) {
      return _denied('Could not ask the authorizer: $e');
    }
  }

  static NPAAuthCheckResponse _denied(String message) =>
      NPAAuthCheckResponse(authorized: false, message: message, permitOpen: []);

  /// Where the policy check this daemon builds itself asks, for a refusal
  /// with no answer; empty for any other [AuthChecker].
  String get _noAnswerUnder => switch (authChecker) {
    _NPAAuthChecker(:final under) =>
      ': no answer came from $policyManagerAtsign under $under',
    _ => '',
  };

  /// Attempts to acquire a session-based mutex for load balancing between multiple sshnpd instances.
  /// A [deviceNamed] daemon takes the lock named for its device, then, when
  /// the grants [init] learnt let it write it, the lock named for no device,
  /// which an instance that names no lock for its device also takes; any
  /// other daemon takes only the second.
  /// Returns true if every lock was acquired (this instance should handle the request),
  /// false if another instance already holds one (this instance should ignore the request)
  /// or the atServer refused the first lock as unauthorized,
  /// and true when any later lock could not be taken for another reason.
  @visibleForTesting
  Future<bool> tryAcquireSessionMutex(
    AtNotification notification,
    String notificationKey,
  ) async {
    // Extract session ID from the notification payload
    String? sessionId = await extractSessionId(notification, notificationKey);
    if (sessionId == null) {
      logger.warning(
        'Could not extract session ID from $notificationKey notification, proceeding without mutex',
      );
      return true; // Proceed without mutex for backward compatibility
    }

    final String atSign = atClient.getCurrentAtSign()!;
    final List<AtKey> mutexKeys = [
      if (deviceNamed)
        AtKey.fromString(
          '$sessionId.session_mutexes.$device.${DefaultArgs.namespace}$atSign',
        ),
      if (_takesSharedLock)
        AtKey.fromString(
          '$sessionId.session_mutexes.${DefaultArgs.namespace}$atSign',
        ),
    ];
    final List<AtKey> held = [];
    for (int i = 0; i < mutexKeys.length; i++) {
      final AtKey mutexKey = mutexKeys[i];
      final bool first = i == 0;
      try {
        final lease = await atClient.tryAcquireServerMutex(
          mutexKey,
          ttl: DefaultArgs.sessionMutexTtl,
        );
        if (lease == null) {
          logger.info(
            '🤷 Will not handle $notificationKey request from ${notification.from}'
            '; did not acquire session mutex $mutexKey (another sshnpd instance will handle this)',
          );
          return false;
        }
        held.add(mutexKey);
      } catch (err) {
        if (first && err is UnAuthorizedException) {
          logger.shout(
            'Will not handle $notificationKey request from ${notification.from}'
            '; the atServer refused its session mutex $mutexKey as'
            ' unauthorized: $err',
          );
          return false;
        }
        logger.warning(
          'Will handle $notificationKey request from ${notification.from}'
          ' without session mutex $mutexKey, which could not be taken: $err',
        );
      }
    }
    final String locks = held.isEmpty
        ? ' without a session mutex'
        : '; acquired mutex ${held.join(' and ')}';
    logger.info(
      '😎 Will handle $notificationKey request from ${notification.from}'
      '$locks',
    );
    return true;
  }

  /// Returns false if session request [notification], of type [messageType],
  /// lacks a client-supplied sessionId or carries one which is not a UUID. A
  /// legacy `sshd` request without one passes, since the daemon generates it.
  @visibleForTesting
  bool hasValidSessionId(AtNotification notification, String messageType) {
    try {
      switch (messageType) {
        case 'ssh_request':
        case 'npt_request':
          final envelope = jsonDecode(notification.value!);
          return isValidSessionId(envelope['payload']['sessionId']);
        case 'sshd':
          List<String> sshList = notification.value!.split(' ');
          return sshList.length < 5 || isValidSessionId(sshList[4]);
        default:
          return true;
      }
    } catch (_) {
      return false;
    }
  }

  /// Extracts the session ID from notification payloads for mutex purposes
  @visibleForTesting
  Future<String?> extractSessionId(
    AtNotification notification,
    String notificationKey,
  ) async {
    try {
      if (notificationKey == 'ssh_request' ||
          notificationKey == 'npt_request') {
        // Parse the JSON payload to extract session ID
        final envelope = jsonDecode(notification.value!);
        final Map<String, dynamic> params = envelope['payload'];
        return params['sessionId'] as String?;
      } else if (notificationKey == 'sshd') {
        // Legacy format: notification value is `$remoteForwardPort $remotePort $username $remoteHost $sessionId`
        List<String> sshList = notification.value!.split(' ');
        if (sshList.length >= 5) {
          // sshnp >=2.0.0 clients send sessionId as the 5th parameter
          return sshList[4];
        } else {
          // sshnp <2.0.0 clients do not send sessionId - generate one based on notification ID
          // This ensures the same sessionId is generated consistently for the same notification
          return 'legacy_${notification.id}';
        }
      }
      return null;
    } catch (e) {
      logger.warning('Failed to extract session ID from notification: $e');
      return null;
    }
  }

  void _handlePingNotification(AtNotification notification) {
    logger.info(
      'ping received from ${notification.from} notification id : ${notification.id}',
    );

    var atKey = AtKey()
      ..key = 'heartbeat.$device'
      ..sharedBy = deviceAtsign
      ..sharedWith = notification.from
      ..namespace = DefaultArgs.namespace
      ..metadata = (Metadata()
        ..isPublic = false
        ..isEncrypted = true
        ..ttl =
            10000 // allow only ten seconds before this record expires
        ..namespaceAware = true);

    /// send a heartbeat back
    unawaited(
      _notify(
        answering: notification,
        atKey: atKey,
        value: jsonEncode(pingResponse),
      ),
    );
  }

  Future<void> _handleRelayLatencyCheckRequest(
    AtNotification notification,
  ) async {
    if (notification.value == null) {
      logger.warning(
        'No srvd IPs provided in latency check request. Ignoring.',
      );
      return;
    }
    final Map<String, dynamic> rvServers;
    try {
      rvServers = jsonDecode(notification.value!) as Map<String, dynamic>;
    } catch (e) {
      logger.warning(
        'Malformed latency check request from ${notification.from}. Ignoring.',
      );
      logger.finer('Caught: $e');
      return;
    }
    final rvLatencyMap = await RelayLatencyChecker.measureLatencies(rvServers);
    logger.info('Latency per relay (ms): $rvLatencyMap');

    var atKey = AtKey()
      ..key = 'relay_latency_response.$device'
      ..sharedBy = deviceAtsign
      ..sharedWith = notification.from
      ..namespace = DefaultArgs.namespace
      ..metadata = (Metadata()
        ..isPublic = false
        ..isEncrypted = true
        ..namespaceAware = true);

    await _notify(
      answering: notification,
      atKey: atKey,
      value: jsonEncode(rvLatencyMap),
    );
  }

  Future<void> _handlePublicKeyNotification(AtNotification notification) async {
    if (!addSshPublicKeys) {
      logger.info(
        'Ignoring sshpublickey from ${notification.from} notification id : ${notification.id}',
      );
      return;
    }

    logger.info(
      'ssh Public Key received from ${notification.from} notification id : ${notification.id}',
    );
    final String value = notification.value ?? '';
    final AuthorizedPublicKey key;
    try {
      key = AuthorizedPublicKey.parse(value);
    } on FormatException catch (e) {
      logger.warning(
        'Refusing the sshpublickey from ${notification.from}, as ${e.message}:'
        ' "${oneLineForLog(value)}"',
      );
      return;
    }
    try {
      final PublicKeyAddition addition = await LocalSshKeyUtil(
        homeDirectory: homeDirectory,
      ).addPublicKey(key: key, permissions: sshPublicKeyPermissions);
      switch (addition) {
        case PublicKeyAddition.alreadyPresent:
          logger.info(
            'The ssh public key from ${notification.from} is already in'
            ' authorized_keys',
          );
        case PublicKeyAddition.alreadyPresentWithoutLoopback:
          logger.warning(
            'The ssh public key from ${notification.from} is already in'
            ' authorized_keys on a line without the loopback from= option,'
            ' which sshnpd leaves as it is',
          );
        case PublicKeyAddition.added when key.commentLeftOut:
          logger.info(
            'Added the ssh public key from ${notification.from} without its'
            ' comment, which held a character outside ASCII or was over'
            ' ${AuthorizedPublicKey.maxCommentLength} characters',
          );
        case PublicKeyAddition.added:
          logger.info('Added the ssh public key from ${notification.from}');
      }
    } catch (e) {
      logger.severe(
        "Error writing to"
        " $username's .ssh/authorized_keys file : $e",
      );
    }
  }

  String? sessionIdFromNotification(AtNotification notification) {
    try {
      Map envelope = jsonDecode(notification.value!);
      assertValidMapValue(envelope, 'signature', String);
      assertValidMapValue(envelope, 'hashingAlgo', String);
      assertValidMapValue(envelope, 'signingAlgo', String);

      return envelope['payload']?['sessionId'];
    } catch (_) {
      return null;
    }
  }

  void _handleNptRequestNotification(
    AtNotification notification,
    NPAAuthCheckResponse auth,
  ) async {
    Atsign requestingAtsign = notification.from.toAtsign();

    // Extract the NPT request payload.
    late final Map envelope;
    late final NptSessionRequest req;
    try {
      envelope = jsonDecode(notification.value!);
      assertValidMapValue(envelope, 'signature', String);
      assertValidMapValue(envelope, 'hashingAlgo', String);
      assertValidMapValue(envelope, 'signingAlgo', String);

      Map<String, dynamic> params = envelope['payload'];

      req = NptSessionRequest.fromJson(params);
    } catch (e) {
      logger.warning(
        'Failed to read the npt_request from ${notification.from}: $e',
      );
      return;
    }

    await _logEvent(
      SessionEvent.requested(
        sessionId: req.sessionId,
        clientAtsign: requestingAtsign,
        daemonAtsign: deviceAtsign,
        device: device,
        policyAtsign: policyManagerAtsign,
        relayAtsign: req.relayAtsign,
        host: req.requestedHost,
        port: req.requestedPort,
      ),
    );

    if (strict) {
      bool verified = await verifyRequestSignature(
        notification,
        requestingAtsign,
        req.sessionId,
        envelope,
      );
      if (!verified) {
        return;
      }
    }

    final (:refused, :signingKey) = await _clientSigningKey(
      notification,
      requestingAtsign,
      req.sessionId,
      envelope,
    );
    if (refused) return;

    String requested = '${req.requestedHost}:${req.requestedPort}';
    // Check if this *daemon* allows connections to the requested host / port
    if (!_permittedToOpen(permitOpen, req)) {
      await _logEvent(
        SessionEvent.denied(
          sessionId: req.sessionId,
          authInfo: NPAAuthCheckResponse(
            authorized: false,
            message: 'DAEMON denied request',
            permitOpen: permitOpen,
          ).toJson(),
        ),
      );

      // Notify noports client that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value:
            'Connection to $requested denied based on daemon --permit-open $permitOpen',
        sessionId: req.sessionId,
      );

      return;
    }

    // Check if this *client* is allowed connections to the requested host / port
    if (!_permittedToOpen(auth.permitOpen, req)) {
      await _logEvent(
        SessionEvent.denied(
          sessionId: req.sessionId,
          authInfo: NPAAuthCheckResponse(
            authorized: false,
            message: 'POLICY denied request',
            permitOpen: auth.permitOpen,
          ).toJson(),
        ),
      );

      // Notify noports client that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value:
            'Connection to $requested denied based on POLICY --permit-open ${auth.permitOpen}',
        sessionId: req.sessionId,
      );

      return;
    }

    await _logEvent(
      SessionEvent.approved(
        sessionId: req.sessionId,
        message: 'Connection approved',
        authInfo: auth.toJson(),
      ),
    );

    // Start our side of the tunnel
    try {
      await startNpt(
        request: notification,
        requestingAtsign: requestingAtsign,
        req: req,
        clientSigningKey: signingKey,
      );
    } catch (e) {
      logger.severe('startNpt failed with unexpected error : $e');
      // Notify sshnp that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value:
            'Failed to start up the daemon side of the relay socket tunnel : $e',
        sessionId: req.sessionId,
      );

      return;
    }

    if (req.relayAtsign != null && elc != null) {
      logger.info(
        'relayAtsign ${req.relayAtsign}'
        ' eventLoggingConfig $elc',
      );
      final keyForRelay = _relayLoggingKey(req.relayAtsign!, req.sessionId);
      logger.info('Sending session logging config to relay : $keyForRelay');
      await _sendLoggingConfig(keyForRelay, req.relayAtsign!);
    }
  }

  /// The key this daemon sends [relayAtsign] the logging config for session
  /// [sessionId] under: in [Srvd.sshnpNamespace], named for its device, when
  /// [narrow], whatever namespaces the relay serves.
  AtKey _relayLoggingKey(Atsign relayAtsign, String sessionId) => AtKey()
    // NOTE: the namespace is the name's last label, the one at_client seals
    // the record to the relay's key under.
    ..key = narrow
        ? 'logging.$sessionId.$device.sessions.relays'
        : 'logging.$sessionId.sessions'
    ..namespace = narrow ? DefaultArgs.namespace : Srvd.namespace
    ..sharedWith = relayAtsign
    ..sharedBy = deviceAtsign
    ..metadata = (Metadata()..namespaceAware = false);

  /// request can be a [NptSessionRequest] or [SshnpSessionRequest]
  bool _permittedToOpen(List<String> po, dynamic req) {
    if (req is NptSessionRequest) {
      String requested = '${req.requestedHost}:${req.requestedPort}';
      // Check if this daemon allows connections to the requested host / port
      return (po.contains(requested) ||
          po.contains('*:${req.requestedPort}') ||
          po.contains('${req.requestedHost}:*') ||
          po.contains('*:*'));
    }
    if (req is SshnpSessionRequest) {
      String requested = "$localSshdHost:$localSshdPort";
      return (po.contains(requested) ||
          po.contains('*:$localSshdPort') ||
          po.contains('$localSshdHost:*') ||
          po.contains('*:*'));
    }
    logger.severe(
      "Denying permission to open in _permittedToOpen, unknown request type: ${req.runtimeType}",
    );
    return false;
  }

  Future<void> startNpt({
    required AtNotification request,
    required String requestingAtsign,
    required NptSessionRequest req,
    String? clientSigningKey,
  }) async {
    logger.info(
      'Setting up ports for tunnel session using ${sshClient.name} ($sshClient) from: $requestingAtsign session: ${req.sessionId}',
    );

    RelayAuthenticator? relayAuthenticator;

    if (req.authenticateToRvd) {
      // Use the mode the client told us to use. The client picks it from the
      // user's choice, the relay's response and whether this daemon supports
      // ESCR.
      switch (req.relayAuthMode) {
        case RelayAuthMode.payload:
          relayAuthenticator = RelayAuthenticatorLegacy(
            await signAndWrapAndJsonEncode(atClient, {
              'sessionId': req.sessionId,
              'clientNonce': req.clientNonce,
              'rvdNonce': req.rvdNonce,
            }),
          );
          break;
        case RelayAuthMode.escr:
          final signingKeyPair = await escrSigningKeyPair(this);
          relayAuthenticator = RelayAuthenticatorESCR(
            sessionId: req.sessionId,
            relayAuthAesKey: req.relayAuthAesKey!,
            publicSigningKeyUri: publicSigningKeyUri,
            publicSigningKey: signingKeyPair.publicKey,
            privateSigningKey: signingKeyPair.privateKey,
            signingAlgo: signingKeyPair.algorithm,
            isSideA: false,
          );
          break;
      }
    }

    AesKeyBundle? c2dBundle, d2cBundle;
    if (req.encryptRvdTraffic) {
      late EncryptionKeyType encKeyType;
      try {
        encKeyType = EncryptionKeyType.values.byName(req.clientEphemeralPKType);
      } catch (e) {
        throw Exception(
          'Unknown ephemeralPKType: ${req.clientEphemeralPKType}',
        );
      }

      c2dBundle = await genBundle(encKeyType, req.clientEphemeralPK);

      if (req.twinKeys) {
        logger.info('Session will use twinned keys');
        d2cBundle = await genBundle(encKeyType, req.clientEphemeralPK);
      }
    }
    if (inline) {
      SocketConnector sc = await Srv.dart(
        req.rvdHost,
        req.rvdPort,
        localPort: req.requestedPort,
        bindLocalPort: false,
        localHost: req.requestedHost,
        relayAuthenticator: relayAuthenticator,
        aesC2D: c2dBundle?.aesKey,
        ivC2D: c2dBundle?.iv,
        aesD2C: d2cBundle?.aesKey,
        ivD2C: d2cBundle?.iv,
        multi: true,
        timeout: req.timeout,
      ).run();
      logger.info('Started rv INLINE - socket connector $sc');
      if (clientSigningKey != null) {
        trackClientSession(
          req.sessionId,
          clientSigningKey,
          ended: sc.done.then((_) {}),
          end: sc.close,
        );
      }
    } else {
      // Connect to rendezvous point using background process.
      // This program can then exit without causing an issue.
      final srv = Srv.exec(
        req.rvdHost,
        req.rvdPort,
        localPort: req.requestedPort,
        bindLocalPort: false,
        localHost: req.requestedHost,
        relayAuthenticator: relayAuthenticator,
        aesC2D: c2dBundle?.aesKey,
        ivC2D: c2dBundle?.iv,
        aesD2C: d2cBundle?.aesKey,
        ivD2C: d2cBundle?.iv,
        multi: true,
        timeout: req.timeout,
      );
      Process rv = await srv.run();
      logger.info('Started rv - pid is ${rv.pid}');
      _trackSrvProcess(req.sessionId, clientSigningKey, srv, rv);
    }

    /// - Send response message to the sshnp client which includes the
    ///   ephemeral private key
    String aesKeyC2DName, ivC2DName;
    if (req.twinKeys) {
      aesKeyC2DName = 'aesKeyC2D';
      ivC2DName = 'ivC2D';
    } else {
      aesKeyC2DName = 'sessionAESKey';
      ivC2DName = 'sessionIV';
    }
    await _notify(
      answering: request,
      atKey: _createResponseAtKey(
        requestingAtsign: requestingAtsign,
        sessionId: req.sessionId,
      ),
      value: await signAndWrapAndJsonEncode(atClient, {
        'status': 'connected',
        'sessionId': req.sessionId,
        aesKeyC2DName: c2dBundle?.aesKeyEncrypted,
        ivC2DName: c2dBundle?.ivEncrypted,
        'aesKeyD2C': d2cBundle?.aesKeyEncrypted,
        'ivD2C': d2cBundle?.ivEncrypted,
        'eventLoggingConfig': elc?.toJson(),
      }),
      sessionId: req.sessionId,
    );

    await _logEvent(SessionEvent.daemonConnecting(sessionId: req.sessionId));
  }

  /// If json['direct'] is true, bridge the rvd connection to this device's
  /// [localSshdPort] so that the client can do a 'direct' ssh via the rvd
  ///
  /// **LEGACY behaviour** If json['direct'] is false, start a reverse ssh to
  /// the client device using the `username`, `host`, `port` and `privateKey`
  /// which are also provided in the json payload, and requesting a remote
  /// port forwarding of the provided `remoteForwardPort` to this device's
  /// [localSshdPort].
  void _handleSshRequestNotification(
    AtNotification notification,
    NPAAuthCheckResponse auth,
  ) async {
    Atsign requestingAtsign = notification.from.toAtsign();

    // Validate the request payload.
    late final Map envelope;
    late final SshnpSessionRequest req;
    try {
      envelope = jsonDecode(notification.value!);
      assertValidMapValue(envelope, 'signature', String);
      assertValidMapValue(envelope, 'hashingAlgo', String);
      assertValidMapValue(envelope, 'signingAlgo', String);

      Map<String, dynamic> params = envelope['payload'];

      req = SshnpSessionRequest.fromJson(params);
    } catch (e) {
      logger.warning(
        'Failed to read the ssh_request from ${notification.from}: $e',
      );
      return;
    }

    await _logEvent(
      SessionEvent.requested(
        sessionId: req.sessionId,
        clientAtsign: requestingAtsign,
        daemonAtsign: deviceAtsign,
        device: device,
        policyAtsign: policyManagerAtsign,
        relayAtsign: req.relayAtsign,
        host: localSshdHost,
        port: localSshdPort,
      ),
    );

    if (strict) {
      bool verified = await verifyRequestSignature(
        notification,
        requestingAtsign,
        req.sessionId,
        envelope,
      );
      if (!verified) {
        return;
      }
    }

    final (:refused, :signingKey) = await _clientSigningKey(
      notification,
      requestingAtsign,
      req.sessionId,
      envelope,
    );
    if (refused) return;

    String requested = '$localSshdHost:$localSshdPort';
    // Check if this *daemon* allows connections to the requested host / port
    if (!_permittedToOpen(permitOpen, req)) {
      await _logEvent(
        SessionEvent.denied(
          sessionId: req.sessionId,
          authInfo: NPAAuthCheckResponse(
            authorized: false,
            message: 'DAEMON denied request',
            permitOpen: permitOpen,
          ).toJson(),
        ),
      );

      // Notify noports client that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value: 'Daemon does not permit connections to $requested',
        sessionId: req.sessionId,
      );

      return;
    }

    // Check if this *client* is allowed connections to the requested host / port
    if (!_permittedToOpen(auth.permitOpen, req)) {
      await _logEvent(
        SessionEvent.denied(
          sessionId: req.sessionId,
          authInfo: NPAAuthCheckResponse(
            authorized: false,
            message: 'POLICY denied request',
            permitOpen: auth.permitOpen,
          ).toJson(),
        ),
      );

      // Notify noports client that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value: 'Client is not permitted connections to $requested',
        sessionId: req.sessionId,
      );

      return;
    }

    await _logEvent(
      SessionEvent.approved(
        sessionId: req.sessionId,
        message: 'Connection approved',
        authInfo: auth.toJson(),
      ),
    );

    String which = req.direct ? 'startDirectSsh' : 'startReverseSsh';
    try {
      if (req.direct) {
        // direct ssh requested
        await startDirectSsh(
          request: notification,
          requestingAtsign: requestingAtsign,
          req: req,
          clientSigningKey: signingKey,
        );
      } else {
        // reverse ssh requested
        await startReverseSsh(
          request: notification,
          requestingAtsign: requestingAtsign,
          req: req,
        );
      }
    } catch (e) {
      logger.severe('$which failed with unexpected error : $e');
      // Notify sshnp that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value:
            'Failed to start up the daemon side of the relay socket tunnel : $e',
        sessionId: req.sessionId,
      );

      return;
    }

    if (req.relayAtsign != null && elc != null) {
      final keyForRelay = _relayLoggingKey(req.relayAtsign!, req.sessionId);
      logger.shout('Sending session logging config to relay : $keyForRelay');
      await _sendLoggingConfig(keyForRelay, req.relayAtsign!);
    }
  }

  /// Sends [relayAtsign] this daemon's events config as [keyForRelay],
  /// saying why when it is not sent.
  Future<void> _sendLoggingConfig(AtKey keyForRelay, String relayAtsign) async {
    await sendOrSayWhy(
      logger,
      atClient,
      notify(
        keyForRelay,
        jsonEncode(elc!.toJson()),
        checkForFinalDeliveryStatus: false,
        waitForFinalDeliveryStatus: false,
        ttln: Duration(minutes: 1),
      ),
      what: '$keyForRelay',
      peer: relayAtsign,
    );
  }

  /// The port [field] names in decimal, from 1 to 65535, or null.
  static int? _portIn(String field) {
    if (!RegExp(r'^[0-9]{1,5}$').hasMatch(field)) return null;
    final int port = int.parse(field);
    return port >= 1 && port <= 65535 ? port : null;
  }

  /// ssh through to the remote device with the information we've received
  void _handleLegacySshRequestNotification(
    AtNotification notification,
    NPAAuthCheckResponse auth,
  ) async {
    String requestingAtsign = notification.from;

    /// notification value is `$remoteForwardPort $remotePort $username $remoteHost $sessionId`
    List<String> sshList = notification.value!.split(' ');
    final int? remoteForwardPort = _portIn(sshList.first);
    final int? port = sshList.length < 4 ? null : _portIn(sshList[1]);
    if (remoteForwardPort == null || port == null) {
      logger.warning(
        'Failed to read the sshd request from ${notification.from}: it is not'
        ' "<remote forward port> <port> <username> <host> [<session id>]"',
      );
      return;
    }
    var username = sshList[2];
    var host = sshList[3];
    late String sessionId;
    if (sshList.length == 5) {
      // sshnp >=2.0.0 clients send sessionId
      sessionId = sshList[4];
    } else {
      // sshnp <2.0.0 clients do not send sessionId, it's generated here
      sessionId = Uuid().v4();
    }
    if (requireEnrollmentSignature) {
      await _refuse(
        notification,
        requestingAtsign,
        sessionId,
        _unsignedRefused,
      );
      return;
    }
    SshnpSessionRequest req = SshnpSessionRequest(
      direct: false,
      sessionId: sessionId,
      username: username,
      host: host,
      port: port,
      privateKey: _privateKey,
      remoteForwardPort: remoteForwardPort,
      relayAuthMode: RelayAuthMode.payload,
      relayAuthAesKey: null,
      twinKeys: false,
      relayAtsign: null,
    );

    String requested = '$localSshdHost:$localSshdPort';
    if (!_permittedToOpen(permitOpen, req)) {
      // Notify noports client that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value: 'Daemon does not permit connections to $requested',
        sessionId: req.sessionId,
      );

      return;
    }

    // Check if this *client* is allowed connections to the requested host / port
    if (!_permittedToOpen(auth.permitOpen, req)) {
      // Notify noports client that this session is NOT connected
      await _notify(
        answering: notification,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: req.sessionId,
        ),
        value: 'Client is not permitted connections to $requested',
        sessionId: req.sessionId,
      );

      return;
    }
    await startReverseSsh(
      request: notification,
      requestingAtsign: requestingAtsign,
      req: req,
    );
  }

  /// - Starts an srv process bridging the rvd to localhost:$localSshdPort
  /// - Generates an ephemeral keypair and adds its public key to the
  ///   `authorized_keys` file, limiting permissions (e.g. hosts and ports
  ///   which can be forwarded to) as per the `--ephemeral-permissions` option
  /// - Sends response message to the sshnp client which includes the
  ///   ephemeral private key
  /// - starts a timer to remove the ephemeral key from `authorized_keys`
  ///   after 15 seconds
  Future<void> startDirectSsh({
    required AtNotification request,
    required String requestingAtsign,
    required SshnpSessionRequest req,
    String? clientSigningKey,
  }) async {
    beforeSshSession?.call('direct ssh');
    bool? authenticateToRvd = req.authenticateToRvd;
    bool? encryptRvdTraffic = req.encryptRvdTraffic;
    req.clientEphemeralPK;
    req.clientEphemeralPKType;

    logger.info(
      'Setting up ports for direct ssh session using ${sshClient.name} ($sshClient) from: $requestingAtsign session: ${req.sessionId}',
    );

    authenticateToRvd ??= false;
    encryptRvdTraffic ??= false;

    RelayAuthenticator? relayAuthenticator;
    if (authenticateToRvd) {
      // Use the mode the client told us to use. The client picks it from the
      // user's choice, the relay's response and whether this daemon supports
      // ESCR.
      switch (req.relayAuthMode) {
        case RelayAuthMode.payload:
          relayAuthenticator = RelayAuthenticatorLegacy(
            await signAndWrapAndJsonEncode(atClient, {
              'sessionId': req.sessionId,
              'clientNonce': req.clientNonce,
              'rvdNonce': req.rvdNonce,
            }),
          );
          break;
        case RelayAuthMode.escr:
          final signingKeyPair = await escrSigningKeyPair(this);
          relayAuthenticator = RelayAuthenticatorESCR(
            sessionId: req.sessionId,
            relayAuthAesKey: req.relayAuthAesKey!,
            publicSigningKeyUri: publicSigningKeyUri,
            publicSigningKey: signingKeyPair.publicKey,
            privateSigningKey: signingKeyPair.privateKey,
            signingAlgo: signingKeyPair.algorithm,
            isSideA: false,
          );
          break;
      }
    }

    AesKeyBundle? c2dBundle, d2cBundle;
    if (encryptRvdTraffic) {
      if (req.clientEphemeralPK == null || req.clientEphemeralPKType == null) {
        throw Exception(
          'encryptRvdTraffic was requested, but no client ephemeral public key / key type was provided',
        );
      }
      late EncryptionKeyType encKeyType;
      try {
        encKeyType = EncryptionKeyType.values.byName(
          req.clientEphemeralPKType!,
        );
      } catch (e) {
        throw Exception(
          'Unknown ephemeralPKType: ${req.clientEphemeralPKType}',
        );
      }

      c2dBundle = await genBundle(encKeyType, req.clientEphemeralPK!);

      if (req.twinKeys) {
        logger.info('Session will use twinned keys');
        d2cBundle = await genBundle(encKeyType, req.clientEphemeralPK!);
      }
    }
    // Connect to rendezvous point using background process.
    // This program can then exit without causing an issue.
    final srv = Srv.exec(
      req.host,
      req.port,
      localPort: localSshdPort,
      bindLocalPort: false,
      relayAuthenticator: relayAuthenticator,
      aesC2D: c2dBundle?.aesKey,
      ivC2D: c2dBundle?.iv,
      aesD2C: d2cBundle?.aesKey,
      ivD2C: d2cBundle?.iv,
      timeout: DefaultArgs.srvTimeout,
    );
    Process rv = await srv.run();
    logger.info('Started rv - pid is ${rv.pid}');
    _trackSrvProcess(req.sessionId, clientSigningKey, srv, rv);

    LocalSshKeyUtil keyUtil = LocalSshKeyUtil(homeDirectory: homeDirectory);

    /// Generate the ephemeral key pair which the client will use for the
    /// initial tunnel ssh session
    AtSshKeyPair tunnelKeyPair = await keyUtil.generateKeyPair(
      algorithm: sshAlgorithm,
      identifier: 'ephemeral_${req.sessionId}',
    );

    await keyUtil.authorizePublicKey(
      sshPublicKey: tunnelKeyPair.publicKeyContents,
      localSshdPort: localSshdPort,
      sessionId: req.sessionId,
      permissions: ephemeralPermissions,
    );

    /// Remove the ephemeral keypair from persistent storage
    try {
      await keyUtil.deleteKeyPair(identifier: tunnelKeyPair.identifier);
    } catch (e) {
      logger.shout('Failed to delete ephemeral keyPair: $e');
    }

    /// - Send response message to the sshnp client which includes the
    ///   ephemeral private key
    String aesKeyC2DName, ivC2DName;
    if (req.twinKeys) {
      aesKeyC2DName = 'aesKeyC2D';
      ivC2DName = 'ivC2D';
    } else {
      aesKeyC2DName = 'sessionAESKey';
      ivC2DName = 'sessionIV';
    }
    await _notify(
      answering: request,
      atKey: _createResponseAtKey(
        requestingAtsign: requestingAtsign,
        sessionId: req.sessionId,
      ),
      value: await signAndWrapAndJsonEncode(atClient, {
        'status': 'connected',
        'sessionId': req.sessionId,
        'ephemeralPrivateKey': tunnelKeyPair.privateKeyContents,
        aesKeyC2DName: c2dBundle?.aesKeyEncrypted,
        ivC2DName: c2dBundle?.ivEncrypted,
        'aesKeyD2C': d2cBundle?.aesKeyEncrypted,
        'ivD2C': d2cBundle?.ivEncrypted,
        'eventLoggingConfig': elc?.toJson(),
      }),
      sessionId: req.sessionId,
    );

    await _logEvent(SessionEvent.daemonConnecting(sessionId: req.sessionId));

    /// - start a timer to remove the ephemeral key from `authorized_keys`
    ///   after 15 seconds
    deauthorizeAfter(const Duration(seconds: 15), req.sessionId, keyUtil);
  }

  Future<void> startReverseSsh({
    required AtNotification request,
    required String requestingAtsign,
    required SshnpSessionRequest req,
  }) async {
    if (req.direct) {
      throw ArgumentError(
        "req.direct = true was passed to startReverseSsh, this is not allowed, use startDirectSsh instead.",
      );
    }
    beforeSshSession?.call('reverse ssh');

    String sessionId = req.sessionId;
    String host = req.host;
    int port = req.port;
    String username = req.username!;
    String privateKey = req.privateKey!;
    int remoteForwardPort = req.remoteForwardPort!;

    logger.info(
      'Starting reverse ssh session for $username to $host on port $port with forwardRemote of $remoteForwardPort',
    );
    logger.shout(
      'Starting reverse ssh session using ${sshClient.name} ($sshClient) from: $requestingAtsign session: $sessionId',
    );

    try {
      bool success = false;
      String? errorMessage;

      switch (sshClient) {
        case SupportedSshClient.openssh:
          (success, errorMessage) = await reverseSshViaExec(
            host: host,
            port: port,
            sessionId: sessionId,
            username: username,
            remoteForwardPort: remoteForwardPort,
            requestingAtsign: requestingAtsign,
            privateKey: privateKey,
          );
          break;
        case SupportedSshClient.dart:
          (success, errorMessage) = await reverseSshViaSSHClient(
            host: host,
            port: port,
            sessionId: sessionId,
            username: username,
            remoteForwardPort: remoteForwardPort,
            requestingAtsign: requestingAtsign,
            privateKey: privateKey,
          );
          break;
      }

      if (!success) {
        errorMessage ??= 'Failed to forward remote port $remoteForwardPort';
        logger.warning(errorMessage);
        // Notify sshnp that this session is NOT connected
        await _notify(
          answering: request,
          atKey: _createResponseAtKey(
            requestingAtsign: requestingAtsign,
            sessionId: sessionId,
          ),
          value: '$errorMessage (use --local-port to specify unused port)',
          sessionId: sessionId,
        );
      } else {
        await _logEvent(
          SessionEvent.daemonConnecting(sessionId: req.sessionId),
        );

        /// Notify sshnp that the connection has been made
        await _notify(
          answering: request,
          atKey: _createResponseAtKey(
            requestingAtsign: requestingAtsign,
            sessionId: sessionId,
          ),
          value: 'connected',
          sessionId: sessionId,
        );
      }
    } catch (e) {
      logger.severe('SSH Client failure : $e');
      // Notify sshnp that this session is NOT connected
      await _notify(
        answering: request,
        atKey: _createResponseAtKey(
          requestingAtsign: requestingAtsign,
          sessionId: sessionId,
        ),
        value: 'Remote SSH Client failure : $e',
        sessionId: sessionId,
      );
    }
  }

  AtKey _createResponseAtKey({
    required String requestingAtsign,
    required String sessionId,
  }) {
    var atKey = AtKey()
      ..key = '$sessionId.$device'
      ..sharedBy = deviceAtsign
      ..sharedWith = requestingAtsign
      ..namespace = DefaultArgs.namespace
      ..metadata = (Metadata()
        ..isPublic = false
        ..isEncrypted = true
        ..namespaceAware = true
        ..ttl = 10000);
    return atKey;
  }

  /// Reverse ssh using SSHClient.
  /// We will ssh outwards with a remote port forwarding to allow a client on
  /// the other side to ssh to [localSshdPort] here.
  Future<(bool, String?)> reverseSshViaSSHClient({
    required String host,
    required int port,
    required String sessionId,
    required String username,
    required int remoteForwardPort,
    required String requestingAtsign,
    required String privateKey,
  }) async {
    late final SSHSocket socket;
    try {
      socket = await SSHSocket.connect(host, port);
    } catch (e) {
      return (false, 'Failed to open socket to $host:$port : $e');
    }

    late final SSHClient client;
    try {
      client = SSHClient(
        socket,
        username: username,
        identities: [
          // A single private key file may contain multiple keys.
          ...SSHKeyPair.fromPem(privateKey),
        ],
      );
    } catch (e) {
      return (
        false,
        'Failed to create SSHClient for $username@$host:$port : $e',
      );
    }

    try {
      await client.authenticated;
    } catch (e) {
      return (false, 'Failed to authenticate as $username@$host:$port : $e');
    }

    /// Do the port forwarding
    final SSHRemoteForward? forward;
    try {
      forward = await client.forwardRemote(port: remoteForwardPort);
    } catch (e) {
      return (false, 'Failed to request forwardRemote : $e');
    }

    if (forward == null) {
      return (false, 'Failed to forward remote port $remoteForwardPort');
    }

    int counter = 0;
    bool shouldStop = false;

    /// Set up time to check to see if all connections are down
    Timer.periodic(Duration(seconds: 15), (timer) async {
      if (counter == 0) {
        client.close();
        await client.done;
        shouldStop = true;
        timer.cancel();
        logger.shout('$sessionId | ssh session complete');
      }
    });

    /// Answer ssh requests until none are left open
    unawaited(
      Future.delayed(Duration(milliseconds: 0), () async {
        await for (final connection in forward!.connections) {
          counter++;
          final socket = await Socket.connect('localhost', localSshdPort);

          unawaited(
            connection.stream.cast<List<int>>().pipe(socket).whenComplete(
              () async {
                counter--;
              },
            ),
          );
          unawaited(socket.cast<List<int>>().pipe(connection.sink));
          if (shouldStop) break;
        }
      }).catchError((e) {
        logger.shout(
          '$sessionId | reverseSshViaSSHClient | error from forward connections handler $e',
        );
      }),
    );

    return (true, null);
  }

  /// Reverse ssh by executing ssh directly on the host.
  /// We will ssh outwards with a remote port forwarding to allow a client on
  /// the other side to ssh to [localSshdPort] here.
  Future<(bool, String?)> reverseSshViaExec({
    required String host,
    required int port,
    required String sessionId,
    required String username,
    required int remoteForwardPort,
    required String requestingAtsign,
    required String privateKey,
  }) async {
    final pemFile = File('/tmp/.${Uuid().v4()}');
    if (!privateKey.endsWith('\n')) {
      privateKey += '\n';
    }
    pemFile.writeAsStringSync(privateKey);
    await Process.run('chmod', ['go-rwx', pemFile.absolute.path]);

    // When we receive notification 'sshd', WE are going to ssh to the host and port provided by sshnp
    // which could be the host and port of a client machine, or the host and port of an srvd which is
    // joined via socket connector to the client machine. Let's call it targetHostName/Port
    //
    // so: ssh username@targetHostName -p targetHostPort
    //
    // We need to use the private key which the client sent to us (and we just stored in a tmp file)
    // This is done by adding '-i <pemFile>' to the ssh command
    //
    // When we make the connection (remember we are the client) we want to tell the client
    // to listen on some port and forward all connections to that port to sshnpd's [localSshdPort]
    // The incantation for that is -R $clientHostPort:localhost:$localSshdPort
    //
    // We will disable strict host checking since we don't know what hosts we're going to be
    // connecting to. Instead, we'll accept new hostnames but the checks will still be executed
    // if the host identity has changed.
    // -o StrictHostKeyChecking=accept-new
    //
    // We don't want keyboard interactive: we add -o BatchMode=yes
    //
    // For convenience of this Sshnpd, we would like to know as quickly
    // as possible if the ssh connection has succeeded or not.
    // So we will add options 'ForkAfterAuthentication=yes' and also
    // 'ExitOnForwardFailure=yes' so that it won't fork until after
    // all of the forwarding has been successfully set up.
    // This allows us to do a simple Process.start() knowing we will get an exit
    // code 0 promptly if the ssh connection has succeeded, and the actual ssh
    // connection can run happily in the background.
    //
    // Lastly, we want to ensure that if the connection isn't used then it closes after 15 seconds
    // or once the last connection via the remote port has ended. For that we append 'sleep 15' to
    // the ssh command.
    List<String> args =
        '$username@$host'
                ' -p $port'
                ' -i ${pemFile.absolute.path}'
                ' -R $remoteForwardPort:localhost:$localSshdPort'
                ' -o LogLevel=VERBOSE'
                ' -t -t'
                ' -o StrictHostKeyChecking=accept-new'
                ' -o IdentitiesOnly=yes'
                ' -o BatchMode=yes'
                ' -o ExitOnForwardFailure=yes'
                ' -f' // fork after authentication
                ' sleep 15'
            .split(' ');
    logger.info('$sessionId | Executing $opensshBinaryPath ${args.join(' ')}');

    // Because of the options we are using, we can wait for this process
    // to complete, because it will exit with exitCode 0 once it has connected
    // successfully
    late int sshExitCode;
    final soutBuf = StringBuffer();
    final serrBuf = StringBuffer();
    try {
      Process process = await Process.start(opensshBinaryPath, args);
      process.stdout.listen((List<int> l) {
        var s = utf8.decode(l);
        soutBuf.write(s);
        logger.info('$sessionId | sshStdOut | $s');
      }, onError: (e) {});
      process.stderr.listen((List<int> l) {
        var s = utf8.decode(l);
        serrBuf.write(s);
        logger.info('$sessionId | sshStdErr | $s');
      }, onError: (e) {});
      sshExitCode = await process.exitCode.timeout(Duration(seconds: 10));
      // ignore: unused_catch_clause
    } on TimeoutException catch (e) {
      sshExitCode = 6464;
    }
    cleanupPemFile(pemFile);

    String? errorMessage;
    if (sshExitCode != 0) {
      if (sshExitCode == 6464) {
        logger.shout(
          '$sessionId | Command timed out: $opensshBinaryPath ${args.join(' ')}',
        );
        errorMessage = 'Failed to establish connection - timed out';
      } else {
        logger.shout(
          '$sessionId | Exit code $sshExitCode from'
          ' $opensshBinaryPath ${args.join(' ')}',
        );
        errorMessage =
            'Failed to establish connection - exit code $sshExitCode';
      }
    }

    return (sshExitCode == 0, errorMessage);
  }

  void cleanupPemFile(File pemFile) {
    /// Clean up tmp file
    if (pemFile.existsSync()) {
      try {
        pemFile.deleteSync();
      } catch (e) {
        logger.shout('Failed to clean up a pem : $e');
      }
    }
  }

  /// Sends [value] as [atKey], as an answer to [answering] when it is not
  /// null, sealed as [answerRouting] says, and otherwise as [unasked] says
  /// when it is given; says why, as [sentOrSaidWhy] does, when it is not
  /// sent, and answers whether it was.
  Future<bool> _notify({
    required AtKey atKey,
    required String value,
    required AtNotification? answering,
    ({String? cryptoProviderId, String? sealToNamespace})? unasked,
    bool checkForFinalDeliveryStatus = false,
    bool waitForFinalDeliveryStatus = false,
    Duration ttln = const Duration(minutes: 1),
    String sessionId = '',
  }) async {
    final ({String? cryptoProviderId, String? sealToNamespace})? routing =
        answering == null
        ? unasked
        : answerRouting(
            atClient,
            answering,
            askerNamespace: DefaultArgs.namespace,
          );
    return sendOrSayWhy(
      logger,
      atClient,
      atClient.notificationService.notify(
        NotificationParams.forUpdate(
          atKey,
          value: value,
          notificationExpiry: ttln,
          cryptoProviderId: routing?.cryptoProviderId,
          sealToNamespace: routing?.sealToNamespace,
        ),
        checkForFinalDeliveryStatus: checkForFinalDeliveryStatus,
        waitForFinalDeliveryStatus: waitForFinalDeliveryStatus,
        onSuccess: (notification) {
          logger.info('SUCCESS:$notification for: $sessionId');
        },
        onError: (notification) {
          logger.info('ERROR:$notification');
        },
      ),
      what: '$atKey',
      peer: '${atKey.sharedWith}',
    );
  }

  /// How this daemon sends [atKey], which no request asked for, to its
  /// manager, as [unaskedSendRouting] says for that manager's key at
  /// [DefaultArgs.namespace], or for its own Atsign's key that [atKey] is
  /// sealed to, or null, having warned why, when it is not to be sent.
  Future<({String? cryptoProviderId, String? sealToNamespace})?>
  _unaskedRouting(AtKey atKey) async {
    try {
      return await unaskedSendRouting(
        atClient,
        to: atKey.sharedWith!,
        namespace: DefaultArgs.namespace,
        record: atKey,
      );
    } on SshnpError catch (e) {
      logger.shout('Did not send $atKey: $e');
      return null;
    }
  }

  /// The managers this daemon has not yet sent its username to.
  final Set<String> _usernameNotSent = {};

  /// This function shares or un-shares the username with each of [managers],
  /// by default the [managerAtsigns]
  /// - if [makeDeviceInfoVisible] is true, shares a
  ///   'username.$device.sshnp' record with each managerAtsign, remembering
  ///   in [_usernameNotSent] each it was not sent to
  /// - if [makeDeviceInfoVisible] is false, deletes any
  ///   'username.$device.sshnp' records
  Future<void> _shareUsername([Iterable<String>? managers]) async {
    var metaData = Metadata()
      ..isPublic = false
      ..isEncrypted = true
      ..ttr =
          -1 // we want this to be cacheable by managerAtsign
      ..ccd =
          true // we want cached copies to be deleted if the key is deleted
      ..namespaceAware = true;

    for (final managerAtsign in managers ?? managerAtsigns) {
      var atKey = AtKey()
        ..key = 'username.$device'
        ..sharedBy = deviceAtsign
        ..sharedWith = managerAtsign
        ..namespace = DefaultArgs.namespace
        ..metadata = metaData;

      // Only share this information if configured to do so
      if (makeDeviceInfoVisible) {
        _usernameNotSent.add(managerAtsign);
        try {
          final routing = await _unaskedRouting(atKey);
          if (routing == null) continue;
          logger.info('Sharing username $username with $managerAtsign');
          if (await _notify(
            answering: null,
            unasked: routing,
            atKey: atKey,
            value: username,
            ttln: Duration(minutes: 1),
            waitForFinalDeliveryStatus: false,
            checkForFinalDeliveryStatus: false,
          )) {
            _usernameNotSent.remove(managerAtsign);
          }
        } catch (e) {
          stderr.writeln(e.toString());
        }
      } else {
        logger.info('Un-sharing username $username from $managerAtsign');
        try {
          await atClient.delete(
            atKey,
            deleteRequestOptions: DeleteRequestOptions()
              ..useRemoteAtServer = true,
          );
        } catch (e) {
          stderr.writeln(e.toString());
        }
      }
    }
  }

  /// This function shares or un-shares device info with each of the [managerAtsigns]
  /// - if [makeDeviceInfoVisible] is true, shares a
  ///   'device_info.$device.sshnp' record with each managerAtsign
  /// - if [makeDeviceInfoVisible] is false, deletes any
  ///   'device_info.$device.sshnp' records
  Future<void> _refreshDeviceEntry() async {
    const ttl = 1000 * 60 * 60 * 24 * 30; // 30 days
    var metaData = Metadata()
      ..isPublic = false
      ..isEncrypted = true
      ..ttr =
          -1 // we want this to be cacheable by managerAtsign
      ..ccd =
          true // we want cached copies to be deleted if the key is deleted
      ..ttl =
          ttl // but to expire after 30 days
      ..updatedAt = DateTime.now()
      ..namespaceAware = true;

    for (final managerAtsign in managerAtsigns) {
      var atKey = AtKey()
        ..key = 'device_info.$device'
        ..sharedBy = deviceAtsign
        ..sharedWith = managerAtsign
        ..namespace = DefaultArgs.namespace
        ..metadata = metaData;

      if (makeDeviceInfoVisible) {
        final routing = await _unaskedRouting(atKey);
        if (routing == null) continue;
        try {
          logger.info('Sharing device info for $device with $managerAtsign');
          await atClient.put(
            atKey,
            jsonEncode(pingResponse),
            putRequestOptions: PutRequestOptions()
              ..useRemoteAtServer = true
              ..cryptoProviderId = routing.cryptoProviderId
              ..sealToNamespace = routing.sealToNamespace,
          );
        } catch (e) {
          final String why =
              postQuantumRefusal(atClient, e, peer: managerAtsign) ?? '$e';
          logger.shout('Did not send $atKey: $why');
        }
      } else {
        logger.info('Un-sharing device info for $device from $managerAtsign');
        try {
          await atClient.delete(
            atKey,
            deleteRequestOptions: DeleteRequestOptions()
              ..useRemoteAtServer = true,
          );
        } catch (e) {
          stderr.writeln(e.toString());
        }
      }
    }
  }

  /// When using a policy service, subscribe to updates from it
  Future<void> subscribeToPolicyUpdates() async {
    if (policyManagerAtsign == null) {
      return;
    }
    String regex =
        '\\.$device\\.devices\\.policy\\.${DefaultArgs.namespace}$policyManagerAtsign\$';
    logger.shout('Subscribing to $regex');
    _addSubscription(
      subscribe(
        regex: regex,
        shouldDecrypt: true,
      ).listen(policyNotificationHandler),
    );
  }

  void policyNotificationHandler(AtNotification notification) async {
    String messageType = notification.key
        .replaceAll('${notification.to}:', '')
        .replaceAll(
          '.$device.devices.policy.${DefaultArgs.namespace}$policyManagerAtsign',
          '',
        )
        .toLowerCase();

    logger.info(
      '$messageType received from ${notification.from}:'
      ' ${notification.value}',
    );
    switch (messageType) {
      case 'config':
        await handlePolicyConfigNotification(notification);
        break;
      case 'report' when canonicalAtsign(notification.from) == deviceAtsign:
        logger.finer('Leaving this daemon\'s own report to its policy service');
        break;
      default:
        logger.warning(
          'unknown "$messageType" message received from ${notification.from}'
          ' ( ${notification.value} )',
        );
    }
  }

  Future<void> handlePolicyConfigNotification(AtNotification n) async {
    logger.info('Config from policy: ${n.key} : ${n.value}');
    if (n.value == null) {
      return;
    }
    final AtEventConfig config;
    try {
      final elcJson = jsonDecode(n.value!)['eventLoggingConfig'];
      if (elcJson == null) {
        logger.info('No eventLoggingConfig in policy config notification');
        return;
      }
      config = AtEventConfig.fromJson(elcJson);
    } catch (e) {
      logger.warning('Ignoring policy config ${n.key}: $e');
      return;
    }
    elc = config;
  }

  static const _configRetryDelay = Duration(seconds: 5);

  Future<void> _policyCycle() async {
    if (policyManagerAtsign == null) return;
    await _sendHeartbeatToPolicy();
    if (elc != null) return;

    await Future.delayed(_configRetryDelay);
    await _fetchEventLoggingConfig();
  }

  Future<void> _fetchEventLoggingConfig() async {
    try {
      elc = await getEventLoggingConfig(
        atSign: policyManagerAtsign!,
        namespace: narrow
            ? DefaultArgs.deviceEventLoggingNamespace(device)
            : DefaultArgs.eventLoggingNamespace,
      );
      _loggedElcMiss = false;
      logger.info('Fetched event logging config: $elc');
    } on AtKeyNotFoundException {
      if (!_loggedElcMiss) {
        _loggedElcMiss = true;
        logger.info('No event logging config from $policyManagerAtsign yet');
      }
    } catch (e) {
      logger.warning('Failed to fetch event logging config: $e');
    }
  }

  Future<void> _sendHeartbeatToPolicy() async {
    if (policyManagerAtsign == null) {
      return;
    }
    var atKey = AtKey()
      ..key = narrow
          ? 'report.$device.devices.policy'
          : '$device.devices.policy'
      ..sharedBy = deviceAtsign
      ..sharedWith = policyManagerAtsign
      ..namespace = DefaultArgs.namespace
      ..metadata = (Metadata()
        ..isPublic = false
        ..isEncrypted = true
        ..namespaceAware = true);

    logger.info('Sending heartbeat to policy service $policyManagerAtsign');

    final Map<String, dynamic> heartbeatPayload = Map.of(pingResponse);
    if (elc == null) {
      heartbeatPayload['needEventLoggingConfig'] = true;
    }

    await _notify(
      answering: null,
      atKey: atKey,
      value: jsonEncode(heartbeatPayload),
      ttln: DefaultSshnpdArgs.policyHeartbeatFrequency,
    );
  }

  /// The canonical `_apsk` record [requestingAtsign] signed [envelope] with,
  /// verified, or null when it wasn't signed with an enrollment key. Refuses
  /// the request, telling the client why, when the signature doesn't verify,
  /// or when it is missing and [requireEnrollmentSignature] is set.
  Future<({bool refused, String? signingKey})> _clientSigningKey(
    AtNotification request,
    Atsign requestingAtsign,
    String sessionId,
    Map envelope,
  ) async {
    Future<({bool refused, String? signingKey})> refuse(String why) async {
      await _refuse(request, requestingAtsign, sessionId, why);
      return (refused: true, signingKey: null);
    }

    if (_clientSessions.containsKey(sessionId)) {
      return refuse('A session with id $sessionId is already live');
    }
    final String? signingKey;
    try {
      signingKey = await verifyEnrollmentSignature(
        publicLookup,
        requestingAtsign,
        envelope,
      );
    } on ApskSignatureException catch (e) {
      return refuse('Enrollment signature not verified: $e');
    } catch (e) {
      if (requireEnrollmentSignature) {
        return refuse('Could not check the enrollment signature: $e');
      }
      logger.warning(
        'Could not check the enrollment signature on session $sessionId from'
        ' $requestingAtsign, so it goes ahead unwatched, as an unsigned'
        ' request would: $e',
      );
      return (refused: false, signingKey: null);
    }
    if (signingKey == null && requireEnrollmentSignature) {
      return refuse(_unsignedRefused);
    }
    return (refused: false, signingKey: signingKey);
  }

  static const _unsignedRefused = 'This daemon requires session requests'
      ' signed with the client\'s enrollment key';

  /// Tells [requestingAtsign] that this daemon refuses [sessionId], and [why].
  Future<void> _refuse(
    AtNotification request,
    String requestingAtsign,
    String sessionId,
    String why,
  ) async {
    logger.warning('Refusing session $sessionId from $requestingAtsign: $why');
    await _notify(
      answering: request,
      atKey: _createResponseAtKey(
        requestingAtsign: requestingAtsign,
        sessionId: sessionId,
      ),
      value: why,
      sessionId: sessionId,
    );
  }

  /// Tracks the srv process [srv] started for [sessionId], when its client
  /// signed the request with [clientSigningKey]. A process whose exit can't
  /// be seen isn't tracked, since its pid could later be reused.
  void _trackSrvProcess(
    String sessionId,
    String? clientSigningKey,
    Srv<Process> srv,
    Process rv,
  ) {
    if (clientSigningKey == null || srv is! SrvImplExec) return;
    trackClientSession(
      sessionId,
      clientSigningKey,
      ended: srv.exited,
      end: () => rv.kill(),
    );
  }

  /// Ends [sessionId] by calling [end] if [signingKey], the `_apsk` record its
  /// client signed the request with, is withdrawn before [ended] completes.
  /// A session started under an id already being watched is ended at once.
  @visibleForTesting
  void trackClientSession(
    String sessionId,
    String signingKey, {
    required Future<void> ended,
    required void Function() end,
  }) {
    if (_clientSessions.containsKey(sessionId)) {
      logger.warning(
        'Ending session $sessionId: a session with that id is already being'
        ' watched',
      );
      end();
      return;
    }
    _clientSessions[sessionId] = _ClientSession(signingKey, end);
    unawaited(ended.whenComplete(() => _clientSessions.remove(sessionId)));
  }

  /// How many sessions [checkClientKeys] is watching.
  @visibleForTesting
  int get trackedClientSessions => _clientSessions.length;

  /// Looks up afresh, from the client's own atServer, the `_apsk` record each
  /// tracked session's client signed its request with, and ends each session
  /// whose record has been withdrawn: moved by the client's atServer to
  /// `r.__e` (the enrollment was revoked or superseded) or `d.__e` (deleted or
  /// expired). A record that is merely missing, and a lookup that fails any
  /// other way, keep the session. A key whose last re-check hasn't finished
  /// is left out, so a slow atServer delays only the re-checks of its own
  /// keys.
  @visibleForTesting
  Future<void> checkClientKeys() async {
    final keys = {
      for (final session in _clientSessions.values)
        if (!session.ending) session.signingKey,
    }.difference(_keysBeingChecked);
    await Future.wait([for (final key in keys) _recheck(key)]);
  }

  Future<void> _recheck(String key) async {
    _keysBeingChecked.add(key);
    try {
      final withdrawnTo = await _whereWithdrawn(key);
      if (withdrawnTo == null) return;
      for (final MapEntry(key: sessionId, value: session)
          in _clientSessions.entries.toList()) {
        if (!session.ending && session.signingKey == key) {
          session.ending = true;
          logger.warning(
            'Ending session $sessionId: its client\'s signing key $key has'
            ' been withdrawn to $withdrawnTo',
          );
          try {
            session.end();
          } catch (e) {
            logger.warning('Could not end session $sessionId: $e');
          }
        }
      }
    } finally {
      _keysBeingChecked.remove(key);
    }
  }

  /// Where [key] has been withdrawn to, or null when it is still published,
  /// merely missing, or a lookup fails, all of which keep its sessions.
  Future<String?> _whereWithdrawn(String key) async {
    try {
      if (await publicLookup.lookupDirect(key) != null) return null;
    } catch (e) {
      logger.warning(
        'Could not re-check client signing key $key, so the sessions it'
        ' signed carry on: $e',
      );
      return null;
    }
    try {
      final withdrawnTo = await publicLookup.withdrawnTo(key);
      if (withdrawnTo == null) {
        logger.warning(
          'Client signing key $key is missing but has not been withdrawn, so'
          ' the sessions it signed carry on',
        );
      }
      return withdrawnTo;
    } catch (e) {
      logger.warning(
        'Could not tell whether client signing key $key was withdrawn, so the'
        ' sessions it signed carry on: $e',
      );
      return null;
    }
  }

  Future<bool> verifyRequestSignature(
    AtNotification request,
    Atsign requestingAtsign,
    String sessionId,
    Map envelope,
  ) async {
    try {
      await verifyEnvelopeSignature(
        atClient,
        requestingAtsign,
        logger,
        envelope,
      );
    } catch (e) {
      logger.shout('Failed to verify signature of msg from $requestingAtsign');
      logger.shout('Exception: $e');

      try {
        // Notify noports client that this session is NOT connected
        await _notify(
          answering: request,
          atKey: _createResponseAtKey(
            requestingAtsign: requestingAtsign,
            sessionId: sessionId,
          ),
          value:
              'Signature not verified: Likely that the client atSign\'s'
              ' public key has changed: $e',
          sessionId: sessionId,
        );
      } catch (e) {
        logger.shout('Failed to send nack notification to client: $e');
      }
      return false;
    }
    return true;
  }
}

abstract interface class AuthChecker {
  Future<NPAAuthCheckResponse> mayConnect({required String clientAtsign});
}

/// Asks the policy service whether a client may connect, under [under].
class _NPAAuthChecker implements AuthChecker, AtRpcCallbacks {
  final SshnpdImpl sshnpd;
  late final AtRpc rpc;
  final Map<String, int> authCheckCache = {};
  final Map<int, Completer<NPAAuthCheckResponse>> completerMap = {};

  /// Where this checker asks: `__rpcs.<device>.sshnp` for a
  /// [SshnpdImpl.narrow] daemon, else `__rpcs.sshnp`.
  late final String under = '__rpcs.$_baseNameSpace';

  late final String _baseNameSpace = sshnpd.narrow
      ? '${sshnpd.device}.${DefaultArgs.namespace}'
      : DefaultArgs.namespace;

  _NPAAuthChecker(this.sshnpd) {
    rpc = AtRpc(
      atClient: sshnpd.atClient,
      baseNameSpace: _baseNameSpace,
      answererNameSpace: sshnpd.narrow ? DefaultArgs.namespace : null,
      domainNameSpace: 'auth_checks',
      allowList: {sshnpd.policyManagerAtsign!},
      callbacks: this,
      isClient: true,
      isServer: false,
    );
    rpc.start();
  }

  @override
  Future<NPAAuthCheckResponse> mayConnect({
    required String clientAtsign,
  }) async {
    // We're caching auth checks for 15 seconds so we don't bombard the
    // auth server unnecessarily.
    if (authCheckCache.containsKey(clientAtsign)) {
      return completerMap[authCheckCache[clientAtsign]!]!.future;
    }
    AtRpcReq request = AtRpcReq.create(
      NPAAuthCheckRequest(
        daemonAtsign: sshnpd.deviceAtsign,
        daemonDeviceName: sshnpd.device,
        daemonDeviceGroupName: sshnpd.deviceGroup,
        clientAtsign: clientAtsign,
      ).toJson(),
    );

    final completer = Completer<NPAAuthCheckResponse>();
    completerMap[request.reqId] = completer;
    authCheckCache[clientAtsign] = request.reqId;

    // To keep memory tidy, we'll clear this request and its cached response
    // after 15 seconds
    Future.delayed(Duration(seconds: 15), () {
      completerMap.remove(request.reqId);
      authCheckCache.remove(clientAtsign);
    });

    sshnpd.logger.info(
      'Sending auth check request to sshnpa at ${sshnpd.policyManagerAtsign}'
      ' under $under : $request',
    );
    unawaited(
      rpc
          .sendRequest(toAtSign: sshnpd.policyManagerAtsign!, request: request)
          .then<void>(
            (_) {},
            onError: (Object e, StackTrace st) {
              if (!completer.isCompleted) completer.completeError(e, st);
            },
          ),
    );
    return completer.future;
  }

  /// We only send requests
  @override
  Future<AtRpcResp> handleRequest(AtRpcReq request, String fromAtSign) async {
    throw UnimplementedError('Nope');
  }

  @override
  Future<void> handleResponse(AtRpcResp response) async {
    if (!completerMap.containsKey(response.reqId)) {
      sshnpd.logger.finer(
        'Ignoring auth check response from ${sshnpd.policyManagerAtsign}'
        ' : this daemon holds no check with request id ${response.reqId};'
        ' it answers another daemon\'s check on this Atsign, or one of its'
        ' own that has already ended : $response',
      );
      return;
    }
    sshnpd.logger.info('Got response ${response.payload}');

    Completer<NPAAuthCheckResponse> completer = completerMap[response.reqId]!;

    if (completer.isCompleted) {
      sshnpd.logger.warning(
        'Ignoring auth check response (received after future completion)'
        ' from ${sshnpd.policyManagerAtsign}'
        ' : $response',
      );
      return;
    }
    switch (response.respType) {
      case AtRpcRespType.ack:
        // We don't complete the future when we get an ack
        sshnpd.logger.info(
          'Got ack from ${sshnpd.policyManagerAtsign}'
          ' : $response',
        );
        break;
      case AtRpcRespType.success:
        sshnpd.logger.info(
          'Got auth check response from ${sshnpd.policyManagerAtsign}'
          ' : $response',
        );
        completer.complete(NPAAuthCheckResponse.fromJson(response.payload));
        break;
      default:
        sshnpd.logger.warning(
          'Got non-success auth check response from ${sshnpd.policyManagerAtsign}'
          ' : $response',
        );
        completer.complete(
          NPAAuthCheckResponse(
            authorized: false,
            message: response.message ?? 'Got non-success response $response',
            permitOpen: [],
          ),
        );
        break;
    }
  }
}

/// Just a data structure
class AesKeyBundle {
  /// AES key, base64 encoded
  final String aesKey;

  /// encrypted copy of [aesKey], base64 encoded
  final String aesKeyEncrypted;

  /// IV, base64 encoded
  final String iv;

  /// encrypted copy of [iv], base64 encoded
  final String ivEncrypted;

  AesKeyBundle({
    required this.aesKey,
    required this.aesKeyEncrypted,
    required this.iv,
    required this.ivEncrypted,
  });
}

Future<AesKeyBundle> genBundle(
  EncryptionKeyType encKeyType,
  String encPubKey,
) async {
  String aesKey, aesKeyEncrypted, iv, ivEncrypted;

  aesKey = generateAes256Key();
  iv = generateIvBase64();

  switch (encKeyType) {
    case EncryptionKeyType.rsa2048:
      aesKeyEncrypted = rsaEncryptString(aesKey, publicKey: encPubKey);
      ivEncrypted = rsaEncryptString(iv, publicKey: encPubKey);
      break;
    default:
      throw Exception('No handling for ephemeralPKType $encKeyType');
  }

  return AesKeyBundle(
    aesKey: aesKey,
    aesKeyEncrypted: aesKeyEncrypted,
    iv: iv,
    ivEncrypted: ivEncrypted,
  );
}

/// A session whose client signed its request with an enrollment key, and how
/// to end it.
class _ClientSession {
  _ClientSession(this.signingKey, this.end);

  final String signingKey;
  final void Function() end;
  bool ending = false;
}
