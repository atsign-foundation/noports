import 'dart:async';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart' show getHomeDirectory;
import 'package:npe2e/client_binary.dart';
import 'package:npe2e/process_utils.dart';
import 'package:path/path.dart' as path;

typedef ApkamAtsign = ({String which, String atsign});

/// The posture of the enrollments released programs and C daemons read.
const String legacyPosture = 'legacy';

/// A second enrollment of each of [atsigns], for released programs and C
/// daemons to read, so no keyfile is read by both a v6 program and a release.
List<ApkamAtsign> legacyTwins(List<ApkamAtsign> atsigns) => [
  for (final ApkamAtsign entry in atsigns)
    (which: '${entry.which}_legacy', atsign: entry.atsign),
];

/// The keyfile at_activate approves, denies and revokes [atsign]'s
/// enrollments with: a copy, made once per run in [apkamKeysDirectory], of
/// the atSign's keyfile in `~/.atsign/keys`.
///
/// at_activate rewrites the keyfile it reads for NoPorts v6, so the original
/// stays legacy for the clients that prime shared keys.
File atActivateKeysFile({
  required final Directory apkamKeysDirectory,
  required final String atsign,
}) {
  final File copy = File(
    path.join(apkamKeysDirectory.path, '$atsign.at_activate.atKeys'),
  );
  if (!copy.existsSync()) {
    File(
      path.join(getHomeDirectory()!, '.atsign', 'keys', '${atsign}_key.atKeys'),
    ).copySync(copy.path);
  }
  return copy;
}

String getApkamDeviceName({
  required final String which,
  required final String testRunId,
}) {
  return '${which}_$testRunId';
}

String getApkamKeysFilePath({
  required final Directory apkamKeysDirectory,
  required final String atsign,
  required final String apkamApp,
  required final String apkamDeviceName,
}) {
  return path.join(
    apkamKeysDirectory.path,
    '$atsign.$apkamApp.$apkamDeviceName.atKeys',
  );
}

/// How long at_activate's conveyor may take to say the atSign's keys are
/// published and held.
const Duration _conveyorReadyWithin = Duration(seconds: 90);

/// at_activate's conveyor, running on an atSign's [atActivateKeysFile].
class Conveyor {
  Conveyor._(this._process);

  final ProcessOutputCapture _process;

  /// Stops the conveyor, and answers its exit code, or -1 once it is killed.
  Future<int> stop() async {
    _process.process.kill(ProcessSignal.sigint);
    return _process.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        _process.process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }
}

/// Starts at_activate's conveyor on [atsign]'s [atActivateKeysFile], and
/// waits until it says the atSign's post-quantum keys are published and held.
///
/// While it runs it sends the private halves of those keys to each
/// enrollment of [atsign] that asks for them, so when it starts before any
/// other enrollment of [atsign] runs NoPorts v6, the keys every enrollment
/// seals to belong to an enrollment the run never revokes.
Future<Conveyor> startConveyor({
  required final ClientBinary atActivateClientBinary,
  required final String atsign,
  required final String rootDomain,
  required final Directory apkamKeysDirectory,
}) async {
  final File keys = atActivateKeysFile(
    apkamKeysDirectory: apkamKeysDirectory,
    atsign: atsign,
  );
  final ProcessOutputCapture process = await startCommandWithCapture(
    atActivateClientBinary.file.path,
    ['conveyor', '-a', atsign, '-r', rootDomain, '-k', keys.path],
    stdoutLogFile: File('${keys.path}.conveyor.stdout.log'),
    stderrLogFile: File('${keys.path}.conveyor.stderr.log'),
  );
  final Conveyor conveyor = Conveyor._(process);
  final DateTime giveUpAt = DateTime.now().add(_conveyorReadyWithin);
  bool exited = false;
  unawaited(process.exitCode.then((_) => exited = true));
  while (!process.stdout.contains('Ready: ') &&
      !exited &&
      DateTime.now().isBefore(giveUpAt)) {
    await Future.delayed(const Duration(milliseconds: 250));
  }
  if (!process.stdout.contains('Ready: ')) {
    final int exitCode = await conveyor.stop();
    throw Exception(
      'at_activate conveyor did not publish $atsign\'s keys within '
      '${_conveyorReadyWithin.inSeconds}s (exit $exitCode):\n'
      '${process.stdout}\n${process.stderr}',
    );
  }
  return conveyor;
}

/// Enrols an APKAM keyfile for [atsign] with access to [namespaces], and
/// approves it.
Future<File> setUpApkamKeyForAtsign({
  required final ClientBinary atActivateClientBinary,
  required final String atsign,
  required final String which,
  required final String rootDomain,
  required final Directory apkamKeysDirectory,
  required final String testRunId,
  required final String apkamApp,
  final String namespaces = 'sshnp:rw,sshrvd:rw',
  final String? posture,
}) async {
  await _validateApkamSetupInputs(
    atActivateClientBinary: atActivateClientBinary,
    apkamKeysDirectory: apkamKeysDirectory,
  );
  final List<String> postureArgs = posture == null
      ? const []
      : ['--posture', posture];

  final String apkamDeviceName = getApkamDeviceName(
    which: which,
    testRunId: testRunId,
  );
  final List<String> approverKeysArgs = [
    '-k',
    atActivateKeysFile(
      apkamKeysDirectory: apkamKeysDirectory,
      atsign: atsign,
    ).path,
  ];

  final ProcessResult revokeProcess = await runCommand(
    atActivateClientBinary.file.path,
    [
      'revoke',
      '-a',
      atsign,
      '-r',
      rootDomain,
      '--arx',
      apkamApp,
      '--drx',
      apkamDeviceName,
      ...approverKeysArgs,
    ],
  );
  if (revokeProcess.exitCode != 0) {
    print('Error revoking $atsign: ${revokeProcess.stderr}');
    throw Exception('Error revoking $atsign: ${revokeProcess.stderr}');
  }

  final ProcessResult denyProcessResult = await runCommand(
    atActivateClientBinary.file.path,
    [
      'deny',
      '-a',
      atsign,
      '-r',
      rootDomain,
      '--arx',
      apkamApp,
      '--drx',
      apkamDeviceName,
      ...approverKeysArgs,
    ],
  );
  if (denyProcessResult.exitCode != 0) {
    print('Error denying $atsign: ${denyProcessResult.stderr}');
    throw Exception('Error denying $atsign: ${denyProcessResult.stderr}');
  }

  final ProcessResult otpProcess = await runCommand(
    atActivateClientBinary.file.path,
    ['otp', '-a', atsign, '-r', rootDomain, ...approverKeysArgs],
  );
  if (otpProcess.exitCode != 0) {
    print('Error generating OTP for $atsign: ${otpProcess.stderr}');
    throw Exception('Error generating OTP for $atsign: ${otpProcess.stderr}');
  }
  final String otp = otpProcess.stdout.toString().trim();

  final String apkamKeysPath = getApkamKeysFilePath(
    apkamKeysDirectory: apkamKeysDirectory,
    atsign: atsign,
    apkamApp: apkamApp,
    apkamDeviceName: apkamDeviceName,
  );

  final ProcessOutputCapture enrollCapture = await startCommandWithCapture(
    atActivateClientBinary.file.path,
    [
      'enroll',
      '-a',
      atsign,
      '-s',
      otp,
      '-p',
      apkamApp,
      '-k',
      apkamKeysPath,
      '-d',
      apkamDeviceName,
      '-r',
      rootDomain,
      '-n',
      namespaces,
      ...postureArgs,
    ],
    stdoutLogFile: File('$apkamKeysPath.enroll.stdout.log'),
    stderrLogFile: File('$apkamKeysPath.enroll.stderr.log'),
  );

  sleep(const Duration(seconds: 3));

  final ProcessResult approveProcess = await runCommand(
    atActivateClientBinary.file.path,
    [
      'approve',
      '-a',
      atsign,
      '--arx',
      apkamApp,
      '--drx',
      apkamDeviceName,
      '-r',
      rootDomain,
      ...postureArgs,
      ...approverKeysArgs,
    ],
  );
  if (approveProcess.exitCode != 0) {
    print('Error approving $atsign: ${approveProcess.stderr}');
    throw Exception('Error approving $atsign: ${approveProcess.stderr}');
  }

  final int enrollProcessExitCode = await enrollCapture.exitCode;
  if (enrollProcessExitCode != 0) {
    print('Error enrolling $atsign: ${enrollCapture.stderr}');
    throw Exception('Error enrolling $atsign: ${enrollCapture.stderr}');
  }

  final File apkamKeysFile = File(apkamKeysPath);
  if (!(await apkamKeysFile.exists())) {
    throw Exception(
      'Error: apkam keys file was not created for $atsign at expected path: $apkamKeysPath',
    );
  }

  // NOTE at_activate writes keyfiles owner-only, and the containers that mount
  // this one run as a different user.
  final ProcessResult chmodProcess = await runCommand('chmod', [
    '644',
    apkamKeysPath,
  ]);
  if (chmodProcess.exitCode != 0) {
    throw Exception(
      'Error making $apkamKeysPath readable: ${chmodProcess.stderr}',
    );
  }

  return apkamKeysFile;
}

/// Revokes the enrollment [setUpApkamKeyForAtsign] makes for each of
/// [atsigns] in this run. A failure is reported rather than thrown, so it
/// cannot mask the run's own result.
Future<void> revokeApkamKeys({
  required final ClientBinary atActivateClientBinary,
  required final List<ApkamAtsign> atsigns,
  required final String rootDomain,
  required final String testRunId,
  required final String apkamApp,
  required final Directory apkamKeysDirectory,
}) async {
  for (final ApkamAtsign entry in atsigns) {
    final String apkamDeviceName = getApkamDeviceName(
      which: entry.which,
      testRunId: testRunId,
    );
    final ProcessResult revokeProcess = await runCommand(
      atActivateClientBinary.file.path,
      [
        'revoke',
        '-a',
        entry.atsign,
        '-r',
        rootDomain,
        '--arx',
        apkamApp,
        '--drx',
        apkamDeviceName,
        '-k',
        atActivateKeysFile(
          apkamKeysDirectory: apkamKeysDirectory,
          atsign: entry.atsign,
        ).path,
      ],
    );
    if (revokeProcess.exitCode == 0) {
      print('Revoked $apkamApp $apkamDeviceName for ${entry.atsign}');
    } else {
      print(
        'Warning: could not revoke $apkamApp $apkamDeviceName for '
        '${entry.atsign}: ${revokeProcess.stderr}',
      );
    }
  }
}

/// The enrollments a run has made, to revoke once it is over: each carries
/// sshnp and sshrvd access for its atSign, so none should outlive the run.
class ApkamRevocations {
  final List<Future<void> Function()> _revocations = [];

  /// Registers the enrollments [setUpApkamKeys] is about to make for
  /// [atsigns], before it makes them, so a setup that fails part way is
  /// revoked too.
  void add({
    required final ClientBinary atActivateClientBinary,
    required final List<ApkamAtsign> atsigns,
    required final String rootDomain,
    required final String testRunId,
    required final String apkamApp,
    required final Directory apkamKeysDirectory,
  }) {
    _revocations.add(
      () => revokeApkamKeys(
        atActivateClientBinary: atActivateClientBinary,
        atsigns: atsigns,
        rootDomain: rootDomain,
        testRunId: testRunId,
        apkamApp: apkamApp,
        apkamKeysDirectory: apkamKeysDirectory,
      ),
    );
  }

  /// Revokes every enrollment registered with [add].
  Future<void> revokeAll() async {
    for (final Future<void> Function() revoke in _revocations) {
      await revoke();
    }
  }
}

Future<Map<String, File>> setUpApkamKeys({
  required final ClientBinary atActivateClientBinary,
  required final List<ApkamAtsign> atsigns,
  required final String rootDomain,
  required final Directory apkamKeysDirectory,
  required final String testRunId,
  required final String apkamApp,
}) async {
  await _validateApkamSetupInputs(
    atActivateClientBinary: atActivateClientBinary,
    apkamKeysDirectory: apkamKeysDirectory,
  );

  final Map<String, File> result = {};
  for (final ApkamAtsign entry in atsigns) {
    final File apkamKeysFile = await setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivateClientBinary,
      atsign: entry.atsign,
      which: entry.which,
      rootDomain: rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: apkamApp,
    );

    result[entry.atsign] = apkamKeysFile;
  }
  return result;
}

/// As [setUpApkamKeys], all at once, enrolling each atSign [postures] names
/// with that `--posture` and every other with none.
Future<Map<String, File>> setUpApkamKeysParallel({
  required final ClientBinary atActivateClientBinary,
  required final List<ApkamAtsign> atsigns,
  required final String rootDomain,
  required final Directory apkamKeysDirectory,
  required final String testRunId,
  required final String apkamApp,
  final Map<String, String> postures = const {},
}) async {
  await _validateApkamSetupInputs(
    atActivateClientBinary: atActivateClientBinary,
    apkamKeysDirectory: apkamKeysDirectory,
  );

  final List<Future<(String, File)>> futures = atsigns.map((entry) {
    return setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivateClientBinary,
      atsign: entry.atsign,
      which: entry.which,
      rootDomain: rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: apkamApp,
      posture: postures[entry.atsign],
    ).then((file) => (entry.atsign, file));
  }).toList();

  final List<(String, File)> results = await Future.wait(futures);

  return Map.fromEntries(results.map((entry) => MapEntry(entry.$1, entry.$2)));
}

/// As [setUpApkamKeysParallel], for the [legacyTwins] of [atsigns], each at
/// [legacyPosture]; keyed by atSign.
Future<Map<String, File>> setUpLegacyApkamKeysParallel({
  required final ClientBinary atActivateClientBinary,
  required final List<ApkamAtsign> atsigns,
  required final String rootDomain,
  required final Directory apkamKeysDirectory,
  required final String testRunId,
  required final String apkamApp,
}) => setUpApkamKeysParallel(
  atActivateClientBinary: atActivateClientBinary,
  atsigns: legacyTwins(atsigns),
  rootDomain: rootDomain,
  apkamKeysDirectory: apkamKeysDirectory,
  testRunId: testRunId,
  apkamApp: apkamApp,
  postures: {
    for (final ApkamAtsign entry in atsigns) entry.atsign: legacyPosture,
  },
);

Future<void> _validateApkamSetupInputs({
  required final ClientBinary atActivateClientBinary,
  required final Directory apkamKeysDirectory,
}) async {
  if (atActivateClientBinary.binaryType != ClientBinaryType.at_activate) {
    throw ArgumentError('atActivateClientBinary must be of type at_activate');
  }

  if (!(await atActivateClientBinary.exists())) {
    throw ArgumentError(
      'atActivateClientBinary does not exist at path: ${atActivateClientBinary.file.path}',
    );
  }

  if (!(await apkamKeysDirectory.exists())) {
    throw ArgumentError(
      'apkamKeysDirectory does not exist at path: ${apkamKeysDirectory.path}',
    );
  }
}
