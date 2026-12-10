import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart' show getHomeDirectory;
import 'package:npe2e/apkam_setup.dart';
import 'package:npe2e/client_binary.dart';
import 'package:npe2e/client_binary_utils.dart';
import 'package:npe2e/core_tests/core_tests_docker_utils.dart'
    show ensureDockerDaemonsBuiltParallel;
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/docker_utils.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/process_utils.dart';
import 'package:npe2e/relay_tests/isolation.dart'
    show isProductionAtDirectory, productionAtDirectory;
import 'package:npe2e/revocation_tests/revocation_tests_params.dart';
import 'package:npe2e/revocation_tests/stops_at_once.dart';
import 'package:npe2e/revocation_tests/tunnel_check.dart';
import 'package:npe2e/transcript.dart';
import 'package:npe2e/utils.dart';
import 'package:path/path.dart' as path;

const String revocationTestsApkamApp = 'npe2e_revocation';

/// The phrase every daemon and srvd logs when it ends a session because the
/// signing key behind it has been withdrawn
const String _withdrawnLogPhrase = 'has been withdrawn to r.__e';

/// The title of the scenario in
/// `features/sshnpd/unverifiable_enrollment_signature.feature` that the pack
/// proves with a C daemon that cannot check a v6 client's signature, word for
/// word.
const String uncheckableSignatureRefusedTitle =
    'The daemon that requires enrollment signatures refuses one it cannot '
    'verify';

/// What such a daemon says, to the client and in its log, when it refuses a
/// request whose signature it cannot verify.
const String uncheckableSignaturePhrase =
    'Could not check the enrollment signature: this daemon verifies rsa2048 '
    'enrollment signatures only';

/// How often the daemons and srvd under test check signing keys, in seconds
const int _keyCheckSecs = 3;


/// Runs the revocation tests: for each daemon version, a session ends once
/// its client's enrollment is revoked while a session of another enrollment
/// carries on, and an unsigned request is refused under
/// --require-enrollment-signature, as is a v6 client's by a C daemon that
/// cannot check its signature; and srvd ends an ESCR session once its
/// client's enrollment is revoked. Revokes the run's enrollments and stops
/// what it started, however it ends. Returns whether every test passed.
Future<bool> revocationTests(RevocationTestsParams params) async {
  final ApkamRevocations revocations = ApkamRevocations();
  final _Started started = _Started();
  try {
    return await _revocationTests(params, revocations, started);
  } finally {
    await started.stopAll();
    await revocations.revokeAll();
  }
}

/// What the run started, to stop once it is over
class _Started {
  final List<DockerInstance> containers = [];
  Process? srvd;
  Conveyor? conveyor;

  Future<void> stopAll() async {
    await conveyor?.stop();
    srvd?.kill();
    await srvd?.exitCode.timeout(const Duration(seconds: 10), onTimeout: () {
      srvd?.kill(ProcessSignal.sigkill);
      return -1;
    });
    for (final DockerInstance container in containers) {
      await container.stop();
    }
  }
}

/// One enrollment of the client atSign, made for one test
class _Enrollment {
  _Enrollment(this.which, this.keysFile);

  final String which;
  final File keysFile;
}

/// A daemon container and the log it writes for its whole life
class _Daemon {
  _Daemon(this.deviceName, this.version, this.container);

  final String deviceName;
  final NoPortsVersion version;
  final DockerInstance container;

  String get log =>
      '${container.stdoutLogFile?.readAsStringSync() ?? ''}'
      '${container.stderrLogFile?.readAsStringSync() ?? ''}';
}

class _Context {
  _Context({
    required this.params,
    required this.testRunId,
    required this.transcript,
    required this.logsDirectory,
    required this.apkamKeysDirectory,
    required this.npt,
    required this.unsignedNpt,
    required this.releasedNpt,
    required this.atActivate,
    required this.srvdLog,
  });

  final RevocationTestsParams params;
  final String testRunId;
  final Transcript transcript;
  final Directory logsDirectory;
  final Directory apkamKeysDirectory;
  final ClientBinary npt;
  final ClientBinary unsignedNpt;
  final ClientBinary releasedNpt;
  final ClientBinary atActivate;
  final File srvdLog;
}

Future<bool> _revocationTests(
  RevocationTestsParams params,
  ApkamRevocations revocations,
  _Started started,
) async {
  if (isProductionAtDirectory(params.rootDomain)) {
    throw ArgumentError(
      'root-domain must not be the production atDirectory $productionAtDirectory',
    );
  }
  final String testRunId =
      params.testRunId ?? await getShortenedGitCommitHash();
  final Directory baseDirectory = Directory(
    path.join(params.baseDirectory, testRunId),
  );
  final Directory apkamKeysDirectory = Directory(
    path.join(baseDirectory.path, 'apkamKeys'),
  );
  final Directory logsDirectory = Directory(
    path.join(baseDirectory.path, 'logs'),
  );
  final Directory daemonLogsDirectory = Directory(
    path.join(logsDirectory.path, 'daemons'),
  );
  final Directory binariesDirectory = Directory(
    path.join(baseDirectory.path, 'binaries'),
  );
  for (final Directory d in [
    apkamKeysDirectory,
    daemonLogsDirectory,
    binariesDirectory,
  ]) {
    await ensureDirectoryExists(d);
  }
  final File transcriptFile = File(
    path.join(logsDirectory.path, 'npe2e_revocation_transcript.log'),
  );
  if (await transcriptFile.exists()) {
    await transcriptFile.delete();
  }
  final Transcript transcript = Transcript(
    tag: 'revocation_$testRunId',
    file: transcriptFile,
  );

  final List<NoPortsVersion> daemonVersions = params.daemonVersions
      .split(',')
      .map((v) => NoPortsVersion.fromLanguageVersionString(v.trim()))
      .toList();
  final NoPortsVersion current = NoPortsVersion(
    language: Language.dart,
    version: 'current',
  );
  final NoPortsVersion unsignedVersion =
      NoPortsVersion.fromLanguageVersionString(params.unsignedClientVersion);
  final NoPortsVersion releasedVersion =
      NoPortsVersion.fromLanguageVersionString(params.releasedVersion);
  NoPortsVersion signedClientFor(NoPortsVersion daemon) =>
      daemonVerifiesEnrollmentSignature(current, daemon)
      ? current
      : releasedVersion;

  transcript.section('Setting up');
  final Future<List<ClientBinary>> binariesFuture = fetchClientBinariesParallel(
    // NOTE: npt -x forks the srv beside it
    clientBinariesToDownload: [
      (current, ClientBinaryType.npt),
      (current, ClientBinaryType.srv),
      (current, ClientBinaryType.at_activate),
      (current, ClientBinaryType.srvd),
      (unsignedVersion, ClientBinaryType.npt),
      (unsignedVersion, ClientBinaryType.srv),
      (releasedVersion, ClientBinaryType.npt),
      (releasedVersion, ClientBinaryType.srv),
    ],
    binariesDirectory: binariesDirectory,
  );
  final Future<List<DockerImage>> imagesFuture =
      ensureDockerDaemonsBuiltParallel(
        daemonVersions: {...daemonVersions, current, releasedVersion}.toList(),
      );
  final List<ClientBinary> binaries = await binariesFuture;
  ClientBinary binary(NoPortsVersion v, ClientBinaryType t) => binaries
      .firstWhere((b) => b.binaryType == t && b.noPortsVersion == v);
  final ClientBinary atActivate = binary(current, ClientBinaryType.at_activate);

  // NOTE: one enrollment at a time, since several are of one atSign and each
  // is approved with that atSign's keys
  Future<File> enroll(
    String which,
    String atsign, {
    required NoPortsVersion reader,
  }) async {
    revocations.add(
      atActivateClientBinary: atActivate,
      atsigns: [(which: which, atsign: atsign)],
      rootDomain: params.rootDomain,
      testRunId: testRunId,
      apkamApp: revocationTestsApkamApp,
      apkamKeysDirectory: apkamKeysDirectory,
    );
    transcript.info('Enrolling $which for $atsign');
    return setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivate,
      atsign: atsign,
      which: which,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: revocationTestsApkamApp,
      posture: runsNoPortsV6(reader) ? null : legacyPosture,
    );
  }

  started.conveyor = await startConveyor(
    atActivateClientBinary: atActivate,
    atsign: params.clientAtsign,
    rootDomain: params.rootDomain,
    apkamKeysDirectory: apkamKeysDirectory,
  );
  final File daemonKeys = await enroll(
    'daemon',
    params.daemonAtsign,
    reader: current,
  );
  final File legacyDaemonKeys = await enroll(
    'daemon_legacy',
    params.daemonAtsign,
    reader: releasedVersion,
  );
  final Map<String, _Enrollment> enrollments = {};
  Future<_Enrollment> clientEnrollment(
    String which,
    NoPortsVersion reader,
  ) async => enrollments[which] = _Enrollment(
    which,
    await enroll(which, params.clientAtsign, reader: reader),
  );
  for (final NoPortsVersion v in daemonVersions) {
    final String l = _short(v);
    await clientEnrollment('rv_$l', signedClientFor(v));
    await clientEnrollment('kp_$l', signedClientFor(v));
    await clientEnrollment('sg_$l', signedClientFor(v));
    await clientEnrollment('us_$l', unsignedVersion);
  }
  await clientEnrollment('rv_relay', current);
  await clientEnrollment('kp_relay', current);
  await clientEnrollment('v6', current);
  await clientEnrollment('v5', releasedVersion);
  await clientEnrollment('rf', releasedVersion);

  final List<DockerImage> images = await imagesFuture;
  final List<String> addHostArgs = hostGatewayAddHostArgs();
  Future<_Daemon> startDaemon(
    NoPortsVersion version,
    String suffix,
    String flags, {
    bool allowLegacyEncryption = true,
  }) async {
    final DockerImage image = images.firstWhere(
      (i) => i.language == version.language && i.tag == version.version,
    );
    final String deviceName = '${testRunId}_${suffix}_${_short(version)}';
    final File keys = keyfileFor(
      version,
      v6: daemonKeys,
      legacy: legacyDaemonKeys,
    );
    final String keysInContainer =
        '$containerKeysDirectory/${path.basename(keys.path)}';
    final List<String> legacyEncryption = allowLegacyEncryption
        ? legacyEncryptionArgs(version)
        : const [];
    final DockerInstance container = await runDockerInstance(
      dockerImage: image,
      testRunId: testRunId,
      logsDirectory: daemonLogsDirectory,
      uniqueIdentifier: '_rv_$suffix',
      entrypoint: [
        '/bin/bash',
        '-c',
        'sudo service ssh start && /usr/local/bin/sshnpd'
            ' -a ${params.daemonAtsign} -m ${params.clientAtsign}'
            ' -k $keysInContainer --root-domain ${params.rootDomain}'
            ' -d $deviceName -v $flags ${legacyEncryption.join(' ')}',
      ],
      volumeMappings: [keyfileVolume(keys)],
      additionalDockerArgs: addHostArgs,
    );
    started.containers.add(container);
    return _Daemon(deviceName, version, container);
  }

  final Map<String, _Daemon> daemons = {};
  for (final NoPortsVersion v in daemonVersions) {
    final String l = _short(v);
    daemons['dc_$l'] = await startDaemon(
      v,
      'dc',
      '--client-key-check-secs $_keyCheckSecs',
    );
    daemons['rq_$l'] = await startDaemon(
      v,
      'rq',
      '--require-enrollment-signature',
    );
  }
  daemons['rc'] = await startDaemon(current, 'rc', '--client-key-check-secs 0');
  daemons['v5'] = await startDaemon(
    releasedVersion,
    'v5',
    '--require-enrollment-signature',
  );
  daemons['v6'] = await startDaemon(current, 'v6', '');
  daemons['nf'] = await startDaemon(
    current,
    'nf',
    '',
    allowLegacyEncryption: false,
  );
  for (final _Daemon d in daemons.values) {
    if (!await _waitForLog(() => d.log, daemonReadyLine(d.version), 60)) {
      transcript.error('Daemon ${d.deviceName} did not start:\n${d.log}');
      return false;
    }
  }

  final File srvdLog = File(path.join(logsDirectory.path, 'srvd.log'));
  final IOSink srvdSink = srvdLog.openWrite();
  final ClientBinary srvdBinary = binary(current, ClientBinaryType.srvd);
  // NOTE: srvd rewrites the keyfile it reads, so it reads a copy of the relay
  // atSign's own
  final File srvdKeys = File(
    path.join(
      getHomeDirectory()!,
      '.atsign',
      'keys',
      '${params.relayAtsign}_key.atKeys',
    ),
  ).copySync(
    path.join(apkamKeysDirectory.path, '${params.relayAtsign}.srvd.atKeys'),
  );
  final List<String> srvdArgs = [
    '-a',
    params.relayAtsign,
    '-k',
    srvdKeys.path,
    '--root-domain',
    params.rootDomain,
    '--ip',
    params.relayHost,
    '--signing-key-check-secs',
    '$_keyCheckSecs',
    '-v',
    ...legacyEncryptionArgs(current),
  ];
  transcript.command(srvdBinary.file.path, srvdArgs);
  final Process srvd = await Process.start(srvdBinary.file.path, srvdArgs);
  started.srvd = srvd;
  srvd.stdout.listen(srvdSink.add);
  srvd.stderr.listen(srvdSink.add);
  if (!await _waitForLog(
    () => srvdLog.existsSync() ? srvdLog.readAsStringSync() : '',
    'monitor started',
    60,
  )) {
    transcript.error('srvd did not start');
    return false;
  }

  final _Context context = _Context(
    params: params,
    testRunId: testRunId,
    transcript: transcript,
    logsDirectory: logsDirectory,
    apkamKeysDirectory: apkamKeysDirectory,
    npt: binary(current, ClientBinaryType.npt),
    unsignedNpt: binary(unsignedVersion, ClientBinaryType.npt),
    releasedNpt: binary(releasedVersion, ClientBinaryType.npt),
    atActivate: atActivate,
    srvdLog: srvdLog,
  );
  ClientBinary nptFor(NoPortsVersion v) =>
      runsNoPortsV6(v) ? context.npt : context.releasedNpt;

  final List<(String, bool)> results = [];
  results.add((
    '11. A v6 client seals its session traffic to a v6 daemon\'s device key'
        ' (npt, wide daemon), the client strict and the daemon without the'
        ' flag',
    await _sessionCarriesData(
      context,
      tag: 's11',
      npt: context.npt,
      nptArgs: const [strictClientOption],
      deviceName: daemons['nf']!.deviceName,
      keys: enrollments['v6']!.keysFile,
    ),
  ));

  results.add((
    '33. A v6 npt opens a session by default to a'
        ' ${releasedVersion.version} daemon that requires enrollment'
        ' signatures',
    await _sessionCarriesData(
      context,
      tag: 's33',
      npt: context.npt,
      nptArgs: const [],
      deviceName: daemons['v5']!.deviceName,
      keys: enrollments['v6']!.keysFile,
      says: wentLegacyWords,
    ),
  ));
  results.add((
    '12b. A v6 client whose keyfile a v6 program has already replaced still'
        ' reaches a v5 daemon: npt, ${releasedVersion.version} daemon started'
        ' with --require-enrollment-signature',
    await _sessionCarriesData(
          context,
          tag: 's12b_replace',
          npt: context.npt,
          nptArgs: const [],
          deviceName: daemons['v5']!.deviceName,
          keys: enrollments['rf']!.keysFile,
        ) &&
        await _sessionCarriesData(
          context,
          tag: 's12b',
          npt: context.npt,
          nptArgs: const [],
          deviceName: daemons['v5']!.deviceName,
          keys: enrollments['rf']!.keysFile,
          says: wentLegacyWords,
        ),
  ));
  results.add((
    '34. A ${releasedVersion.version} npt opens a session to a v6 daemon'
        ' with the flag',
    await _sessionCarriesData(
      context,
      tag: 's34',
      npt: context.releasedNpt,
      nptArgs: const [],
      deviceName: daemons['v6']!.deviceName,
      keys: enrollments['v5']!.keysFile,
    ),
  ));
  results.add((
    '35. A strict v6 npt tells the user how to reach a'
        ' ${releasedVersion.version} daemon',
    await _stopsAtOnceSayingHow(
      context,
      tag: 's35',
      deviceName: daemons['v5']!.deviceName,
      keys: enrollments['v6']!.keysFile,
    ),
  ));
  for (final NoPortsVersion v in daemonVersions) {
    final String l = _short(v);
    final _Daemon daemon = daemons['dc_$l']!;
    final NoPortsVersion client = signedClientFor(v);
    results.add((
      'daemon ${v.language.name}:${v.version} ends a revoked client\'s session'
          ' (client ${client.language.name}:${client.version})',
      await _sessionEndsOnRevocation(
        context,
        tag: 'dc_$l',
        npt: nptFor(client),
        nptArgs: legacyEncryptionArgs(client),
        deviceName: daemon.deviceName,
        revoked: enrollments['rv_$l']!,
        kept: enrollments['kp_$l']!,
        relayAuthMode: 'payload',
        endedByLog: () => daemon.log,
        endedBy: 'the daemon',
      ),
    ));
    results.add((
      'daemon ${v.language.name}:${v.version} refuses an unsigned request'
          ' under --require-enrollment-signature'
          ' (signed client ${client.language.name}:${client.version})',
      await _unsignedRefused(
        context,
        tag: 'rq_$l',
        signedNpt: nptFor(client),
        signedNptArgs: legacyEncryptionArgs(client),
        deviceName: daemons['rq_$l']!.deviceName,
        signed: enrollments['sg_$l']!,
        unsigned: enrollments['us_$l']!,
      ),
    ));
  }
  for (final NoPortsVersion v in daemonVersions) {
    if (daemonVerifiesEnrollmentSignature(current, v) ||
        !clientReachesDaemon(current, v)) {
      continue;
    }
    final _Daemon daemon = daemons['rq_${_short(v)}']!;
    results.add((
      '$uncheckableSignatureRefusedTitle: v6 npt, daemon'
          ' ${v.language.name}:${v.version}',
      await _uncheckableSignatureRefused(
        context,
        tag: 'uc_${_short(v)}',
        daemon: daemon,
        keys: enrollments['v6']!.keysFile,
      ),
    ));
  }
  results.add((
    'srvd ends a revoked client\'s ESCR session',
    await _sessionEndsOnRevocation(
      context,
      tag: 'rc',
      npt: context.npt,
      nptArgs: legacyEncryptionArgs(current),
      deviceName: daemons['rc']!.deviceName,
      revoked: enrollments['rv_relay']!,
      kept: enrollments['kp_relay']!,
      relayAuthMode: 'escr',
      endedByLog: () => srvdLog.readAsStringSync(),
      endedBy: 'srvd',
    ),
  ));
  transcript.section('Results');
  for (final (String name, bool passed) in results) {
    passed ? transcript.ok('PASS $name') : transcript.error('FAIL $name');
  }
  return results.every((r) => r.$2);
}

/// A short, device-name-safe label for [v], e.g. "dc" for d:current
String _short(NoPortsVersion v) =>
    '${v.language.name.substring(0, 1)}'
    '${v.version == 'current' ? 'c' : v.version.replaceAll(RegExp('[^0-9]'), '')}';

Future<bool> _waitForLog(
  String Function() log,
  String phrase,
  int seconds,
) async {
  final DateTime giveUpAt = DateTime.now().add(Duration(seconds: seconds));
  while (DateTime.now().isBefore(giveUpAt)) {
    if (log().contains(phrase)) {
      return true;
    }
    await Future.delayed(const Duration(milliseconds: 500));
  }
  return false;
}

/// The args that start an npt tunnel to [deviceName]'s sshd with the client
/// keys in [keys], per [params], with npt told to listen where the banner
/// check connects.
List<String> nptTunnelArgs(
  RevocationTestsParams params,
  String deviceName,
  File keys, {
  String? relayAuthMode,
  List<String> extraArgs = const [],
}) {
  return [
    '-f',
    params.clientAtsign,
    '-t',
    params.daemonAtsign,
    '-d',
    deviceName,
    '-r',
    params.relayAtsign,
    '--root-domain',
    params.rootDomain,
    '--remote-port',
    '22',
    '-k',
    keys.path,
    '-T',
    '60s',
    '-x',
    ...nptLocalHostArgs,
    if (relayAuthMode != null) ...['--relay-auth-mode', relayAuthMode],
    ...extraArgs,
  ];
}

/// Opens a tunnel to [deviceName]'s sshd with the client keys in [keys],
/// returning the local port it listens on, or null when npt fails, what npt
/// printed, and how long it ran
Future<({int? port, String output, Duration elapsed})> _openTunnel(
  _Context context,
  String tag,
  ClientBinary npt,
  String deviceName,
  File keys, {
  String? relayAuthMode,
  List<String> extraArgs = const [],
}) async {
  final List<String> args = nptTunnelArgs(
    context.params,
    deviceName,
    keys,
    relayAuthMode: relayAuthMode,
    extraArgs: extraArgs,
  );
  final Stopwatch ran = Stopwatch()..start();
  context.transcript.withTag(tag).command(npt.file.path, args);
  final ProcessOutputCapture capture = await startCommandWithCapture(
    npt.file.path,
    args,
    stdoutLogFile: File(path.join(context.logsDirectory.path,
        '${tag}_${path.basename(keys.path)}_npt_stdout.log')),
    stderrLogFile: File(path.join(context.logsDirectory.path,
        '${tag}_${path.basename(keys.path)}_npt_stderr.log')),
    printCommand: false,
  );
  final int exitCode = await capture.exitCode.timeout(
    const Duration(seconds: 60),
    onTimeout: () {
      capture.process.kill();
      return -1;
    },
  );
  ran.stop();
  final String output = '${capture.stdout}\n${capture.stderr}';
  if (exitCode != 0) {
    context.transcript.withTag(tag).warn(
      'npt exited $exitCode after ${ran.elapsed.inMilliseconds} ms:\n$output',
    );
    return (port: null, output: output, elapsed: ran.elapsed);
  }
  return (
    port: int.tryParse(capture.stdout.trim().split('\n').last.trim()),
    output: output,
    elapsed: ran.elapsed,
  );
}

/// A connection through a tunnel, held open, that knows when it closes
class _HeldConnection {
  _HeldConnection._(this._socket);

  final Socket _socket;
  final Completer<void> _closed = Completer<void>();
  bool _bannerSeen = false;

  bool get bannerSeen => _bannerSeen;
  bool get closed => _closed.isCompleted;

  static Future<_HeldConnection?> open(int port) async {
    try {
      final Socket socket = await Socket.connect(
        nptLocalHost,
        port,
        timeout: const Duration(seconds: 5),
      );
      final _HeldConnection held = _HeldConnection._(socket);
      socket.listen(
        (data) {
          if (utf8.decode(data, allowMalformed: true).contains('SSH-')) {
            held._bannerSeen = true;
          }
        },
        onDone: () => held._closed.isCompleted ? null : held._closed.complete(),
        onError: (_) =>
            held._closed.isCompleted ? null : held._closed.complete(),
        cancelOnError: true,
      );
      return held;
    } catch (_) {
      return null;
    }
  }

  void close() => _socket.destroy();
}

/// Opens two tunnels to [deviceName], one with each of [revoked] and [kept],
/// revokes [revoked], and checks that its tunnel ends within the allowed
/// time, that [endedBy]'s log says why, and that the other tunnel carries on
Future<bool> _sessionEndsOnRevocation(
  _Context context, {
  required String tag,
  required ClientBinary npt,
  required List<String> nptArgs,
  required String deviceName,
  required _Enrollment revoked,
  required _Enrollment kept,
  required String relayAuthMode,
  required String Function() endedByLog,
  required String endedBy,
}) async {
  final Transcript t = context.transcript.withTag(tag);
  t.section('$endedBy ends the session of a revoked enrollment ($deviceName)');
  final int? revokedPort = (await _openTunnel(
          context, tag, npt, deviceName, revoked.keysFile,
          relayAuthMode: relayAuthMode, extraArgs: nptArgs))
      .port;
  final int? keptPort = (await _openTunnel(
          context, tag, npt, deviceName, kept.keysFile,
          relayAuthMode: relayAuthMode, extraArgs: nptArgs))
      .port;
  if (revokedPort == null || keptPort == null) {
    t.error('Could not open both tunnels');
    return false;
  }
  final _HeldConnection? revokedHeld = await _HeldConnection.open(revokedPort);
  final _HeldConnection? keptHeld = await _HeldConnection.open(keptPort);
  try {
    await Future.delayed(const Duration(seconds: 2));
    if (revokedHeld == null ||
        keptHeld == null ||
        !revokedHeld.bannerSeen ||
        !keptHeld.bannerSeen ||
        !await bannerReadable(revokedPort) ||
        !await bannerReadable(keptPort)) {
      t.error('A tunnel did not reach sshd before the revocation');
      return false;
    }
    t.ok('Both tunnels reach sshd');
    final int logLengthBefore = endedByLog().length;

    final List<String> revokeArgs = [
      'revoke',
      '-a',
      context.params.clientAtsign,
      '-r',
      context.params.rootDomain,
      '--arx',
      revocationTestsApkamApp,
      '--drx',
      getApkamDeviceName(which: revoked.which, testRunId: context.testRunId),
      '-k',
      atActivateKeysFile(
        apkamKeysDirectory: context.apkamKeysDirectory,
        atsign: context.params.clientAtsign,
      ).path,
    ];
    t.command(context.atActivate.file.path, revokeArgs);
    final ProcessResult revoke = await runCommand(
      context.atActivate.file.path,
      revokeArgs,
      printCommand: false,
    );
    if (revoke.exitCode != 0) {
      t.error('Could not revoke ${revoke.stderr}');
      return false;
    }
    final Stopwatch sinceRevoke = Stopwatch()..start();
    t.info('Revoked ${revoked.which}');

    final Duration allowed = Duration(
      seconds: context.params.withdrawnWithinSeconds,
    );
    bool ended = false;
    while (sinceRevoke.elapsed < allowed) {
      if (revokedHeld.closed && !await bannerReadable(revokedPort)) {
        ended = true;
        break;
      }
      await Future.delayed(const Duration(seconds: 1));
    }
    final String logSince = endedByLog().substring(logLengthBefore);
    final bool logged = logSince.contains(_withdrawnLogPhrase);
    final bool keptAlive =
        !keptHeld.closed && await bannerReadable(keptPort);
    if (ended) {
      t.ok('The revoked enrollment\'s tunnel ended after'
          ' ${sinceRevoke.elapsed.inSeconds}s');
    } else {
      t.error('The revoked enrollment\'s tunnel was still up after'
          ' ${allowed.inSeconds}s (held connection closed:'
          ' ${revokedHeld.closed})');
    }
    if (logged) {
      t.ok('$endedBy logged "$_withdrawnLogPhrase"');
    } else {
      t.error('$endedBy did not log "$_withdrawnLogPhrase"; its log since the'
          ' revocation:\n$logSince');
    }
    if (keptAlive) {
      t.ok('The other enrollment\'s tunnel carried on');
    } else {
      t.error('The other enrollment\'s tunnel ended too');
    }
    return ended && logged && keptAlive;
  } finally {
    revokedHeld?.close();
    keptHeld?.close();
  }
}

/// Checks that [deviceName], a daemon run with
/// --require-enrollment-signature, refuses a request from a released client
/// that doesn't sign it, with the keys in [unsigned], and accepts one from
/// [signedNpt] with the keys in [signed]
Future<bool> _unsignedRefused(
  _Context context, {
  required String tag,
  required ClientBinary signedNpt,
  required List<String> signedNptArgs,
  required String deviceName,
  required _Enrollment signed,
  required _Enrollment unsigned,
}) async {
  final Transcript t = context.transcript.withTag(tag);
  t.section('$deviceName requires an enrollment signature');
  final (port: int? unsignedPort, output: String unsignedOutput, elapsed: _) =
      await _openTunnel(context, '${tag}_unsigned', context.unsignedNpt,
          deviceName, unsigned.keysFile);
  final bool refused = unsignedPort == null &&
      unsignedOutput.contains('requires session requests signed');
  if (refused) {
    t.ok('The unsigned request was refused, and npt said why');
  } else {
    t.error('The unsigned request was not refused as expected'
        ' (local port $unsignedPort):\n$unsignedOutput');
  }
  final int? signedPort = (await _openTunnel(
          context, tag, signedNpt, deviceName, signed.keysFile,
          extraArgs: signedNptArgs))
      .port;
  final bool accepted =
      signedPort != null && await bannerReadable(signedPort);
  if (accepted) {
    t.ok('The signed request was accepted');
  } else {
    t.error('The signed request was not accepted');
  }
  return refused && accepted;
}

/// Checks that [daemon], a daemon run with --require-enrollment-signature
/// that cannot check a v6 client's enrollment signature, refuses the v6 npt
/// with the keys in [keys], opens no session, and says why to npt and in its
/// log
Future<bool> _uncheckableSignatureRefused(
  _Context context, {
  required String tag,
  required _Daemon daemon,
  required File keys,
}) async {
  final Transcript t = context.transcript.withTag(tag);
  t.section('v6 npt on ${daemon.deviceName}');
  final (:int? port, :String output, elapsed: _) = await _openTunnel(
    context,
    tag,
    context.npt,
    daemon.deviceName,
    keys,
  );
  final bool refused =
      port == null && output.contains(uncheckableSignaturePhrase);
  final bool logged =
      await _waitForLog(() => daemon.log, uncheckableSignaturePhrase, 10);
  if (refused && logged) {
    t.ok('The request was refused, and npt and the daemon said why');
  } else {
    t.error('Expected no session and "$uncheckableSignaturePhrase" from npt'
        ' and the daemon (local port $port, in the daemon log: $logged):'
        '\n$output');
  }
  return refused && logged;
}

/// Checks that [npt], given [nptArgs] and the keys in [keys], opens a tunnel
/// to [deviceName] that reaches its sshd, saying [says] when given
Future<bool> _sessionCarriesData(
  _Context context, {
  required String tag,
  required ClientBinary npt,
  required List<String> nptArgs,
  required String deviceName,
  required File keys,
  String? says,
}) async {
  final Transcript t = context.transcript.withTag(tag);
  t.section('${path.basename(npt.file.parent.path)} npt opens a session to'
      ' $deviceName');
  final (:int? port, :String output, elapsed: _) = await _openTunnel(
    context,
    tag,
    npt,
    deviceName,
    keys,
    extraArgs: nptArgs,
  );
  if (port == null) {
    t.error('npt opened no tunnel');
    return false;
  }
  if (says != null && !output.replaceAll(RegExp(r'\s+'), ' ').contains(says)) {
    t.error('npt did not say "$says":\n$output');
    return false;
  }
  if (!await bannerReadable(port)) {
    t.error('The tunnel on port $port did not reach sshd');
    return false;
  }
  t.ok('The tunnel on port $port reached sshd');
  return true;
}

/// Checks that the v6 npt, started strict, stops within [stopsAtOnceWithin]
/// on [deviceName], a daemon with no post-quantum key, saying that it has
/// none and that leaving out [strictClientOption] allows the session
Future<bool> _stopsAtOnceSayingHow(
  _Context context, {
  required String tag,
  required String deviceName,
  required File keys,
}) async {
  final Transcript t = context.transcript.withTag(tag);
  t.section('strict v6 npt on $deviceName');
  final (:int? port, :String output, :Duration elapsed) = await _openTunnel(
    context,
    tag,
    context.npt,
    deviceName,
    keys,
    extraArgs: const [strictClientOption],
  );
  final List<String> problems = stopsAtOnceProblems(
    port: port,
    output: output,
    elapsed: elapsed,
  );
  if (problems.isNotEmpty) {
    t.error('${problems.join('; ')}:\n$output');
    return false;
  }
  t.ok('npt stopped after ${elapsed.inMilliseconds} ms and said how to reach'
      ' the daemon');
  return true;
}
