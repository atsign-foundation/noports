import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart' show Atsign, AtsignString;
import 'package:npe2e/apkam_setup.dart';
import 'package:npe2e/client_binary.dart';
import 'package:npe2e/client_binary_utils.dart';
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/policy_tests/policy_flow_shared.dart';
import 'package:npe2e/policy_tests/policy_test_case.dart';
import 'package:npe2e/policy_tests/policy_tests_print_utils.dart';
import 'package:npe2e/policy_tests/policy_tests_context.dart';
import 'package:npe2e/policy_tests/policy_tests_docker_utils.dart';
import 'package:npe2e/policy_tests/policy_tests_params.dart';
import 'package:npe2e/policy_tests/policy_tests_test_result.dart';
import 'package:npe2e/policy_tests/tests/narrow_device_test.dart';
import 'package:npe2e/policy_tests/tests/npp_atserver_test.dart';
import 'package:npe2e/policy_tests/tests/npp_test.dart';
import 'package:npe2e/print_test_utils.dart';
import 'package:npe2e/relay_tests/isolation.dart'
    show isProductionAtDirectory, productionAtDirectory;
import 'package:npe2e/test_result.dart';
import 'package:npe2e/transcript.dart';
import 'package:npe2e/utils.dart';

const String policyTestsApkamApp = 'npe2e_policy';
const String policyTranscriptFileName = 'npe2e_policy_transcript.log';

/// Runs the policy tests, revoking the run's APKAM enrollments however it ends.
Future<void> policyTests(PolicyTestsParams params) async {
  final ApkamRevocations revocations = ApkamRevocations();
  try {
    await _policyTests(params, revocations);
  } finally {
    await revocations.revokeAll();
  }
}

Future<void> _policyTests(
  PolicyTestsParams params,
  ApkamRevocations revocations,
) async {
  final Stopwatch overallStopwatch = Stopwatch()..start();

  if (isProductionAtDirectory(params.rootDomain)) {
    throw ArgumentError(
      'root-domain must not be the production atDirectory $productionAtDirectory',
    );
  }

  // 1. Parse versions
  final List<NoPortsVersion> clientVersions = _parseVersions(
    params.clientVersions,
  );
  final List<NoPortsVersion> daemonVersions = _parseVersions(
    params.daemonVersions,
  );
  final List<NoPortsVersion> nppAtServerVersions = _parseVersions(
    params.nppAtServerVersions,
  );
  final List<NoPortsVersion> nppVersions = _parseVersions(params.nppVersions);

  // 2. Get testRunId
  final String testRunId =
      params.testRunId ?? await getShortenedGitCommitHash();
  print('testRunId: $testRunId\n');

  // 3. Set up directories
  final Directory baseDirectory = Directory(
    '${params.baseDirectory}/$testRunId',
  );
  await ensureDirectoryExists(baseDirectory);

  final Directory apkamKeysDirectory = Directory(
    '${baseDirectory.path}/apkamKeys',
  );
  final Directory binariesDirectory = Directory(
    '${baseDirectory.path}/binaries',
  );
  final Directory logsDirectory = Directory('${baseDirectory.path}/logs');
  await ensureDirectoryExists(apkamKeysDirectory);
  await ensureDirectoryExists(binariesDirectory);
  await ensureDirectoryExists(logsDirectory);

  final Directory daemonLogsDirectory = Directory(
    '${logsDirectory.path}/daemons',
  );
  final Directory nppLogsDirectory = Directory('${logsDirectory.path}/npp');
  final Directory nppAtServerLogsDirectory = Directory(
    '${logsDirectory.path}/npp_atserver',
  );
  await ensureDirectoryExists(daemonLogsDirectory);
  await ensureDirectoryExists(nppLogsDirectory);
  await ensureDirectoryExists(nppAtServerLogsDirectory);

  final File transcriptLogFile = File(
    '${logsDirectory.path}/$policyTranscriptFileName',
  );
  await transcriptLogFile.writeAsString(
    'npe2e policy_tests transcript, testRunId=$testRunId, '
    'started ${DateTime.now().toIso8601String()}\n',
  );
  final Transcript transcript = Transcript(tag: 'run', file: transcriptLogFile);
  transcript.info('transcript: ${transcriptLogFile.path}');

  // 4. Set up Flow 1
  // Set up `clientBinariesToDownload` List of tuples e.g. (d:current, sshnp),...
  final List<(NoPortsVersion, ClientBinaryType)> clientBinariesToDownload = [];
  for (final NoPortsVersion clientVersion in {
    ...clientVersions,
    ...narrowDeviceClientVersions(daemonVersions),
  }) {
    clientBinariesToDownload.add((clientVersion, ClientBinaryType.sshnp));
    clientBinariesToDownload.add((clientVersion, ClientBinaryType.npt));
    clientBinariesToDownload.add((clientVersion, ClientBinaryType.srv));
  }
  // Add d:current at_activate so we can apkam with that
  clientBinariesToDownload.add((
    NoPortsVersion(language: Language.dart, version: 'current'),
    ClientBinaryType.at_activate,
  ));

  final Stopwatch setUpStopwatch = Stopwatch()..start();
  transcript.section('Setup');
  transcript.info('Flow 1: Fetch client binaries --> APKAM setup');
  transcript.info(
    'Flow 2: Pull/build daemon, NPP, and NPP atServer Docker images',
  );

  // Flow 1:
  final Future<List<ClientBinary>> clientBinariesFuture =
      fetchClientBinariesParallel(
        clientBinariesToDownload: clientBinariesToDownload,
        binariesDirectory: binariesDirectory,
      );

  final String narrowDeviceName = getNarrowDeviceName(testRunId);
  // NOTE: a v6 enrollment of an Atsign has its released programs sent what
  // they cannot read, so the npp_atserver Atsign gets one only when a v6
  // program runs as it
  final bool v6RunsAsNppAtServer =
      nppAtServerVersions.any(runsNoPortsV6) ||
      narrowDeviceCasesRunV6EventsReceiver(
        clientVersions: clientVersions,
        daemonVersions: daemonVersions,
        nppVersions: nppVersions,
      );
  late final Map<String, File> legacyApkamKeys;
  late final File narrowDaemonApkamKeysFile;
  late final File legacyNarrowDaemonApkamKeysFile;
  late final File readOnlyDaemonApkamKeysFile;
  final Future<Map<String, File>> apkamKeysFuture = Future.microtask(() async {
    final List<ClientBinary> clientBinaries = await clientBinariesFuture;
    final ClientBinary atActivateClientBinary = clientBinaries.firstWhere(
      (cb) =>
          cb.binaryType == ClientBinaryType.at_activate &&
          cb.noPortsVersion.version == 'current',
      orElse: () => throw Exception(
        'No at_activate binary for version "current" was fetched; cannot set '
        'up APKAM keys. Fetched: '
        '${clientBinaries.map((cb) => '${cb.binaryType.name}@${cb.noPortsVersion.version}').join(', ')}',
      ),
    );
    // Set up 4 Atsigns:
    // 1. clientAtsign: for the client binary to use in tests
    // 2. daemonAtsign: for the daemon to use in tests
    // 3. nppAtsign: for the NPP to use in tests
    // 4. nppAtServerAtsign: for the NPP atServer
    final List<ApkamAtsign> legacyAtsigns = [
      (which: 'client', atsign: params.clientAtsign),
      (which: 'daemon', atsign: params.daemonAtsign),
      (which: 'npp', atsign: params.nppAtsign),
      (which: 'npp_atserver', atsign: params.nppAtServerAtsign),
    ];
    final List<ApkamAtsign> apkamAtsigns = [
      for (final ApkamAtsign a in legacyAtsigns)
        if (a.atsign != params.nppAtServerAtsign || v6RunsAsNppAtServer) a,
    ];
    revocations.add(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: [...apkamAtsigns, ...legacyTwins(legacyAtsigns)],
      rootDomain: params.rootDomain,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
      apkamKeysDirectory: apkamKeysDirectory,
    );
    final Map<String, File> keys = await setUpApkamKeysParallel(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: apkamAtsigns,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
    );
    legacyApkamKeys = await setUpLegacyApkamKeysParallel(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: legacyAtsigns,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
    );
    final ApkamAtsign narrow = (
      which: narrowDaemonApkamWhich,
      atsign: params.daemonAtsign,
    );
    final ApkamAtsign readOnly = (
      which: readOnlyDaemonApkamWhich,
      atsign: params.daemonAtsign,
    );
    revocations.add(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: [narrow, readOnly, ...legacyTwins([narrow])],
      rootDomain: params.rootDomain,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
      apkamKeysDirectory: apkamKeysDirectory,
    );
    narrowDaemonApkamKeysFile = await setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivateClientBinary,
      atsign: narrow.atsign,
      which: narrow.which,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
      namespaces: narrowDeviceNamespaces(narrowDeviceName),
    );
    legacyNarrowDaemonApkamKeysFile = await setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivateClientBinary,
      atsign: narrow.atsign,
      which: legacyTwins([narrow]).single.which,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
      namespaces: narrowDeviceNamespaces(narrowDeviceName),
      posture: legacyPosture,
    );
    readOnlyDaemonApkamKeysFile = await setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivateClientBinary,
      atsign: readOnly.atsign,
      which: readOnly.which,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: policyTestsApkamApp,
      namespaces: readOnlyDeviceNamespaces(narrowDeviceName),
    );
    return keys;
  });

  // 5. Set up Flow 2
  final Future<List<DockerImage>> dockerImagesFuture =
      ensureDockerImagesVersionBuiltParallel(
        versions: [
          ...daemonVersions,
          ...nppVersions,
          ...nppAtServerVersions,
          ...narrowDeviceImageVersions(daemonVersions),
        ],
      );

  // 6. Run Flow 1 and Flow 2 in parallel
  final List<dynamic> setupResults = await Future.wait([
    clientBinariesFuture,
    apkamKeysFuture,
    dockerImagesFuture,
  ]);
  final List<ClientBinary> clientBinaries =
      setupResults[0] as List<ClientBinary>;
  final Map<String, File> apkamKeys = setupResults[1] as Map<String, File>;
  final List<DockerImage> allDockerImages =
      setupResults[2] as List<DockerImage>;

  transcript.info('Fetched client binaries (${clientBinaries.length}):');
  for (final ClientBinary clientBinary in clientBinaries) {
    transcript.info(
      '    ${clientBinary.binaryType.name} | ${clientBinary.noPortsVersion.language.name} | ${clientBinary.noPortsVersion.version} | ${clientBinary.file.path}',
    );
  }

  transcript.info('APKAM keys ready:');
  for (final String atsign in legacyApkamKeys.keys) {
    transcript.info('    $atsign: ${apkamKeys[atsign]?.path ?? 'no v6 enrollment'}');
    transcript.info('    $atsign (legacy): ${legacyApkamKeys[atsign]!.path}');
  }
  transcript.info(
    '    ${params.daemonAtsign} narrow, device $narrowDeviceName: '
    '${narrowDaemonApkamKeysFile.path}',
  );
  transcript.info(
    '    ${params.daemonAtsign} read-only, device $narrowDeviceName: '
    '${readOnlyDaemonApkamKeysFile.path}',
  );

  transcript.info('Docker images ready (${allDockerImages.length}):');
  for (final DockerImage dockerImage in allDockerImages) {
    transcript.info('    ${dockerImage.fullImageName}');
  }

  // 7. Prepare context object to pass to tests
  final PolicyTestsContext context = PolicyTestsContext(
    testRunId: testRunId,
    baseDirectory: baseDirectory,
    logsDirectory: logsDirectory,
    daemonLogsDirectory: daemonLogsDirectory,
    nppLogsDirectory: nppLogsDirectory,
    nppAtServerLogsDirectory: nppAtServerLogsDirectory,
    apkamKeys: apkamKeys,
    legacyApkamKeys: legacyApkamKeys,
    narrowDeviceName: narrowDeviceName,
    narrowDaemonApkamKeysFile: narrowDaemonApkamKeysFile,
    legacyNarrowDaemonApkamKeysFile: legacyNarrowDaemonApkamKeysFile,
    readOnlyDaemonApkamKeysFile: readOnlyDaemonApkamKeysFile,
    clientBinaries: clientBinaries,
    dockerImages: allDockerImages,
    clientAtsign: params.clientAtsign,
    daemonAtsign: params.daemonAtsign,
    relayAtsign: params.relayAtsign,
    nppAtsign: params.nppAtsign,
    nppAtServerAtsign: params.nppAtServerAtsign,
    rootDomain: params.rootDomain,
    transcriptLogFile: transcriptLogFile,
    verbose: params.verbose,
  );
  setUpStopwatch.stop();
  transcript.ok('setup complete in ${formatDuration(setUpStopwatch.elapsed)}');

  // 8. Run the tests
  final List<List<PolicyTestCase>> nppTestCaseBatches =
      getNppTestFactoryBatchesByPolicyVersion(
        context: context,
        clientVersions: clientVersions,
        daemonVersions: daemonVersions,
        nppVersions: nppVersions,
      );
  final List<PolicyTestCase> narrowTestCases = getNarrowDeviceTestCases(
    context: context,
    clientVersions: clientVersions,
    daemonVersions: daemonVersions,
    nppVersions: nppVersions,
  );
  final List<PolicyTestCase> nppAtServerTestCases = getNppAtServerTestFactories(
    context: context,
    clientVersions: clientVersions,
    daemonVersions: daemonVersions,
    nppAtServerVersions: nppAtServerVersions,
    v6RunsAsNppAtServer: v6RunsAsNppAtServer,
  );

  final int nppTestCount = nppTestCaseBatches.fold<int>(
    0,
    (sum, batch) => sum + batch.length,
  );
  final int plannedTestCount =
      nppTestCount + narrowTestCases.length + nppAtServerTestCases.length;
  transcript.info(
    'planned tests: $plannedTestCount '
    '(npp: $nppTestCount, narrow device: ${narrowTestCases.length}, '
    'npp_atserver: ${nppAtServerTestCases.length}); '
    'batchSize=${params.batchSize} maxRetries=${params.maxRetries} '
    'testTimeout=${params.testTimeoutSeconds}s',
  );

  final Stopwatch testExecutionStopwatch = Stopwatch()..start();
  final Duration testTimeout = Duration(seconds: params.testTimeoutSeconds);
  // Run the npp and npp_atserver flows sequentially, not concurrently.
  // Both flows create their admin AtClient through the per-isolate
  // AtClientManager singleton and share the client/daemon atSigns, and the
  // npp flow's notification-based admin RPCs are sensitive to monitor
  // disruption: concurrent flows were the standing trigger for lost RPC
  // response notifications (intermittent 30+ minute hangs / red builds).
  final List<PolicyTestResult> nppResults =
      await _runFactoryBatchesWithConcurrency(
        nppTestCaseBatches,
        transcript: transcript,
        batchSize: params.batchSize,
        maxRetries: params.maxRetries,
        testTimeout: testTimeout,
      );
  final List<PolicyTestResult> narrowResults = await runPolicyTestCases(
    narrowTestCases,
    transcript: transcript,
    batchSize: params.batchSize,
    maxRetries: params.maxRetries,
    testTimeout: testTimeout,
  );
  final List<PolicyTestResult> nppAtServerResults = await runPolicyTestCases(
    nppAtServerTestCases,
    transcript: transcript,
    batchSize: params.batchSize,
    maxRetries: params.maxRetries,
    testTimeout: testTimeout,
  );
  final List<PolicyTestResult> testResults = [
    ...nppResults,
    ...narrowResults,
    ...nppAtServerResults,
  ];
  testExecutionStopwatch.stop();

  print('Results:');
  for (final PolicyTestResult testResult in testResults) {
    printTestResult(
      testResult: testResult,
      extra: generatePolicyExtraString(
        testResult.clientVersion,
        testResult.daemonVersion,
        testResult.policyVersion,
        useShortLanguageName: true,
      ),
    );
  }
  print('');

  final int totalTests = testResults.length;
  final int passedTests = testResults
      .where((tr) => tr.status == TestStatus.passed)
      .length;
  final int failedCount = testResults
      .where((result) => result.status == TestStatus.failed)
      .length;

  overallStopwatch.stop();
  print('Test Results Summary:');
  print('    Total tests: $totalTests');
  print('    Passed: $passedTests');
  print('    Failed: $failedCount');
  print('');

  if (totalTests == 0) {
    transcript.warn(
      'NO POLICY TESTS RAN. Every (client, daemon, policy) permutation was '
      'filtered out. A permutation is kept only if the policy version is at '
      'least the minimum for its suite AND at least one of the three versions '
      'is "current". Check --client-versions, --daemon-versions, '
      '--npp-versions and --npp-atserver-versions.',
    );
  }

  if (failedCount > 0) {
    print('Failed Tests:');
    for (final PolicyTestResult testResult in testResults.where(
      (tr) => tr.status == TestStatus.failed,
    )) {
      printPolicyFailureReport(
        testResult,
        transcriptLogFile: transcriptLogFile,
      );
      print('');
    }
  }

  print('');
  print('Execution Time Summary:');
  print('    Setup time: ${formatDuration(setUpStopwatch.elapsed)}');
  print(
    '    Test execution time: ${formatDuration(testExecutionStopwatch.elapsed)}',
  );
  print('    Overall time: ${formatDuration(overallStopwatch.elapsed)}');
  print('');
  print('Transcript: ${transcriptLogFile.path}');
  print('Logs: ${logsDirectory.path}');

  checkPolicyRunOutcome(totalTests: totalTests, failedCount: failedCount);
}

/// Throws unless the run tested something and nothing failed.
void checkPolicyRunOutcome({
  required int totalTests,
  required int failedCount,
}) {
  if (totalTests == 0) {
    throw Exception(
      'no policy tests ran: every (client, daemon, policy) permutation was '
      'filtered out',
    );
  }
  if (failedCount > 0) {
    throw Exception('$failedCount policy test(s) failed');
  }
}

List<NoPortsVersion> _parseVersions(final String versions) {
  return versions
      .split(',')
      .map((entry) => NoPortsVersion.fromLanguageVersionString(entry.trim()))
      .toList();
}

/// Runs [testCases] in order, up to [batchSize] at once, retrying a case
/// that fails or times out up to [maxRetries] times; a case does not start
/// while another administering the same policy atSign is running, and an
/// attempt that timed out holds its policy atSign until its run has ended.
Future<List<PolicyTestResult>> runPolicyTestCases(
  List<PolicyTestCase> testCases, {
  required Transcript transcript,
  required int batchSize,
  required int maxRetries,
  required Duration testTimeout,
}) async {
  if (testCases.isEmpty) {
    return [];
  }

  final List<PolicyTestResult> allResults = [];
  final List<(Future<PolicyTestResult>, PolicyTestCase)> active = [];
  int nextIndex = 0;
  int completedCount = 0;

  Future<PolicyTestResult> runWithRetry(
    PolicyTestCase testCase,
    int attempt,
  ) async {
    final Transcript caseTranscript = transcript.withTag(testCase.tag);
    final Future<PolicyTestResult> running = testCase.run();
    PolicyTestResult result;
    try {
      result = await running.timeout(testTimeout);
    } on TimeoutException {
      caseTranscript.warn(
        '${testCase.testName} timed out after ${testTimeout.inSeconds}s; '
        'waiting for that attempt to end before its policy atSign is used again',
      );
      await running.then((_) {}, onError: (_) {});
      if (attempt < maxRetries) {
        caseTranscript.warn(
          '↺ ${testCase.testName} timed out after ${testTimeout.inSeconds}s '
          '(attempt ${attempt + 1}/$maxRetries), retrying...',
        );
        return runWithRetry(testCase, attempt + 1);
      }
      // Rethrowing here used to propagate all the way out of policyTests(),
      // discarding every result collected so far — so the run that most needed
      // a summary was the one that never printed one. Report it as a failure
      // instead; the run still fails on failedCount > 0.
      final PolicyTestResult timedOut = testCase.failedResult(
        stage: 'test timeout',
        reason:
            'timed out after ${testTimeout.inSeconds}s on all '
            '${attempt + 1} attempt(s)',
        detail:
            'The harness gave up from outside the test, so there is no '
            'stage-level detail. The transcript shows the last step reached; '
            'a timed-out attempt is not cancelled, so each retry waited for '
            'the attempt before it to end.',
      );
      caseTranscript.error(
        '${testCase.testName} gave up: ${timedOut.failure!.reason}',
      );
      return timedOut;
    }
    if (result.status == TestStatus.failed && attempt < maxRetries) {
      caseTranscript.warn(
        '↺ ${testCase.testName} failed (attempt ${attempt + 1}/$maxRetries)'
        '${result.failure != null ? ': ${result.failure!.reason}' : ''}, '
        'retrying...',
      );
      return runWithRetry(testCase, attempt + 1);
    }
    return result;
  }

  Future<bool> startNextTest() async {
    if (nextIndex >= testCases.length) return false;
    final PolicyTestCase testCase = testCases[nextIndex];
    final Atsign policyAtsign = testCase.policyAtsign.toAtsign();
    if (active.any(
      (entry) => entry.$2.policyAtsign.toAtsign() == policyAtsign,
    )) {
      return false;
    }
    if (nextIndex > 0) {
      await Future.delayed(Duration(seconds: 1));
    }
    final Future<PolicyTestResult> testFuture = runWithRetry(testCase, 0);
    active.add((testFuture, testCase));
    nextIndex++;
    return true;
  }

  Future<void> fillSlots() async {
    while (active.length < batchSize && await startNextTest()) {}
  }

  await fillSlots();

  while (active.isNotEmpty) {
    final completedEntry = await Future.any(
      active.map((entry) async {
        final PolicyTestResult result = await entry.$1;
        return (entry, result);
      }),
    );

    final (
      (Future<PolicyTestResult>, PolicyTestCase) entry,
      PolicyTestResult testResult,
    ) = completedEntry;

    active.remove(entry);
    allResults.add(testResult);
    completedCount++;

    final PolicyTestCase testCase = entry.$2;
    final Transcript caseTranscript = transcript.withTag(testCase.tag);
    final String progress =
        '($completedCount/${testCases.length}) ${testResult.testName} '
        '${testCase.extra}';
    if (testResult.status == TestStatus.passed) {
      caseTranscript.ok('✓ $progress');
    } else {
      caseTranscript.error('✗ $progress');
    }

    await fillSlots();
  }

  return allResults;
}

Future<List<PolicyTestResult>> _runFactoryBatchesWithConcurrency(
  List<List<PolicyTestCase>> testCaseBatches, {
  required Transcript transcript,
  required int batchSize,
  required int maxRetries,
  required Duration testTimeout,
}) async {
  final List<PolicyTestResult> allResults = [];
  for (final List<PolicyTestCase> testCases in testCaseBatches) {
    allResults.addAll(
      await runPolicyTestCases(
        testCases,
        transcript: transcript,
        batchSize: batchSize,
        maxRetries: maxRetries,
        testTimeout: testTimeout,
      ),
    );
  }
  return allResults;
}
