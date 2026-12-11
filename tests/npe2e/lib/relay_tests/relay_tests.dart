import 'dart:async';
import 'dart:io';

import 'package:npe2e/apkam_setup.dart';
import 'package:npe2e/build_resolution.dart';
import 'package:npe2e/client_binary.dart';
import 'package:npe2e/client_binary_utils.dart';
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_utils.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/print_test_utils.dart';
import 'package:npe2e/process_utils.dart';
import 'package:npe2e/relay_tests/isolation.dart';
import 'package:npe2e/relay_tests/pq_keys.dart';
import 'package:npe2e/relay_tests/production_relay_cells.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';
import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_tests_context.dart';
import 'package:npe2e/relay_tests/relay_tests_params.dart';
import 'package:npe2e/relay_tests/relay_tests_test_result.dart';
import 'package:npe2e/relay_tests/tests/escr_to_normal_test.dart';
import 'package:npe2e/relay_tests/tests/normal_to_443_test.dart';
import 'package:npe2e/relay_tests/tests/normal_to_normal_test.dart';
import 'package:npe2e/relay_tests/tests/port_443_to_443_test.dart';
import 'package:npe2e/relay_tests/tests/port_443_to_normal_test.dart';
import 'package:npe2e/relay_tests/tests/sshrvd_only_relay_test.dart';
import 'package:npe2e/shared_key_priming.dart';
import 'package:npe2e/test_result.dart';
import 'package:npe2e/utils.dart';

const String relayTestsApkamApp = 'npe2e_relay';

/// The posture scenario 10's atSigns are enrolled with.
const String pqActivePosture = 'pqActive';

/// The branch relay matrix's cases, in the order they run.
const List<NptRelayCase> branchRelayMatrixCases = [
  normalToNormalRelayCase,
  escrToNormalRelayCase,
  port443ToNormalRelayCase,
  port443To443RelayCase,
  normalTo443RelayCase,
];

/// Runs the relay tests, revoking the run's APKAM enrollments however it ends.
Future<void> relayTests(RelayTestsParams params) async {
  final ApkamRevocations revocations = ApkamRevocations();
  try {
    await _relayTests(params, revocations);
  } finally {
    await revocations.revokeAll();
  }
}

Future<void> _relayTests(
  RelayTestsParams params,
  ApkamRevocations revocations,
) async {
  final Stopwatch overallStopwatch = Stopwatch()..start();

  if (isProductionAtDirectory(params.rootDomain)) {
    throw ArgumentError(
      'root-domain must not be the production atDirectory $productionAtDirectory',
    );
  }
  final List<NoPortsVersion> clientVersions = _parseVersions(
    params.clientVersions,
  );
  final List<NoPortsVersion> daemonVersions = _parseVersions(
    params.daemonVersions,
  );
  final List<NoPortsVersion> selfRelayVersions = _parseVersions(
    params.selfRelayVersions,
  );
  if (!releaseTagPattern.hasMatch(params.releasedVersion)) {
    throw ArgumentError(
      'released-version must be a `v` release, not ${params.releasedVersion}',
    );
  }
  final NoPortsVersion releasedVersion = NoPortsVersion(
    language: Language.dart,
    version: params.releasedVersion,
  );
  final DockerImage productionRelayImage = DockerImage.production(
    digest: params.productionRelayDigest,
  );
  final List<String> productionRelayAtsigns = _parseAtsigns(
    params.productionRelayAtsigns,
  );
  if (productionRelayAtsigns.length != 2) {
    throw ArgumentError(
      'production-relay-atsigns must name two atSigns, one for the normal '
      'relay and one for the 443 relay',
    );
  }
  List<String> selfRelayAtsigns = _parseAtsigns(params.selfRelayAtsigns);
  final int requiredSelfRelayAtsigns = selfRelayVersions.length * 2;
  if (selfRelayAtsigns.length < requiredSelfRelayAtsigns) {
    throw ArgumentError(
      'self-relay-atsigns must contain at least $requiredSelfRelayAtsigns '
      'atSigns for ${selfRelayVersions.length} self relay version(s)',
    );
  }
  if (selfRelayAtsigns.length > requiredSelfRelayAtsigns) {
    print(
      'self-relay-atsigns has ${selfRelayAtsigns.length} atSigns; '
      'only the first $requiredSelfRelayAtsigns are required and will be used.',
    );
    print('');
    selfRelayAtsigns = selfRelayAtsigns.take(requiredSelfRelayAtsigns).toList();
  }
  final List<String> everyAtsign = [
    params.clientAtsign,
    params.daemonAtsign,
    params.bootstrapRelayAtsign,
    ...selfRelayAtsigns,
    ...productionRelayAtsigns,
    params.pqClientAtsign,
    params.pqDaemonAtsign,
  ];
  if ({for (final a in everyAtsign) a.toLowerCase()}.length !=
      everyAtsign.length) {
    throw ArgumentError('every atSign the relay tests are given must differ');
  }

  print('Builds under test:');
  print('    production relay: ${productionRelayImage.fullImageName}');
  print('    released client and daemon: ${releasedVersion.version}');
  print('');

  final String testRunId =
      params.testRunId ?? await getShortenedGitCommitHash();
  print('testRunId: $testRunId\n');

  final Directory baseDirectory = Directory(
    '${params.baseDirectory}/$testRunId',
  );
  final Directory apkamKeysDirectory = Directory(
    '${baseDirectory.path}/apkamKeys',
  );
  final Directory binariesDirectory = Directory(
    '${baseDirectory.path}/binaries',
  );
  final Directory logsDirectory = Directory('${baseDirectory.path}/logs');
  await ensureDirectoryExists(baseDirectory);
  await ensureDirectoryExists(apkamKeysDirectory);
  await ensureDirectoryExists(binariesDirectory);
  await ensureDirectoryExists(logsDirectory);

  final Stopwatch setUpStopwatch = Stopwatch()..start();
  print('Running relay setup flows asynchronously...');
  print('\tFlow 1: Fetch at_activate --> APKAM setup');
  print('\tFlow 2: Pull/build client, daemon, and relay Docker images');
  print('\tFlow 3: Pull the production relay by digest');
  print('');

  final int branchRelayIndex = selfRelayVersions.indexWhere(
    (v) => v.language == Language.dart && v.version == 'current',
  );
  if (branchRelayIndex < 0) {
    throw ArgumentError('self-relay-versions must include d:current');
  }
  final ApkamAtsign sshrvdOnlyRelay = (
    which: sshrvdOnlyRelayApkamWhich,
    atsign: selfRelayAtsigns[branchRelayIndex * 2],
  );
  late final File sshrvdOnlyRelayKeys;
  late final Map<String, File> legacyApkamKeys;

  final Future<List<ClientBinary>> clientBinariesFuture =
      fetchClientBinariesParallel(
        binariesDirectory: binariesDirectory,
        clientBinariesToDownload: [
          (
            NoPortsVersion(language: Language.dart, version: 'current'),
            ClientBinaryType.at_activate,
          ),
        ],
      );

  final Future<Map<String, File>> apkamKeysFuture = Future.microtask(() async {
    final List<ClientBinary> clientBinaries = await clientBinariesFuture;
    final ClientBinary atActivateClientBinary = clientBinaries.firstWhere(
      (cb) =>
          cb.binaryType == ClientBinaryType.at_activate &&
          cb.noPortsVersion.version == 'current',
    );
    final List<ApkamAtsign> apkamAtsigns = [
      (which: 'client', atsign: params.clientAtsign),
      (which: 'daemon', atsign: params.daemonAtsign),
      for (int i = 0; i < selfRelayAtsigns.length; i++)
        (which: 'self_relay_$i', atsign: selfRelayAtsigns[i]),
      for (int i = 0; i < productionRelayAtsigns.length; i++)
        (which: 'production_relay_$i', atsign: productionRelayAtsigns[i]),
      (which: 'pq_client', atsign: params.pqClientAtsign),
      (which: 'pq_daemon', atsign: params.pqDaemonAtsign),
    ];
    final List<ApkamAtsign> sharedAtsigns = [
      (which: 'client', atsign: params.clientAtsign),
      (which: 'daemon', atsign: params.daemonAtsign),
    ];
    revocations.add(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: [...apkamAtsigns, ...legacyTwins(sharedAtsigns)],
      rootDomain: params.rootDomain,
      testRunId: testRunId,
      apkamApp: relayTestsApkamApp,
      apkamKeysDirectory: apkamKeysDirectory,
    );
    final Map<String, File> keys = await setUpApkamKeysParallel(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: apkamAtsigns,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: relayTestsApkamApp,
      postures: {
        params.pqClientAtsign: pqActivePosture,
        params.pqDaemonAtsign: pqActivePosture,
        for (int i = 0; i < selfRelayAtsigns.length; i++)
          if (!runsNoPortsV6(selfRelayVersions[i ~/ 2]))
            selfRelayAtsigns[i]: legacyPosture,
        for (final String atsign in productionRelayAtsigns)
          atsign: legacyPosture,
      },
    );
    legacyApkamKeys = await setUpLegacyApkamKeysParallel(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: sharedAtsigns,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: relayTestsApkamApp,
    );
    revocations.add(
      atActivateClientBinary: atActivateClientBinary,
      atsigns: [sshrvdOnlyRelay],
      rootDomain: params.rootDomain,
      testRunId: testRunId,
      apkamApp: relayTestsApkamApp,
      apkamKeysDirectory: apkamKeysDirectory,
    );
    sshrvdOnlyRelayKeys = await setUpApkamKeyForAtsign(
      atActivateClientBinary: atActivateClientBinary,
      atsign: sshrvdOnlyRelay.atsign,
      which: sshrvdOnlyRelay.which,
      rootDomain: params.rootDomain,
      apkamKeysDirectory: apkamKeysDirectory,
      testRunId: testRunId,
      apkamApp: relayTestsApkamApp,
      namespaces: sshrvdOnlyRelayNamespaces,
    );
    return keys;
  });

  final Future<List<DockerImage>> dockerImagesFuture =
      ensureDockerImagesVersionBuiltParallel(
        versions: [
          ...clientVersions,
          NoPortsVersion(language: Language.dart, version: 'current'),
          NoPortsVersion(language: Language.c, version: 'current'),
          releasedVersion,
          ...daemonVersions,
          ...selfRelayVersions,
        ],
      );

  final List<dynamic> setupResults = await Future.wait([
    clientBinariesFuture,
    apkamKeysFuture,
    dockerImagesFuture,
    pullProductionRelayImage(productionRelayImage),
  ]);
  final Map<String, File> apkamKeys = setupResults[1] as Map<String, File>;
  final List<DockerImage> dockerImages = setupResults[2] as List<DockerImage>;

  print('APKAM keys ready:');
  for (final String atsign in apkamKeys.keys) {
    print('    $atsign: ${apkamKeys[atsign]!.path}');
  }
  for (final String atsign in legacyApkamKeys.keys) {
    print('    $atsign (legacy): ${legacyApkamKeys[atsign]!.path}');
  }
  print('');

  print('Builds (Docker images, ${dockerImages.length + 1}):');
  for (final DockerImage dockerImage in [
    ...dockerImages,
    productionRelayImage,
  ]) {
    print(
      '    ${_imageBuildName(dockerImage, releasedVersion)}: '
      '${dockerImage.fullImageName} ${await _imageId(dockerImage)}',
    );
  }
  print('');

  if (params.primeSharedKeys) {
    // NOTE the pqActive pair is left out: one daemon runs on its atSign, and
    // a pqActive sharer cannot seal to the priming namespace.
    await primeSharedKeys(
      atsigns: everyAtsign
          .where(
            (atsign) =>
                atsign != params.pqClientAtsign &&
                atsign != params.pqDaemonAtsign,
          )
          .toList(),
      rootDomain: params.rootDomain,
      storageDirectory: Directory('${baseDirectory.path}/atClientStorage'),
    );
  }

  final RelayTestsContext context = RelayTestsContext(
    testRunId: testRunId,
    baseDirectory: baseDirectory,
    logsDirectory: logsDirectory,
    apkamKeys: apkamKeys,
    legacyApkamKeys: legacyApkamKeys,
    dockerImages: dockerImages,
    clientAtsign: params.clientAtsign,
    daemonAtsign: params.daemonAtsign,
    bootstrapRelayAtsign: params.bootstrapRelayAtsign,
    selfRelayAtsigns: selfRelayAtsigns,
    rootDomain: params.rootDomain,
    productionRelayAtsigns: productionRelayAtsigns,
    productionRelayImage: productionRelayImage,
    releasedVersion: releasedVersion,
    pqClientAtsign: params.pqClientAtsign,
    pqDaemonAtsign: params.pqDaemonAtsign,
  );

  NptRelayEnvironment? environment;
  Object? stoppedBy;
  final List<RelayTestResult> testResults = [];
  final Stopwatch testExecutionStopwatch = Stopwatch()..start();
  try {
    print('Starting relay daemon and relay Docker instances...');
    environment = await startNptRelayEnvironment(
      context: context,
      daemonVersions: daemonVersions,
      selfRelayVersions: selfRelayVersions,
    );
    print('');
    print('Started ${environment.allDaemonTargets.length} relay daemon(s):');
    for (final RelayDaemonTarget daemonTarget in environment.allDaemonTargets) {
      print(
        '    Daemon ${daemonTarget.daemonAtsign} (-d ${daemonTarget.deviceName}): '
        '${daemonTarget.daemonInstance.containerName}',
      );
    }
    print('');
    print('Started ${(environment.relayPairs.length + 1) * 2} relay(s):');
    for (final RelayVersionPair relayPair in [
      ...environment.relayPairs,
      environment.productionRelay,
    ]) {
      for (final RelayInstanceCase relay in [
        relayPair.normalRelay,
        relayPair.relay443,
      ]) {
        print(
          '    ${relay.optionName}: ${relay.build} '
          '${relay.relayAtsign} (${relay.relayAlias})',
        );
      }
    }
    print('');
    setUpStopwatch.stop();
    print('Set up completed in ${formatDuration(setUpStopwatch.elapsed)}');
    print('');

    final Map<String, String> failedSetups = {};
    final setups = runRelay001MinusSFlagSetup(
      context: context,
      environment: environment,
    );
    print('Running ${setups.length} relay SSH key setup test(s)...');
    final List<RelayTestResult> setupResults = await _runFuturesWithConcurrency(
      [
        for (final setup in setups)
          () async {
            final RelayTestResult result = await setup.run();
            final String daemon =
                setup.daemonTarget.daemonInstance.containerName;
            if (result.status == TestStatus.failed) {
              failedSetups[daemon] =
                  'the sshnp -s setup for its daemon ($daemon) failed';
            } else {
              failedSetups.remove(daemon);
            }
            return result;
          },
      ],
      batchSize: params.batchSize,
      maxRetries: params.maxRetries,
      testTimeout: Duration(seconds: params.testTimeoutSeconds),
    );
    testResults.addAll(setupResults);
    print('');
    final String? pqKeysFailure = await _pqActiveKeysFailure(context);
    print(
      pqKeysFailure == null
          ? 'Each pqActive keyfile holds an ML-DSA-65 client data signing '
                'key its published signing-key record offers'
          : 'The pqActive keys do not hold what scenario 10 needs: '
                '$pqKeysFailure',
    );
    final ({List<RelayCell> together, List<RelayCell> alone}) schedule =
        scheduleRelayCells(
          blockCellsOfFailedSetups([
            for (final NptRelayCase relayCase in branchRelayMatrixCases)
              ...branchRelayMatrixCells(
                context: context,
                environment: environment,
                clientVersions: clientVersions,
                relayCase: relayCase,
              ),
            ...productionRelayCells(
              context: context,
              environment: environment,
              pqKeysFailure: pqKeysFailure,
            ),
          ], failedSetups),
        );
    final List<Future<RelayTestResult> Function()> testFactories =
        runRelayCells(
          context: context,
          environment: environment,
          cells: [...schedule.together, ...schedule.alone],
        );

    print('Running ${testFactories.length} relay test(s)...');
    testResults.addAll(
      await _runFuturesWithConcurrency(
        testFactories.sublist(0, schedule.together.length),
        batchSize: params.batchSize,
        maxRetries: params.maxRetries,
        retries: [
          for (final RelayCell cell in schedule.together)
            outerRetriesFor(cell, params.maxRetries),
        ],
        testTimeout: Duration(seconds: params.testTimeoutSeconds),
      ),
    );
    print('Running ${schedule.alone.length} refusal test(s), one at a time...');
    testResults.addAll(
      await _runFuturesWithConcurrency(
        testFactories.sublist(schedule.together.length),
        batchSize: 1,
        maxRetries: params.maxRetries,
        retries: [
          for (final RelayCell cell in schedule.alone)
            outerRetriesFor(cell, params.maxRetries),
        ],
        testTimeout: Duration(seconds: params.testTimeoutSeconds),
      ),
    );
    print('Running "$sshrvdOnlyRelayTitle" in the branch relay\'s place...');
    testResults.add(
      await runSshrvdOnlyRelayCase(
        context: context,
        environment: environment,
        keys: sshrvdOnlyRelayKeys,
      ),
    );
  } catch (e) {
    stoppedBy = e;
    print('Relay tests stopped: $e');
  } finally {
    await stopNptRelayEnvironment(environment);
  }
  testResults.add(_isolationResult(context));
  testExecutionStopwatch.stop();

  print('');
  print('\tResults:');
  for (final RelayTestResult testResult in testResults) {
    printTestResult(testResult: testResult, extra: testResult.extra);
  }

  final int totalTests = testResults.length;
  final int passedTests = testResults
      .where((tr) => tr.status == TestStatus.passed)
      .length;
  final int failedTests = testResults
      .where((tr) => tr.status == TestStatus.failed)
      .length;

  overallStopwatch.stop();
  print('');
  print('Test Results Summary:');
  print('    Total tests: $totalTests');
  print('    Passed: $passedTests');
  print('    Failed: $failedTests');
  print('');

  if (failedTests > 0) {
    print('Failed Tests:');
    for (final RelayTestResult testResult in testResults.where(
      (tr) => tr.status == TestStatus.failed,
    )) {
      print(
        '    ${testResult.testName} ${testResult.extra} - Exit code: '
        '${testResult.exitCode}'
        '${testResult.failure == null ? '' : ' - ${testResult.failure}'}',
      );
    }
  }

  print('');
  print('Execution Time Summary:');
  print('    Setup time: ${formatDuration(setUpStopwatch.elapsed)}');
  print(
    '    Test execution time: ${formatDuration(testExecutionStopwatch.elapsed)}',
  );
  print('    Overall time: ${formatDuration(overallStopwatch.elapsed)}');

  if (stoppedBy != null) {
    throw Exception('relay tests stopped: $stoppedBy');
  }
  if (failedTests > 0) {
    throw Exception('$failedTests relay test(s) failed');
  }
}

/// Why the pqActive client's or daemon's keys do not hold an ML-DSA-65
/// client data signing key their published record offers, or null.
Future<String?> _pqActiveKeysFailure(RelayTestsContext context) async {
  final List<String> failures = [
    for (final String atSign in [
      context.pqClientAtsign,
      context.pqDaemonAtsign,
    ])
      ?await pqActiveKeysFailure(
        atSign: atSign,
        keysFile: context.apkamKeys[atSign]!,
        rootDomain: context.rootDomain,
      ),
  ];
  return failures.isEmpty ? null : failures.join('; ');
}

/// Scenario 15's result: every container the pack started was given the
/// run's atDirectory and atSigns only, and both production relay instances
/// were started with this run's atDirectory, relay atSign and keyfile.
RelayTestResult _isolationResult(RelayTestsContext context) {
  final List<String> problems = [
    for (final StartedContainer started in context.startedContainers)
      for (final String violation in started.violations)
        '${started.containerName}: $violation',
    for (final String atSign in context.productionRelayAtsigns)
      if (!context.startedContainers.any(
        (started) =>
            started.violations.isEmpty &&
            productionRelayViolations(
              started.command,
              rootDomain: context.rootDomain,
              relayAtsign: atSign,
              keyfileName: context.apkamKeys[atSign]!.uri.pathSegments.last,
            ).isEmpty,
      ))
        'no production relay was started as $atSign',
  ];
  return RelayTestResult(
    testName: productionRelayIsolationTitle,
    clientBuild: '${context.startedContainers.length} containers',
    daemonBuild: '-',
    relayBuild: 'production ${context.productionRelayImage.fullImageName}',
    caseName: 'isolation',
    clientMode: '-',
    relayMode: '-',
    expectedSuccess: true,
    status: problems.isEmpty ? TestStatus.passed : TestStatus.failed,
    exitCode: problems.isEmpty ? 0 : 1,
    failure: problems.isEmpty ? null : problems.join('; '),
  );
}

String _imageBuildName(DockerImage image, NoPortsVersion releasedVersion) {
  if (image.imageType == DockerImageType.production) return 'production relay';
  return buildName(
    NoPortsVersion(language: image.language, version: image.tag),
    releasedVersion,
  );
}

Future<String> _imageId(DockerImage image) async {
  final ProcessResult result = await runCommand('docker', [
    'image',
    'inspect',
    '--format',
    '{{.Id}}',
    image.fullImageName,
  ], printCommand: false);
  return result.exitCode == 0
      ? result.stdout.toString().trim()
      : '(no image id: ${result.stderr.toString().trim()})';
}

List<NoPortsVersion> _parseVersions(String versions) {
  return versions
      .split(',')
      .map((entry) => NoPortsVersion.fromLanguageVersionString(entry.trim()))
      .toList();
}

List<String> _parseAtsigns(String atsigns) {
  return atsigns
      .split(',')
      .map((atsign) => atsign.trim())
      .where((atsign) => atsign.isNotEmpty)
      .toList();
}

Future<List<RelayTestResult>> _runFuturesWithConcurrency(
  List<Future<RelayTestResult> Function()> testFactories, {
  required int batchSize,
  required int maxRetries,
  required Duration testTimeout,
  List<int>? retries,
}) async {
  if (testFactories.isEmpty) {
    return [];
  }

  final List<RelayTestResult> allResults = [];
  final List<(Future<RelayTestResult>, int)> active = [];
  int nextIndex = 0;
  int completedCount = 0;

  Future<RelayTestResult> runWithRetry(
    Future<RelayTestResult> Function() factory,
    int attempt,
    int maxRetries,
  ) async {
    RelayTestResult result;
    try {
      result = await factory().timeout(testTimeout);
    } on TimeoutException {
      if (attempt < maxRetries) {
        print(
          '  ↺ Test timed out after ${testTimeout.inSeconds}s (attempt ${attempt + 1}/$maxRetries), retrying...',
        );
        return runWithRetry(factory, attempt + 1, maxRetries);
      }
      rethrow;
    }
    if (result.status == TestStatus.failed && attempt < maxRetries) {
      print(
        '  ↺ Test failed (attempt ${attempt + 1}/$maxRetries), retrying...',
      );
      return runWithRetry(factory, attempt + 1, maxRetries);
    }
    return result;
  }

  Future<void> startNextTest() async {
    if (nextIndex < testFactories.length) {
      if (nextIndex > 0) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      final int testIndex = nextIndex;
      final Future<RelayTestResult> Function() factory =
          testFactories[nextIndex];
      final Future<RelayTestResult> testFuture = runWithRetry(
        factory,
        0,
        retries?[testIndex] ?? maxRetries,
      );
      active.add((testFuture, testIndex));
      nextIndex++;
    }
  }

  for (int i = 0; i < batchSize && i < testFactories.length; i++) {
    await startNextTest();
  }

  while (active.isNotEmpty) {
    final completedEntry = await Future.any(
      active.map((entry) async {
        final RelayTestResult result = await entry.$1;
        return (entry, result);
      }),
    );

    final ((Future<RelayTestResult>, int) entry, RelayTestResult testResult) =
        completedEntry;

    active.remove(entry);
    allResults.add(testResult);
    completedCount++;

    final String status = testResult.status == TestStatus.passed ? '✓' : '✗';
    print(
      '$status ($completedCount/${testFactories.length}) ${testResult.testName} ${testResult.extra}',
    );

    await startNextTest();
  }

  return allResults;
}
