import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/commands.dart';
import 'package:noports_core/src/commands/activate/activate_params.dart';
import 'package:noports_core/src/commands/utils/enrolling_posture.dart';
import 'package:path/path.dart' as path;

/// The lifecycle verbs [Activate] runs, as one object a test can stand in
/// for: the verbs themselves are extension methods on `Atsign`, which no
/// mock can intercept. The NoPorts Configuration app enrolls through the
/// same object, so a device is enrolled one way everywhere.
class ActivateFlows {
  /// Flows over [lookUps] and the atDirectory [atDirectory] finds from a
  /// preference; by default secure sockets and the atDirectory the
  /// preference names.
  const ActivateFlows({this.lookUps, this.atDirectory});

  final AtLookUpFactory? lookUps;

  final SecondaryAddressFinder Function(AtClientPreference preference)?
  atDirectory;

  AtLookUpFactory get _lookUps => lookUps ?? secureSocketLookUps();

  SecondaryAddressFinder _atDirectory(AtClientPreference preference) =>
      atDirectory?.call(preference) ??
      CacheableSecondaryAddressFinder(
        preference.rootDomain,
        preference.rootPort,
      );

  Future<AtClient> activate(
    Atsign atsign, {
    required String cramSecret,
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
    required AtClientStorage storage,
  }) =>
      atsign.activate(
          cramSecret: cramSecret,
          keys: keys,
          preference: preference,
          storage: storage,
          lookUps: _lookUps,
          secondaryAddressFinder: _atDirectory(preference));

  /// The enrollment submitted earlier from [keys] and not yet decided,
  /// whatever app and device it was filed under, or null when there is none.
  Future<PendingEnrollment?> resumeEnrollment(
    Atsign atsign, {
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
  }) =>
      atsign.resumeEnrollment(
          keys: keys,
          preference: preference,
          lookUps: _lookUps,
          secondaryAddressFinder: _atDirectory(preference));

  /// Submits the enrollment, filing its keys in [keys] as pending; the
  /// request's `client` waits for the decision. A store that refuses a new
  /// enrollment throws `AtEnrollmentException`.
  Future<PendingEnrollment> enroll(
    Atsign atsign, {
    required String otp,
    required String app,
    required String device,
    required Map<String, String> namespaces,
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
  }) =>
      atsign.enroll(
          otp: otp,
          app: app,
          device: device,
          namespaces: namespaces,
          keys: keys,
          preference: preference,
          lookUps: _lookUps,
          secondaryAddressFinder: _atDirectory(preference));
}

class Activate {
  final ActivateParams _params;

  final ActivateFlows _flows;

  final logger = AtSignLogger('Activate', loggingHandler: CLILoggingHandler())
    ..level = 'info';

  /// An activation running [_flows] with [_params]; [storage], for a test,
  /// replaces the store its client keeps.
  Activate(this._flows, this._params, {AtClientStorage Function()? storage})
    : _storageOverride = storage;

  final AtClientStorage Function()? _storageOverride;

  factory Activate.fromArgs(List<String> args) {
    if (args.isEmpty) {
      throw ArgumentError('At least one argument is required.');
    }
    return Activate(const ActivateFlows(), ActivateParams.fromArgs(args));
  }

  /// Entry point for the activate command
  Future<int> wrappedMain() async {
    _setLoggingLevel();

    switch (_params.type) {
      case ActivateType.cram:
        return await cramAuthenticate();
      case ActivateType.enroll:
        return await enroll();
    }
  }

  void _setLoggingLevel() {
    if (_params.verbose) {
      AtSignLogger.root_level = 'INFO';
    }
    if (_params.debug) {
      AtSignLogger.root_level = 'FINEST';
      logger.level = 'FINEST';
    }
  }

  /// The keyfile the activation or enrollment writes: the one `-t` named, or
  /// the atSign's default under the user's home.
  FileAtKeysIo _keys() => FileAtKeysIo(
      filePath: (_) =>
          _params.atKeysFilePath ??
          path.join(getHomeDirectory(throwIfNull: true)!, '.atsign', 'keys',
              '${_params.atsign}_key.atKeys'));

  AtClientPreference _preference() =>
      AtClientPreference(posture: withKems(_params.posture, _params.kems))
    ..rootDomain = _params.rootDomain
    ..namespace = _params.appName
    ..atClientParticulars = (AtClientParticulars()..appName = 'atsc.noports');

  /// The store a test supplied, else the atSign's store under
  /// `~/.atsign/at_onboarding_cli/storage`, which the client closes when it
  /// stops.
  AtClientStorage _storage() => _storageOverride?.call() ?? HiveAtClientStorage(
      atSign: _params.atsign,
      storagePath: path.join(getHomeDirectory(throwIfNull: true)!, '.atsign',
          'at_onboarding_cli', 'storage', _params.atsign, 'hive'),
      closedByClient: true);

  /// Activates a newly registered atSign with its CRAM secret, writing its
  /// keys to the keyfile. The client the activation opens is stopped once
  /// its post-quantum start-up has finished, waiting at most 30 seconds:
  /// this command wants the keys, not a session.
  ///
  /// Returns: 0 if activation succeeds, 1 in case of failure
  /// Throws: [ArgumentError] if cram credentials are missing
  Future<int> cramAuthenticate() async {
    if (_params.cramSecret == null) {
      throw ArgumentError('Cannot perform CRAM auth without secret');
    }
    logger.info('Activating atsign: ${_params.atsign}');

    _validateAndPrepareKeysFile();
    final preference = _preference();
    try {
      final client = await _flows.activate(_params.atsign,
          cramSecret: _params.cramSecret!,
          keys: _keys(),
          preference: preference,
          storage: _storage());
      await awaitStartupTail(client);
      await client.stop();
    } catch (e) {
      logger.shout('Activation Failed: $e');
      return 1;
    }
    logger.info('Activated');
    return 0;
  }

  /// Enrolls a new device using APKAM enrollment, writing its keys to the
  /// keyfile once the atSign's owner approves. A pending enrollment an
  /// earlier run submitted from the same keyfile is waited on again rather
  /// than repeated, whatever app and device it was filed under. The client
  /// the approval opens is stopped once its post-quantum start-up, which
  /// files the keys the approval conveyed into the keyfile, has finished,
  /// waiting at most 30 seconds.
  ///
  /// Requires [_params.otp] and [_params.device] to be set.
  /// Optionally uses [_params.atKeysFilePath] if provided.
  ///
  /// Returns: 0 once the enrollment is approved, 1 if it cannot be submitted
  /// or is not approved
  /// Throws: [ArgumentError] if otp is missing
  Future<int> enroll() async {
    if (_params.otp == null) {
      throw ArgumentError('Cannot create enrollment without otp');
    }
    final preference = _preference();
    var pending = await _flows.resumeEnrollment(_params.atsign,
        keys: _keys(), preference: preference);
    if (pending != null) {
      logger.info('Resuming enrollment ${pending.enrollmentId}, submitted '
          'earlier from this keyfile');
    } else {
      logger.info(
        'Creating new enrollment with deviceName: ${_params.deviceName}',
      );
      _validateAndPrepareKeysFile();
      try {
        pending = await _flows.enroll(_params.atsign,
            otp: _params.otp!,
            app: _params.appName,
            device: _params.deviceName!,
            namespaces: _params.namespaces,
            keys: _keys(),
            preference: preference);
      } on AtEnrollmentException catch (e) {
        logger.shout('Enrollment not submitted: ${e.message}');
        return 1;
      }
    }
    logger.info('Waiting for approval of enrollment ${pending.enrollmentId}');
    try {
      final client = await pending.client(preference, storage: _storage());
      await awaitStartupTail(client);
      await client.stop();
    } on AtEnrollmentException catch (e) {
      logger.shout('Enrollment not approved: ${e.message}');
      return 1;
    }
    logger.info('Enrolled');
    return 0;
  }

  /// Validates and prepares the atKeys file location before enrollment.
  ///
  /// This method checks if a keys file already exists at the target location
  /// and prompts the user to provide an alternate location if a file is found.
  /// This prevents accidentally overwriting existing authentication keys
  /// during enrollment.
  ///
  /// The validation flow:
  /// 1. If [_params.atKeysFilePath] is provided, checks that custom path
  /// 2. If a file exists at either location, prompts the user for an alternate
  ///    path and updates [_params.atKeysFilePath]
  /// 3. If no file exists, returns without modification
  ///
  /// TODO: Replace this with AtKeysFile collision handler from OnboardingCLI
  void _validateAndPrepareKeysFile() {
    if (_params.atKeysFilePath != null) {
      if (!File(_params.atKeysFilePath!).existsSync()) {
        return;
      } else {
        _params.atKeysFilePath = promptUser(
          'Please provide alternate location to store keyfile',
        );
        logger.info('Writing keys to ${_params.atKeysFilePath}');
      }
    }
    return;
  }

  @visibleForTesting
  File? getKeysFile() {
    final path = _params.atKeysFilePath;
    return path != null ? File(path) : null;
  }
}
