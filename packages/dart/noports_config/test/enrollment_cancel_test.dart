import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client_io.dart'
    show
        AtClientPreference,
        AtEnrollmentCancelledException,
        EnrollmentKeyExchangeMode,
        FileAtKeysIo,
        FixedSecondaryAddressFinder,
        PendingEnrollment,
        SigningAlgoType,
        WrittenAtKeysIo;
import 'package:at_commons/at_commons.dart' show AtRootDomain, Atsign;
import 'package:flutter_test/flutter_test.dart';
import 'package:noports_config/features/keys/cubit/enrollment_cubit.dart';
import 'package:noports_config/platform/daemon_paths.dart';
import 'package:noports_core/commands.dart' show ActivateFlows;

/// A request whose wait only ever ends by [cancel], standing in for the
/// SDK's: cancel leaves the keyfile as the SDK leaves it, a husk holding
/// neither keys nor a pending request.
class _FakePending extends PendingEnrollment {
  _FakePending(File dest, String atsign)
    : _file = dest,
      super(
        atSign: Atsign(atsign),
        enrollmentId: 'e-${_count++}',
        app: 'noports',
        device: 'pc',
        namespaces: const {},
        keys: FileAtKeysIo(filePath: (_) => dest.path),
        rootDomain: AtRootDomain.parse('root.atsign.org'),
        signingAlgo: SigningAlgoType.rsa2048,
        keyExchangeMode: EnrollmentKeyExchangeMode.legacy,
        lookUps:
            ({
              required atSign,
              required rootDomain,
              required authenticator,
              secondaryAddressFinder,
            }) => throw UnimplementedError('offline test'),
        secondaryAddressFinder: FixedSecondaryAddressFinder('localhost', 64),
      );

  static int _count = 0;
  final File _file;
  final _ended = Completer<void>();

  @override
  Future<void> awaitApproval({
    Duration retryInterval = const Duration(seconds: 10),
    int maxRetries = 180,
    Duration? approvalTimeout,
  }) async {
    await _ended.future;
    throw AtEnrollmentCancelledException('the wait was cancelled');
  }

  @override
  Future<void> cancel() async {
    // As the SDK: the pending keys leave the file, the file itself stays.
    _file.writeAsStringSync(
      '{"version":1,"atsign":"$atSign","keys":[],"enrollments":[]}',
    );
    if (!_ended.isCompleted) _ended.complete();
  }
}

/// Hands out [_FakePending]s the way the real flows hand out submissions,
/// writing the pending record the SDK would file in the keyfile.
class _FakeFlows extends ActivateFlows {
  const _FakeFlows();

  static final enrolls = <String>[];

  @override
  Future<PendingEnrollment?> resumeEnrollment(
    Atsign atsign, {
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
  }) async => null;

  @override
  Future<PendingEnrollment> enroll(
    Atsign atsign, {
    required String otp,
    required String app,
    required String device,
    required Map<String, String> namespaces,
    required WrittenAtKeysIo keys,
    required AtClientPreference preference,
  }) async {
    enrolls.add(otp);
    // The cubit hands the destination in as a FileAtKeysIo over one path.
    final file = File((keys as FileAtKeysIo).filePath!('$atsign'));
    file.writeAsStringSync(
      '{"version":1,"atsign":"$atsign","keys":[],'
      '"enrollments":[{"id":"pending"}]}',
    );
    return _FakePending(file, '$atsign');
  }
}

void main() {
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('np_cancel');
    _FakeFlows.enrolls.clear();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test(
    'a cancelled enrollment leaves nothing behind and can be retried',
    () async {
      final paths = DaemonPaths.forTest(
        configDir: Directory('${tmp.path}/etc'),
        binDir: Directory('${tmp.path}/bin'),
        userHomeDir: Directory('${tmp.path}/home'),
      );
      final cubit = EnrollmentCubit(
        rootDomain: 'root.atsign.org',
        paths: paths,
        flows: const _FakeFlows(),
      );
      final dest = paths.keysFileFor('@alice');

      Future<void> awaitStep(EnrollmentStep step) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (cubit.state.step != step) {
          expect(DateTime.now().isBefore(deadline), isTrue, reason: '$step');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      // Submit, wait, change of mind.
      final first = cubit.enroll(
        rawAtsign: 'alice',
        deviceName: 'pc',
        passcode: '1111',
      );
      await awaitStep(EnrollmentStep.awaitingApproval);
      expect(dest.existsSync(), isTrue, reason: 'the submission filed keys');
      await cubit.cancel();
      await first;
      expect(
        dest.existsSync(),
        isFalse,
        reason:
            'the husk the abandonment leaves would stop every retry at '
            '"keys already exist" and show the atsign as enrolled',
      );

      // The retry reaches a fresh submission rather than "already exist".
      final second = cubit.enroll(
        rawAtsign: 'alice',
        deviceName: 'pc',
        passcode: '2222',
      );
      await awaitStep(EnrollmentStep.awaitingApproval);
      expect(cubit.state.error, isNull);
      expect(_FakeFlows.enrolls, ['1111', '2222']);
      await cubit.cancel();
      await second;
      await cubit.close();
    },
  );
}
