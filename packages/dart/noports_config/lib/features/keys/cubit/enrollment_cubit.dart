import 'dart:io';

import 'package:at_auth/at_auth.dart'
    show
        AtEnrollmentApprovalTimeoutException,
        AtEnrollmentDeniedException,
        AtEnrollmentExpiredException;
import 'package:at_client/at_client_io.dart'
    show
        AtClientPreference,
        AtEnrollmentCancelledException,
        FileAtKeysIo,
        PendingEnrollment;
import 'package:at_commons/at_commons.dart'
    show
        AtEnrollmentException,
        AtEnrollmentRevokeException,
        AtRootDomain,
        Atsign;
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:noports_config/features/keys/keys_repository.dart';
import 'package:noports_config/platform/atsigns.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_config/platform/device_names.dart';
import 'package:noports_core/commands.dart'
    show
        ActivateFlows,
        defaultAppName,
        defaultEnrollingPosture,
        defaultEnrollmentNamespaces,
        withKems;
import 'package:noports_core/utils.dart' show PostQuantumOptions;

enum EnrollmentStep {
  enterDetails,
  submitting,
  awaitingApproval,
  creatingKeys,
  done,
}

class EnrollmentState extends Equatable {
  const EnrollmentState({
    this.step = EnrollmentStep.enterDetails,
    this.atsign = '',
    this.deviceName = '',
    this.enrollmentId,
    this.error,
    this.warning,
    this.keysFile,
  });

  final EnrollmentStep step;
  final String atsign;
  final String deviceName;
  final String? enrollmentId;
  final String? error;

  /// Something worth telling the user about an enrollment that still
  /// succeeded (the keys are on disk and usable).
  final String? warning;
  final File? keysFile;

  bool get busy =>
      step == EnrollmentStep.submitting ||
      step == EnrollmentStep.awaitingApproval ||
      step == EnrollmentStep.creatingKeys;

  EnrollmentState copyWith({
    EnrollmentStep? step,
    String? atsign,
    String? deviceName,
    String? enrollmentId,
    String? error,
    String? warning,
    File? keysFile,
    bool clearError = false,
    bool clearWarning = false,
  }) => EnrollmentState(
    step: step ?? this.step,
    atsign: atsign ?? this.atsign,
    deviceName: deviceName ?? this.deviceName,
    enrollmentId: enrollmentId ?? this.enrollmentId,
    error: clearError ? null : error ?? this.error,
    warning: clearWarning ? null : warning ?? this.warning,
    keysFile: keysFile ?? this.keysFile,
  );

  @override
  List<Object?> get props => [
    step,
    atsign,
    deviceName,
    enrollmentId,
    error,
    warning,
    keysFile?.path,
  ];
}

/// APKAM enrollment of this device: `noports activate` from the GUI.
///
/// Runs noports_core's [ActivateFlows], the same object the CLI runs, so
/// a device asks for the same app name and grants wherever it enrolls. The
/// passcode (OTP or PIN) comes from the NoPorts Desktop app's Authenticator
/// tab on the client, which also approves the request. The resulting
/// .atKeys file is written to the user's ~/.atsign/keys, and is never
/// written over an existing file.
class EnrollmentCubit extends Cubit<EnrollmentState> {
  EnrollmentCubit({
    required this.rootDomain,
    DaemonPaths? paths,
    ActivateFlows flows = const ActivateFlows(),
    this.retryInterval = const Duration(seconds: 10),
    this.maxRetries = 180,
  }) : _paths = paths,
       _flows = flows,
       super(const EnrollmentState());

  /// What `sshnpd` enrolls as; the approve command in the docs filters on
  /// these.
  static final appName = defaultAppName;
  static final namespaces = defaultEnrollmentNamespaces;

  /// As written in sshnpd.yaml, e.g. `root.atsign.org` or
  /// `proxy:host:port`.
  final String rootDomain;
  final Duration retryInterval;

  /// Consecutive failures to reach the atServer tolerated while waiting;
  /// the wait for a person to approve has no bound of its own.
  final int maxRetries;
  final DaemonPaths? _paths;
  final ActivateFlows _flows;

  /// The request in flight, so [cancel] can end its wait.
  PendingEnrollment? _pending;

  /// Where the request in flight files its keys, so [cancel] can clear
  /// away what its abandonment leaves there.
  File? _dest;
  bool _cancelled = false;

  DaemonPaths get paths => _paths ?? DaemonPaths.instance;

  Future<void> enroll({
    required String rawAtsign,
    required String deviceName,
    required String passcode,
  }) async {
    final atsign = Atsigns.normalize(rawAtsign);
    // As the daemon does with its own setting: snakify, then the pattern.
    final device = DeviceNames.snakify(deviceName);
    final code = passcode.trim();
    if (atsign == null) {
      emit(
        state.copyWith(
          error:
              '"${rawAtsign.trim()}" is not a valid atsign: '
              '${Atsigns.problem(rawAtsign)}',
        ),
      );
      return;
    }
    if (!DeviceNames.isValid(device)) {
      emit(
        state.copyWith(
          error: 'Device name "$device" is not allowed. ${DeviceNames.rule}',
        ),
      );
      return;
    }
    if (code.isEmpty) {
      emit(state.copyWith(error: 'The passcode is required.'));
      return;
    }
    _cancelled = false;
    emit(
      state.copyWith(
        step: EnrollmentStep.submitting,
        atsign: atsign,
        deviceName: device,
        clearError: true,
        clearWarning: true,
      ),
    );

    final dest = paths.keysFileFor(atsign);
    _dest = dest;
    // Which phase threw: filing the request, or waiting on its approval.
    // _dropStubAfter reads a plain AtEnrollmentException by this.
    var waiting = false;
    try {
      await dest.parent.create(recursive: true);
      final root = AtRootDomain.parse(rootDomain);
      // The device enrolls at the post-quantum posture with the default
      // KEMs, as `noports activate` does: the daemon this app configures
      // supports it, and its own start-up completes the post-quantum keys.
      final preference =
          AtClientPreference(
              posture: withKems(
                defaultEnrollingPosture,
                PostQuantumOptions.defaultKems,
              ),
            )
            ..rootDomain = root.rootDomain
            ..rootPort = root.rootPort;
      final keys = FileAtKeysIo(filePath: (_) => dest.path);
      final at = Atsign(atsign);

      // A keyfile holding a request submitted earlier is resumed rather
      // than repeated, whatever app and device it was filed under. Any
      // other existing keyfile is left alone: never overwrite a device's
      // keys.
      var pending = await _flows.resumeEnrollment(
        at,
        keys: keys,
        preference: preference,
      );
      if (pending == null && await dest.exists()) {
        throw StateError(
          'Keys for $atsign already exist at ${dest.path}. Not overwriting '
          'them. Use that file, or move it away first if this device really '
          'needs new keys.',
        );
      }
      pending ??= await _flows.enroll(
        at,
        otp: code,
        app: appName,
        device: device,
        namespaces: namespaces,
        keys: keys,
        preference: preference,
      );
      _pending = pending;
      if (_cancelled) {
        await pending.cancel();
        await _dropIfHusk(dest);
        return;
      }
      emit(
        state.copyWith(
          step: EnrollmentStep.awaitingApproval,
          enrollmentId: pending.enrollmentId,
        ),
      );

      // Approval completes the keys in the file; no client is opened since
      // the daemon, not this app, is what will use them.
      waiting = true;
      await pending.awaitApproval(
        retryInterval: retryInterval,
        maxRetries: maxRetries,
      );
      if (_cancelled) return;

      emit(state.copyWith(step: EnrollmentStep.creatingKeys));
      // The enrollment is complete and the keys are usable. A failure to
      // tighten the file's permissions must not read as a failed
      // enrollment: the keys are on disk, so a retry would only stop at
      // "keys already exist".
      String? warning;
      try {
        await KeysRepository.restrictPermissions(dest);
      } catch (e) {
        warning =
            'The keys are enrolled and ready to use, but restricting who '
            'can read ${dest.path} failed ($e). Tighten its permissions by '
            'hand.';
      }
      emit(
        state.copyWith(
          step: EnrollmentStep.done,
          keysFile: dest,
          warning: warning,
        ),
      );
    } catch (e) {
      if (_cancelled) return;
      await _dropStubAfter(e, dest, waiting: waiting);
      emit(
        state.copyWith(step: EnrollmentStep.enterDetails, error: _describe(e)),
      );
    } finally {
      _pending = null;
    }
  }

  /// The SDK records a submitted request in the keys file so it can be
  /// resumed. After a final outcome (denied, expired, revoked) that record
  /// is only a dead end: the next attempt would resume it and fail again
  /// at once. Remove it, unless the file holds real keys.
  ///
  /// The typed outcomes name themselves. A plain [AtEnrollmentException]
  /// from the approval wait ([waiting]) is two very different things: the
  /// atServer refusing in a way more polling cannot resolve (an enrollment
  /// revoked mid-wait), where the record is a dead end — and a failure
  /// AFTER the approval (reading the encryption keys back), where the file
  /// holds the approved enrollment's only keypair and deleting it orphans
  /// the enrollment. at_auth gives them no distinct types, so only the
  /// refusal's own sentence may drop the record, and anything unrecognised
  /// is kept: a kept dead stub costs a retry, a deleted live one costs the
  /// keys. From filing the request ([waiting] false) the outcome is still
  /// open — keep, as after a timeout, a failed cancellation, or a network
  /// error (the wait rethrows those raw).
  static Future<void> _dropStubAfter(
    Object error,
    File dest, {
    required bool waiting,
  }) async {
    final decided =
        error is AtEnrollmentDeniedException ||
        error is AtEnrollmentExpiredException ||
        error is AtEnrollmentRevokeException ||
        (waiting &&
            error is AtEnrollmentException &&
            error is! AtEnrollmentApprovalTimeoutException &&
            error is! AtEnrollmentCancelledException &&
            // at_auth 4.2.1 enrollment_handshake.dart; no type exists yet.
            error.message.toString().contains(
              'refused for a reason this wait cannot resolve',
            ));
    if (!decided) return;
    await _dropIfHusk(dest);
  }

  /// Deletes [dest] when it holds neither keys nor a pending request: the
  /// husk a denial, an expiry or a cancel leaves behind, which would make
  /// every later attempt stop at "keys already exist" and the Keys tab
  /// call the device enrolled. A readable keyfile and a passphrase
  /// protected one (which this app cannot read but the daemon, given the
  /// passphrase, can) are never touched.
  static Future<void> _dropIfHusk(File dest) async {
    try {
      if (KeysRepository.inspectSync(dest).status != KeysFileStatus.invalid) {
        return;
      }
      await dest.delete();
    } catch (_) {
      // Leave it; the keys tab reports what is there.
    }
  }

  /// Stop waiting and abandon the request: the wait ends, the pending keys
  /// are dropped from the file, and the file itself goes when that leaves
  /// it empty, so the next attempt starts clean. A later approval in
  /// NoPorts Desktop completes nothing here. The request itself stays on
  /// the atServer until the manager denies it or it expires.
  Future<void> cancel() async {
    _cancelled = true;
    final pending = _pending;
    if (pending != null) {
      try {
        await pending.cancel();
        final dest = _dest;
        if (dest != null) await _dropIfHusk(dest);
      } catch (_) {
        // The pending keys could not be removed; keep the file, which
        // still holds the request for the next attempt to resume.
      }
    }
  }

  static String describeError(Object e) => _describe(e);

  /// [_dropStubAfter], reachable from tests.
  static Future<void> dropStubAfter(
    Object error,
    File dest, {
    required bool waiting,
  }) => _dropStubAfter(error, dest, waiting: waiting);

  static String _describe(Object e) {
    // By type, not by words: "Permission denied" from the filesystem must
    // not read as a decision somebody made in NoPorts Desktop.
    if (e is AtEnrollmentDeniedException) {
      return 'The enrollment request was denied in NoPorts Desktop.';
    }
    var s = e.toString().replaceFirst(
      RegExp(r'^(\w*Exception|Bad state): '),
      '',
    );
    if (s.contains('CERTIFICATE_VERIFY_FAILED') ||
        s.contains('unable to get local issuer')) {
      return 'The secure connection to the atServer could not be verified '
          '(CERTIFICATE_VERIFY_FAILED). This machine is missing the root '
          'certificates that TLS needs: install the ca-certificates package '
          '(Linux) or check the system trust store, then try again.';
    }
    if (s.contains('HandshakeException')) {
      return 'The TLS handshake with the atServer failed: $s';
    }
    if (s.contains('AT0032') || s.contains('Another enrollment with id')) {
      final name = RegExp(r'device name: (\S+)').firstMatch(s)?.group(1);
      return 'A device called ${name ?? 'this'} is already enrolled for this '
          'atsign (for example from an earlier install). Use a different '
          'device name, or revoke the old enrollment from NoPorts Desktop\'s '
          'Authenticator tab and try again.';
    }
    if (s.contains('enrollment denied') || s.contains('enrollment_denied')) {
      return 'The enrollment request was denied in NoPorts Desktop.';
    }
    if (s.contains('otp') ||
        s.contains('OTP') ||
        s.contains('invalid passcode')) {
      return 'The passcode was not accepted. Copy a fresh OTP, or the PIN, from NoPorts Desktop\'s Authenticator tab.';
    }
    if (s.contains('timed out') ||
        s.contains('Timed out') ||
        s.contains('max retries')) {
      return 'Gave up waiting for approval. Approve the request in NoPorts Desktop and try again.';
    }
    return s;
  }
}
