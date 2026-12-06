import 'dart:convert';
import 'dart:io';

import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/docker_utils.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/log_fragment.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/print_test_utils.dart';
import 'package:npe2e/relay_tests/isolation.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';
import 'package:npe2e/relay_tests/relay_session_checks.dart';
import 'package:npe2e/relay_tests/relay_tests_context.dart';
import 'package:npe2e/relay_tests/relay_tests_logging.dart';
import 'package:npe2e/relay_tests/relay_tests_test_result.dart';
import 'package:npe2e/relay_tests/relay_tests_utils.dart';
import 'package:npe2e/test_result.dart';
import 'package:path/path.dart' as path;

const String nptRelayTestName = 'npt_relay';
const String relay001MinusSFlagTestName = '001_minus_s_flag';
const String payloadRelayAuthMode = 'payload';
const String escrRelayAuthMode = 'escr';
const String _remoteUsername = 'atsign';
const Duration _clientTimeout = Duration(seconds: 90);

/// The production relay's version in log and container names.
final NoPortsVersion productionRelayVersion = NoPortsVersion(
  language: Language.dart,
  version: 'production',
);

/// How a relay case's client reaches the daemon.
enum RelayClientStyle {
  /// `npt --exit-when-connected`, then one ssh through the port it prints.
  npt,

  /// `sshnp -x`, then the ssh command it prints.
  sshnp,
}

class RelayInstanceCase {
  final NoPortsVersion relayVersion;
  final String relayAtsign;
  final bool relayOnly443;
  final DockerInstance relayInstance;
  final String relayAlias;
  final String metadata;

  /// This relay's build, as the report names it.
  final String build;

  const RelayInstanceCase({
    required this.relayVersion,
    required this.relayAtsign,
    required this.relayOnly443,
    required this.relayInstance,
    required this.relayAlias,
    required this.metadata,
    required this.build,
  });

  bool get isProduction => relayVersion == productionRelayVersion;

  String get optionName =>
      '${isProduction ? 'production' : 'self'}_${relayOnly443 ? '443' : 'normal'}';
}

class RelayVersionPair {
  final NoPortsVersion relayVersion;
  final RelayInstanceCase normalRelay;
  final RelayInstanceCase relay443;

  const RelayVersionPair({
    required this.relayVersion,
    required this.normalRelay,
    required this.relay443,
  });
}

class RelayDaemonTarget {
  final NoPortsVersion daemonVersion;
  final String deviceName;
  final DockerInstance daemonInstance;

  /// The daemon's atSign, and the atSign of its manager, the client.
  final String daemonAtsign;
  final String clientAtsign;

  const RelayDaemonTarget({
    required this.daemonVersion,
    required this.deviceName,
    required this.daemonInstance,
    required this.daemonAtsign,
    required this.clientAtsign,
  });
}

class NptRelayCase {
  final String name;
  final String metadata;
  final bool clientUses443;
  final String relayAuthMode;
  final bool relayUses443;
  final bool expectSuccess;
  final RelayClientStyle clientStyle;

  /// The mode the scenarios name this case by; null for a refusal.
  final RelayMode? mode;

  const NptRelayCase({
    required this.name,
    required this.metadata,
    required this.clientUses443,
    required this.relayAuthMode,
    required this.relayUses443,
    required this.expectSuccess,
    required this.mode,
    this.clientStyle = RelayClientStyle.npt,
  });

  String get testName => '${nptRelayTestName}_$metadata';

  String get optionName => metadata;
}

/// One session the pack runs: its title, its parties, its relay and case,
/// and what it checks beyond the session working.
class RelayCell {
  final String title;
  final NoPortsVersion clientVersion;
  final RelayDaemonTarget daemonTarget;
  final RelayInstanceCase relay;
  final NptRelayCase relayCase;

  /// Whether the relay's own log must record this session's port request.
  final bool checksPortRequest;

  /// Whether both sides must have authenticated to the relay with ESCR.
  final bool checksEscr;

  /// Why the cell cannot run, when a precondition failed.
  final String? blockedBy;

  const RelayCell({
    required this.title,
    required this.clientVersion,
    required this.daemonTarget,
    required this.relay,
    required this.relayCase,
    this.checksPortRequest = false,
    this.checksEscr = false,
    this.blockedBy,
  });

  /// This cell, blocked by [reason].
  RelayCell blocked(String reason) => RelayCell(
    title: title,
    clientVersion: clientVersion,
    daemonTarget: daemonTarget,
    relay: relay,
    relayCase: relayCase,
    checksPortRequest: checksPortRequest,
    checksEscr: checksEscr,
    blockedBy: reason,
  );
}

class NptRelayEnvironment {
  final String networkName;

  /// The daemons of `--daemon-versions`, for the branch relay matrix.
  final List<RelayDaemonTarget> daemonTargets;

  /// The self-run relays of `--self-relay-versions`.
  final List<RelayVersionPair> relayPairs;

  final RelayVersionPair productionRelay;

  /// The daemons the production relay scenarios name.
  final RelayDaemonTarget branchDaemon;
  final RelayDaemonTarget releasedDaemon;
  final RelayDaemonTarget branchCDaemon;
  final RelayDaemonTarget pqDaemon;

  const NptRelayEnvironment({
    required this.networkName,
    required this.daemonTargets,
    required this.relayPairs,
    required this.productionRelay,
    required this.branchDaemon,
    required this.releasedDaemon,
    required this.branchCDaemon,
    required this.pqDaemon,
  });

  /// Every daemon this environment started, each once.
  List<RelayDaemonTarget> get allDaemonTargets {
    final Map<String, RelayDaemonTarget> byContainer = {};
    for (final RelayDaemonTarget target in [
      ...daemonTargets,
      branchDaemon,
      releasedDaemon,
      branchCDaemon,
      pqDaemon,
    ]) {
      byContainer[target.daemonInstance.containerName] = target;
    }
    return byContainer.values.toList();
  }

  /// The branch relay pair, built from the checkout.
  RelayVersionPair get branchRelay => relayPairs.firstWhere(
    (pair) => pair.relayVersion.version == 'current',
    orElse: () => throw StateError(
      'the self relay versions must include d:current, the branch relay',
    ),
  );
}

class _RelayStartPlan {
  final NoPortsVersion relayVersion;
  final String normalRelayAtsign;
  final String relay443Atsign;

  const _RelayStartPlan({
    required this.relayVersion,
    required this.normalRelayAtsign,
    required this.relay443Atsign,
  });
}

Future<NptRelayEnvironment> startNptRelayEnvironment({
  required RelayTestsContext context,
  required List<NoPortsVersion> daemonVersions,
  required List<NoPortsVersion> selfRelayVersions,
}) async {
  final RelayTestLogger testLogger = RelayTestLogger(
    logsDirectory: context.logsDirectory,
    testName: nptRelayTestName,
  );
  final String networkName = sanitizeForDockerName(
    'npe2e_relay_${context.testRunId}',
    maxLength: 48,
  );

  await createDockerNetwork(networkName);

  final List<_RelayStartPlan> relayStartPlans = _relayStartPlans(
    context: context,
    selfRelayVersions: selfRelayVersions,
  );
  final Future<List<RelayVersionPair>> relayPairs = Future.wait([
    for (final _RelayStartPlan plan in relayStartPlans)
      _startRelayVersionPair(
        context: context,
        testLogger: testLogger,
        relayVersion: plan.relayVersion,
        normalRelayAtsign: plan.normalRelayAtsign,
        relay443Atsign: plan.relay443Atsign,
        networkName: networkName,
      ),
  ]);
  final Future<RelayVersionPair> productionRelay = _startRelayVersionPair(
    context: context,
    testLogger: testLogger,
    relayVersion: productionRelayVersion,
    normalRelayAtsign: context.productionRelayAtsigns[0],
    relay443Atsign: context.productionRelayAtsigns[1],
    networkName: networkName,
  );

  Future<RelayDaemonTarget> startDaemon(
    NoPortsVersion version, {
    String? daemonAtsign,
    String? clientAtsign,
    String nameSuffix = '',
  }) => _startDaemonTarget(
    context: context,
    testLogger: testLogger,
    daemonVersion: version,
    networkName: networkName,
    daemonAtsign: daemonAtsign ?? context.daemonAtsign,
    clientAtsign: clientAtsign ?? context.clientAtsign,
    nameSuffix: nameSuffix,
  );

  final Map<String, Future<RelayDaemonTarget>> daemons = {
    for (final NoPortsVersion version in daemonVersions)
      _versionKey(version): startDaemon(version),
  };
  Future<RelayDaemonTarget> daemonFor(NoPortsVersion version) =>
      daemons[_versionKey(version)] ??= startDaemon(version);

  final NoPortsVersion branchDart = NoPortsVersion(
    language: Language.dart,
    version: 'current',
  );
  final NoPortsVersion branchC = NoPortsVersion(
    language: Language.c,
    version: 'current',
  );
  final Future<RelayDaemonTarget> branchDaemon = daemonFor(branchDart);
  final Future<RelayDaemonTarget> releasedDaemon = daemonFor(
    context.releasedVersion,
  );
  final Future<RelayDaemonTarget> branchCDaemon = daemonFor(branchC);
  final Future<RelayDaemonTarget> pqDaemon = startDaemon(
    branchDart,
    daemonAtsign: context.pqDaemonAtsign,
    clientAtsign: context.pqClientAtsign,
    nameSuffix: '_pq',
  );

  final (
    List<RelayVersionPair> startedRelayPairs,
    RelayVersionPair startedProductionRelay,
    List<RelayDaemonTarget> startedDaemonTargets,
    RelayDaemonTarget startedBranchDaemon,
    RelayDaemonTarget startedReleasedDaemon,
    RelayDaemonTarget startedBranchCDaemon,
    RelayDaemonTarget startedPqDaemon,
  ) = await (
    relayPairs,
    productionRelay,
    Future.wait([
      for (final NoPortsVersion version in daemonVersions) daemonFor(version),
    ]),
    branchDaemon,
    releasedDaemon,
    branchCDaemon,
    pqDaemon,
  ).wait;
  return NptRelayEnvironment(
    networkName: networkName,
    relayPairs: startedRelayPairs,
    productionRelay: startedProductionRelay,
    daemonTargets: startedDaemonTargets,
    branchDaemon: startedBranchDaemon,
    releasedDaemon: startedReleasedDaemon,
    branchCDaemon: startedBranchCDaemon,
    pqDaemon: startedPqDaemon,
  );
}

String _versionKey(NoPortsVersion version) =>
    '${version.language.name}:${version.version}';

/// The `sshnp -s` setup for each daemon the environment started, with that
/// daemon.
List<({RelayDaemonTarget daemonTarget, Future<RelayTestResult> Function() run})>
runRelay001MinusSFlagSetup({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
}) {
  final RelayTestLogger testLogger = RelayTestLogger(
    logsDirectory: context.logsDirectory,
    testName: relay001MinusSFlagTestName,
  );
  final NoPortsVersion clientVersion = NoPortsVersion(
    language: Language.dart,
    version: 'current',
  );

  return [
    for (final RelayDaemonTarget daemonTarget in environment.allDaemonTargets)
      (
        daemonTarget: daemonTarget,
        run: () => _runRelay001MinusSFlagSetup(
          context: context,
          testLogger: testLogger,
          environment: environment,
          clientVersion:
              clientReachesDaemon(clientVersion, daemonTarget.daemonVersion)
              ? clientVersion
              : context.releasedVersion,
          daemonTarget: daemonTarget,
        ),
      ),
  ];
}

Future<void> stopNptRelayEnvironment(NptRelayEnvironment? environment) async {
  if (environment == null) {
    return;
  }
  await Future.wait([
    for (final RelayDaemonTarget daemonTarget in environment.allDaemonTargets)
      stopDockerInstanceQuietly(daemonTarget.daemonInstance),
    for (final RelayVersionPair relayPair in [
      ...environment.relayPairs,
      environment.productionRelay,
    ]) ...[
      stopDockerInstanceQuietly(relayPair.normalRelay.relayInstance),
      stopDockerInstanceQuietly(relayPair.relay443.relayInstance),
    ],
  ]);
  await removeDockerNetwork(environment.networkName);
}

/// The branch relay matrix's cells for [relayCase]: every client in
/// [clientVersions], daemon of `--daemon-versions` and self relay, with at
/// least one of the three built from the checkout.
List<RelayCell> branchRelayMatrixCells({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required List<NoPortsVersion> clientVersions,
  required NptRelayCase relayCase,
}) {
  return [
    for (final NoPortsVersion clientVersion in clientVersions)
      for (final RelayDaemonTarget daemonTarget in environment.daemonTargets)
        for (final RelayVersionPair relayPair in environment.relayPairs)
          if (_hasCurrentVersion(
                clientVersion,
                daemonTarget.daemonVersion,
                relayPair.relayVersion,
              ) &&
              clientReachesDaemon(clientVersion, daemonTarget.daemonVersion) &&
              _supportsRelayCase(
                clientVersion,
                daemonTarget.daemonVersion,
                relayPair.relayVersion,
                relayCase,
              ) &&
              _relayAcceptsAuthentication(
                clientVersion,
                daemonTarget.daemonVersion,
                relayPair.relayVersion,
                relayCase,
              ))
            RelayCell(
              title:
                  branchRelayMatrixTitle(
                    clientIsBranch: clientVersion.version == 'current',
                    daemonIsBranch:
                        daemonTarget.daemonVersion.version == 'current',
                    relayIsBranch: relayPair.relayVersion.version == 'current',
                    mode: relayCase.mode,
                  ) ??
                  relayCase.testName,
              clientVersion: clientVersion,
              daemonTarget: daemonTarget,
              relay: relayCase.relayUses443
                  ? relayPair.relay443
                  : relayPair.normalRelay,
              relayCase: relayCase,
            ),
  ];
}

/// [cells], each whose daemon's `sshnp -s` setup failed blocked by that
/// failure; [failedSetups] maps a daemon's container name to its failure.
List<RelayCell> blockCellsOfFailedSetups(
  List<RelayCell> cells,
  Map<String, String> failedSetups,
) => [
  for (final RelayCell cell in cells)
    switch (failedSetups[cell.daemonTarget.daemonInstance.containerName]) {
      final String failure when cell.blockedBy == null => cell.blocked(failure),
      _ => cell,
    },
];

/// The outer retries [cell] gets: none through the production relay, so a
/// relay that fails every session reports within the job's time limit, and
/// [maxRetries] otherwise.
int outerRetriesFor(RelayCell cell, int maxRetries) =>
    cell.relay.isProduction ? 0 : maxRetries;

/// [cells] split into those that may run together and those that run one at
/// a time after them: a refusal, whose relay logs no session id beside it, is
/// then the only session its relay sees.
({List<RelayCell> together, List<RelayCell> alone}) scheduleRelayCells(
  List<RelayCell> cells,
) => (
  together: [
    for (final RelayCell cell in cells)
      if (cell.relayCase.expectSuccess) cell,
  ],
  alone: [
    for (final RelayCell cell in cells)
      if (!cell.relayCase.expectSuccess) cell,
  ],
);

/// Runs each of [cells] as one test, numbering them from [firstCellNumber]
/// so their logs stay apart.
List<Future<RelayTestResult> Function()> runRelayCells({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required List<RelayCell> cells,
  int firstCellNumber = 1,
}) {
  return [
    for (final (int index, RelayCell cell) in cells.indexed)
      () => _runRelayCell(
        context: context,
        environment: environment,
        cell: cell,
        cellNumber: firstCellNumber + index,
      ),
  ];
}

/// Starts a branch relay on normal ports as [relayAtsign] with the keyfile
/// [keys], its container and logs named by [kind].
Future<RelayInstanceCase> startBranchRelay({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required String relayAtsign,
  required File keys,
  required String kind,
}) => _startRelayInstanceCase(
  context: context,
  testLogger: RelayTestLogger(
    logsDirectory: context.logsDirectory,
    testName: nptRelayTestName,
  ),
  relayVersion: NoPortsVersion(language: Language.dart, version: 'current'),
  relayAtsign: relayAtsign,
  relayOnly443: false,
  networkName: environment.networkName,
  keys: keys,
  kind: kind,
);

bool _hasCurrentVersion(
  NoPortsVersion clientVersion,
  NoPortsVersion daemonVersion,
  NoPortsVersion relayVersion,
) {
  return clientVersion.version == 'current' ||
      daemonVersion.version == 'current' ||
      relayVersion.version == 'current';
}

List<_RelayStartPlan> _relayStartPlans({
  required RelayTestsContext context,
  required List<NoPortsVersion> selfRelayVersions,
}) {
  final List<_RelayStartPlan> plans = [];
  int atsignIndex = 0;
  for (final NoPortsVersion selfRelayVersion in selfRelayVersions) {
    plans.add(
      _RelayStartPlan(
        relayVersion: selfRelayVersion,
        normalRelayAtsign: context.selfRelayAtsigns[atsignIndex],
        relay443Atsign: context.selfRelayAtsigns[atsignIndex + 1],
      ),
    );
    atsignIndex += 2;
  }
  return plans;
}

Future<RelayVersionPair> _startRelayVersionPair({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion relayVersion,
  required String normalRelayAtsign,
  required String relay443Atsign,
  required String networkName,
}) async {
  final List<RelayInstanceCase> relays = await Future.wait([
    _startRelayInstanceCase(
      context: context,
      testLogger: testLogger,
      relayVersion: relayVersion,
      relayAtsign: normalRelayAtsign,
      relayOnly443: false,
      networkName: networkName,
    ),
    _startRelayInstanceCase(
      context: context,
      testLogger: testLogger,
      relayVersion: relayVersion,
      relayAtsign: relay443Atsign,
      relayOnly443: true,
      networkName: networkName,
    ),
  ]);
  return RelayVersionPair(
    relayVersion: relayVersion,
    normalRelay: relays.firstWhere((relay) => !relay.relayOnly443),
    relay443: relays.firstWhere((relay) => relay.relayOnly443),
  );
}

Future<RelayInstanceCase> _startRelayInstanceCase({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion relayVersion,
  required String relayAtsign,
  required bool relayOnly443,
  required String networkName,
  File? keys,
  String? kind,
}) async {
  final String metadata = sanitizeForDockerName(
    'self_${kind ?? (relayOnly443 ? '443' : 'normal')}'
    '_r_${relayVersion.language.name}_${relayVersion.version}',
    maxLength: 48,
  );
  final String relayAlias = sanitizeForDockerName(
    'relay_${context.testRunId}_$metadata',
    maxLength: 48,
  );
  final DockerInstance relay = await _startSelfRelay(
    context: context,
    testLogger: testLogger,
    relayVersion: relayVersion,
    relayAtsign: relayAtsign,
    relayOnly443: relayOnly443,
    networkName: networkName,
    relayAlias: relayAlias,
    metadata: metadata,
    keys: keys,
  );
  await waitForLogMessage(relay, 'monitor started');
  return RelayInstanceCase(
    relayVersion: relayVersion,
    relayAtsign: relayAtsign,
    relayOnly443: relayOnly443,
    relayInstance: relay,
    relayAlias: relayAlias,
    metadata: metadata,
    build: relayVersion == productionRelayVersion
        ? 'production ${context.productionRelayImage.fullImageName}'
        : buildName(relayVersion, context.releasedVersion),
  );
}

Future<RelayDaemonTarget> _startDaemonTarget({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion daemonVersion,
  required String networkName,
  required String daemonAtsign,
  required String clientAtsign,
  String nameSuffix = '',
}) async {
  final String deviceName = _daemonDeviceName(context, daemonVersion);
  final DockerInstance daemon = await _startDaemon(
    context: context,
    testLogger: testLogger,
    daemonVersion: daemonVersion,
    networkName: networkName,
    deviceName: deviceName,
    daemonAtsign: daemonAtsign,
    clientAtsign: clientAtsign,
    nameSuffix: nameSuffix,
  );
  await waitForLogMessage(daemon, 'monitor started');
  return RelayDaemonTarget(
    daemonVersion: daemonVersion,
    deviceName: deviceName,
    daemonInstance: daemon,
    daemonAtsign: daemonAtsign,
    clientAtsign: clientAtsign,
  );
}

/// The part of a container's log written after [start], read from the
/// files that hold its whole life.
class _LogWindow {
  final List<(File, int)> _starts;

  _LogWindow._(this._starts);

  static Future<_LogWindow> start(
    DockerInstance instance,
  ) async => _LogWindow._([
    for (final File? file in [instance.stdoutLogFile, instance.stderrLogFile])
      if (file != null) (file, await file.exists() ? await file.length() : 0),
  ]);

  Future<String> read() async {
    final StringBuffer text = StringBuffer();
    for (final (File file, int offset) in _starts) {
      if (!await file.exists()) continue;
      final List<int> bytes = await file.readAsBytes();
      if (bytes.length > offset) {
        text.write(utf8.decode(bytes.sublist(offset), allowMalformed: true));
      }
    }
    return text.toString();
  }
}

/// Runs [check] until it returns null or [within] passes, returning its last
/// answer, so a log line written just after a client exits still counts.
Future<String?> _eventually(
  Future<String?> Function() check, {
  Duration within = const Duration(seconds: 5),
}) async {
  final Stopwatch stopwatch = Stopwatch()..start();
  while (true) {
    final String? failure = await check();
    if (failure == null || stopwatch.elapsed >= within) return failure;
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

Future<String> _readLog(File? file) async =>
    file != null && await file.exists() ? await file.readAsString() : '';

/// Why a session that worked does not pass [cell]'s checks of the relay's
/// log, or null when it does.
Future<String?> _sessionLogFailure({
  required RelayCell cell,
  required DockerInstance client,
  required _LogWindow relayLog,
}) async {
  if (!cell.checksPortRequest && !cell.checksEscr) return null;
  return _eventually(() async {
    final String? sessionId = connectedSessionId(
      await _readLog(client.stderrLogFile),
    );
    if (sessionId == null) {
      return 'the client\'s log names no connected session';
    }
    final String log = await relayLog.read();
    if (!relayRecordsPortRequest(log, sessionId)) {
      return 'the ${cell.relay.optionName} relay\'s log records no port '
          'request for session $sessionId';
    }
    if (cell.checksEscr) {
      final Set<String> sides = escrVerifiedSides(
        log,
        sessionId: sessionId,
        atSignA: cell.daemonTarget.clientAtsign,
        atSignB: cell.daemonTarget.daemonAtsign,
      );
      if (sides.length != 2) {
        return 'the ${cell.relay.optionName} relay\'s log shows ESCR verified '
            'for ${sides.isEmpty ? 'neither side' : 'side ${sides.join()} only'}'
            ' of session $sessionId';
      }
    }
    return null;
  });
}

Future<RelayTestResult> _runRelayCell({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required RelayCell cell,
  required int cellNumber,
}) async {
  final RelayTestLogger testLogger = RelayTestLogger(
    logsDirectory: context.logsDirectory,
    testName: cell.relayCase.testName,
  );
  final RelayDaemonTarget daemonTarget = cell.daemonTarget;
  final RelayInstanceCase relayInstanceCase = cell.relay;
  final NptRelayCase relayCase = cell.relayCase;
  final String metadata = _metadata(
    context: context,
    cellNumber: cellNumber,
    clientVersion: cell.clientVersion,
    daemonVersion: daemonTarget.daemonVersion,
    relayInstanceCase: relayInstanceCase,
    relayCase: relayCase,
  );
  RelayTestResult result({
    required bool passed,
    int exitCode = 1,
    String? why,
  }) => _relayTestResult(
    context: context,
    cell: cell,
    status: passed ? TestStatus.passed : TestStatus.failed,
    exitCode: exitCode,
    failure: why,
  );
  final String extra = result(passed: false).extra;
  printTestStart(testName: cell.title, extra: extra);

  if (cell.blockedBy != null) {
    final RelayTestResult blocked = result(passed: false, why: cell.blockedBy);
    printTestResult(testResult: blocked, extra: extra);
    print('Not run: ${cell.blockedBy}');
    return blocked;
  }

  DockerInstance? client;
  LogFragment? daemonLogFragment;
  LogFragment? relayLogFragment;
  try {
    int exitCode = 1;
    String? failure;
    for (int attempt = 1; attempt <= 2; attempt++) {
      final String attemptMetadata = attempt == 1
          ? metadata
          : '${metadata}_retry$attempt';
      daemonLogFragment = _createDaemonLogFragment(
        testLogger: testLogger,
        daemonTarget: daemonTarget,
        metadata: attemptMetadata,
      );
      relayLogFragment = _createRelayLogFragment(
        testLogger: testLogger,
        relayInstanceCase: relayInstanceCase,
        metadata: attemptMetadata,
      );
      await daemonLogFragment.start();
      await relayLogFragment.start();
      final _LogWindow relayLog = await _LogWindow.start(
        relayInstanceCase.relayInstance,
      );
      client = await _runClientCommand(
        context: context,
        testLogger: testLogger,
        clientVersion: cell.clientVersion,
        daemonTarget: daemonTarget,
        relayInstanceCase: relayInstanceCase,
        relayCase: relayCase,
        networkName: environment.networkName,
        metadata: attemptMetadata,
      );
      exitCode = await client.process!.exitCode.timeout(
        _clientTimeout,
        onTimeout: () {
          client!.process!.kill(ProcessSignal.sigterm);
          return 124;
        },
      );
      if (relayCase.expectSuccess) {
        failure = exitCode == 0
            ? await _sessionLogFailure(
                cell: cell,
                client: client,
                relayLog: relayLog,
              )
            : 'the session did not work (client exit $exitCode)';
      } else {
        final DockerInstance refused = client;
        failure = await _eventually(
          () async => refusalFailure(
            containerExitCode: exitCode,
            clientStdout: await _readLog(refused.stdoutLogFile),
            relayLog: await relayLog.read(),
          ),
        );
      }
      await daemonLogFragment.stop();
      await relayLogFragment.stop();
      if (relayCase.expectSuccess && failure != null && attempt < 2) {
        print('Retrying ${cell.title} $extra: $failure');
        await stopDockerInstanceQuietly(client);
        client = null;
        await Future<void>.delayed(const Duration(seconds: 3));
        continue;
      }
      if (failure == null && attempt > 1) {
        print('${cell.title} $extra passed on attempt $attempt');
      }
      break;
    }

    final RelayTestResult outcome = result(
      passed: failure == null,
      exitCode: exitCode,
      why: failure,
    );
    printTestResult(testResult: outcome, extra: extra);
    if (failure != null) {
      print('Failed because $failure');
      await _printFailureLogs(
        client,
        daemonTarget.daemonInstance,
        relayInstanceCase: relayInstanceCase,
        daemonLogFragment: daemonLogFragment,
        relayLogFragment: relayLogFragment,
      );
    }
    return outcome;
  } catch (e) {
    await _stopLogFragmentQuietly(daemonLogFragment);
    await _stopLogFragmentQuietly(relayLogFragment);
    final RelayTestResult outcome = result(passed: false, why: '$e');
    printTestResult(testResult: outcome, extra: extra);
    print('Relay test exception: $e');
    await _printFailureLogs(
      client,
      daemonTarget.daemonInstance,
      relayInstanceCase: relayInstanceCase,
      daemonLogFragment: daemonLogFragment,
      relayLogFragment: relayLogFragment,
    );
    return outcome;
  } finally {
    await _stopLogFragmentQuietly(daemonLogFragment);
    await _stopLogFragmentQuietly(relayLogFragment);
    await stopDockerInstanceQuietly(client);
  }
}

Future<RelayTestResult> _runRelay001MinusSFlagSetup({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NptRelayEnvironment environment,
  required NoPortsVersion clientVersion,
  required RelayDaemonTarget daemonTarget,
}) async {
  final String metadata = sanitizeForDockerName(
    '${context.testRunId}_bootstrap'
    '_c_${clientVersion.language.name}_${clientVersion.version}'
    '_d_${daemonTarget.daemonVersion.language.name}'
    '_${daemonTarget.daemonVersion.version}'
    '_${daemonTarget.daemonAtsign}',
    maxLength: 64,
  );
  RelayTestResult result(TestStatus status, int exitCode) => RelayTestResult(
    testName: relay001MinusSFlagTestName,
    clientBuild:
        '${buildName(clientVersion, context.releasedVersion)} '
        '${daemonTarget.clientAtsign}',
    daemonBuild:
        '${buildName(daemonTarget.daemonVersion, context.releasedVersion)} '
        '${daemonTarget.daemonAtsign}',
    relayBuild: 'bootstrap ${context.bootstrapRelayAtsign}',
    caseName: 'bootstrap_ssh_key_setup',
    clientMode: payloadRelayAuthMode,
    relayMode: 'normal',
    expectedSuccess: true,
    status: status,
    exitCode: exitCode,
  );
  final String extra = result(TestStatus.failed, 1).extra;
  printTestStart(testName: relay001MinusSFlagTestName, extra: extra);

  DockerInstance? client;
  LogFragment? daemonLogFragment;
  try {
    daemonLogFragment = _createDaemonLogFragment(
      testLogger: testLogger,
      daemonTarget: daemonTarget,
      metadata: metadata,
    );
    await daemonLogFragment.start();
    client = await _runSshnpPrimeCommand(
      context: context,
      testLogger: testLogger,
      clientVersion: clientVersion,
      daemonTarget: daemonTarget,
      networkName: environment.networkName,
      metadata: metadata,
    );
    final int exitCode = await client.process!.exitCode.timeout(
      _clientTimeout,
      onTimeout: () {
        client!.process!.kill(ProcessSignal.sigterm);
        return 124;
      },
    );
    await daemonLogFragment.stop();
    final RelayTestResult outcome = result(
      exitCode == 0 ? TestStatus.passed : TestStatus.failed,
      exitCode,
    );
    printTestResult(testResult: outcome, extra: extra);
    if (exitCode != 0) {
      await _printFailureLogs(
        client,
        daemonTarget.daemonInstance,
        daemonLogFragment: daemonLogFragment,
      );
    }
    return outcome;
  } catch (e) {
    await _stopLogFragmentQuietly(daemonLogFragment);
    final RelayTestResult outcome = result(TestStatus.failed, 1);
    printTestResult(testResult: outcome, extra: extra);
    print('Relay $relay001MinusSFlagTestName exception: $e');
    await _printFailureLogs(
      client,
      daemonTarget.daemonInstance,
      daemonLogFragment: daemonLogFragment,
    );
    return outcome;
  } finally {
    await _stopLogFragmentQuietly(daemonLogFragment);
    await stopDockerInstanceQuietly(client);
  }
}

/// Records [command] for [containerName] and refuses it when it reaches
/// outside the run, or, for a production relay, when it is not given the
/// run's atDirectory, its relay atSign and that atSign's run keyfile.
void _admitContainer(
  RelayTestsContext context,
  String containerName,
  List<String> command, {
  String? productionRelayAtsign,
}) {
  final List<String> violations = [
    ...isolationViolations(
      command,
      rootDomain: context.rootDomain,
      runAtsigns: context.runAtsigns,
    ),
    if (productionRelayAtsign != null)
      ...productionRelayViolations(
        command,
        rootDomain: context.rootDomain,
        relayAtsign: productionRelayAtsign,
        keyfileName: path.basename(
          context.apkamKeys[productionRelayAtsign]!.path,
        ),
      ),
  ];
  context.startedContainers.add((
    containerName: containerName,
    command: command,
    violations: violations,
  ));
  if (violations.isNotEmpty) {
    throw Exception(
      'refused to start $containerName: ${violations.join('; ')}',
    );
  }
}

Future<DockerInstance> _startDaemon({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion daemonVersion,
  required String networkName,
  required String deviceName,
  required String daemonAtsign,
  required String clientAtsign,
  String nameSuffix = '',
}) async {
  final DockerImage dockerImage = _dockerImageForVersion(
    context: context,
    version: daemonVersion,
  );
  final File daemonApkamKeysFile = context.keysFor(daemonAtsign, daemonVersion);
  final String containerKeyFilePath =
      '/atsign/.atsign/keys/${path.basename(daemonApkamKeysFile.path)}';
  final String uniqueIdentifier =
      '_relay_daemon_${daemonVersion.language.name}_${daemonVersion.version}'
      '$nameSuffix';
  final List<String> command = [
    '/bin/bash',
    '-c',
    'sudo service ssh start && '
        '/usr/local/bin/sshnpd '
        '-a $daemonAtsign '
        '-m $clientAtsign '
        '-k $containerKeyFilePath '
        '--root-domain ${context.rootDomain} '
        '-d $deviceName '
        '-v -s -u'
        '${legacyEncryptionArgs(daemonVersion).map((a) => ' $a').join()}',
  ];
  _admitContainer(context, uniqueIdentifier, command);
  return runDockerInstance(
    dockerImage: dockerImage,
    testRunId: context.testRunId,
    logsDirectory: testLogger.daemonsDirectory,
    uniqueIdentifier: uniqueIdentifier,
    networkName: networkName,
    additionalDockerArgs: hostGatewayAddHostArgs(),
    entrypoint: command,
    volumeMappings: [
      keyfileVolume(daemonApkamKeysFile),
    ],
  );
}

Future<DockerInstance> _startSelfRelay({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion relayVersion,
  required String relayAtsign,
  required bool relayOnly443,
  required String networkName,
  required String relayAlias,
  required String metadata,
  File? keys,
}) async {
  final bool production = relayVersion == productionRelayVersion;
  final DockerImage dockerImage = production
      ? context.productionRelayImage
      : _dockerImageForVersion(context: context, version: relayVersion);
  final File relayApkamKeysFile = keys ?? context.apkamKeys[relayAtsign]!;
  final String containerKeyFilePath =
      '/atsign/.atsign/keys/${path.basename(relayApkamKeysFile.path)}';
  // NOTE the image atsigncompany/srvd:latest names has srvd as its
  // entrypoint, so it takes the flags alone.
  final List<String> command = [
    if (!production) '/usr/local/bin/srvd',
    '-a',
    relayAtsign,
    '-k',
    containerKeyFilePath,
    '--root-domain',
    context.rootDomain,
    '--ip',
    relayAlias,
    '-v',
    if (relayOnly443) ...['--443'],
    if (!production) ...legacyEncryptionArgs(relayVersion),
  ];
  final String uniqueIdentifier =
      '_relay_${relayVersion.language.name}_${relayVersion.version}_$metadata';
  _admitContainer(
    context,
    uniqueIdentifier,
    command,
    productionRelayAtsign: production ? relayAtsign : null,
  );
  return runDockerInstance(
    dockerImage: dockerImage,
    testRunId: context.testRunId,
    logsDirectory: testLogger.relaysDirectory,
    uniqueIdentifier: uniqueIdentifier,
    networkName: networkName,
    networkAlias: relayAlias,
    // NOTE the 443 relay needs --user root.
    additionalDockerArgs: [
      ...hostGatewayAddHostArgs(),
      if (relayOnly443) ...['--user', 'root'],
    ],
    entrypoint: command,
    volumeMappings: [
      keyfileVolume(relayApkamKeysFile),
    ],
  );
}

LogFragment _createDaemonLogFragment({
  required RelayTestLogger testLogger,
  required RelayDaemonTarget daemonTarget,
  required String metadata,
}) {
  return daemonTarget.daemonInstance.createLogFragment(
    stdoutFile: testLogger.getDaemonStdoutLogFile(
      daemonVersion: daemonTarget.daemonVersion,
      deviceName: daemonTarget.deviceName,
      testMetadata: metadata,
    ),
    stderrFile: testLogger.getDaemonStderrLogFile(
      daemonVersion: daemonTarget.daemonVersion,
      deviceName: daemonTarget.deviceName,
      testMetadata: metadata,
    ),
    printCommand: false,
  );
}

LogFragment _createRelayLogFragment({
  required RelayTestLogger testLogger,
  required RelayInstanceCase relayInstanceCase,
  required String metadata,
}) {
  return relayInstanceCase.relayInstance.createLogFragment(
    stdoutFile: testLogger.getRelayStdoutLogFile(
      relayVersion: relayInstanceCase.relayVersion,
      relayKind: relayInstanceCase.optionName,
      testMetadata: metadata,
    ),
    stderrFile: testLogger.getRelayStderrLogFile(
      relayVersion: relayInstanceCase.relayVersion,
      relayKind: relayInstanceCase.optionName,
      testMetadata: metadata,
    ),
    printCommand: false,
  );
}

Future<DockerInstance> _runClientCommand({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion clientVersion,
  required RelayDaemonTarget daemonTarget,
  required RelayInstanceCase relayInstanceCase,
  required NptRelayCase relayCase,
  required String networkName,
  required String metadata,
}) {
  final DockerImage dockerImage = _dockerImageForVersion(
    context: context,
    version: clientVersion,
  );
  final NoPortsVersion daemonVersion = daemonTarget.daemonVersion;
  final File clientApkamKeysFile = context.keysFor(
    daemonTarget.clientAtsign,
    clientVersion,
  );
  final String containerKeyFilePath =
      '/atsign/.atsign/keys/${path.basename(clientApkamKeysFile.path)}';
  final String script = _clientScript(
    context: context,
    clientVersion: clientVersion,
    daemonTarget: daemonTarget,
    relayInstanceCase: relayInstanceCase,
    relayCase: relayCase,
    clientKeyPath: containerKeyFilePath,
  );
  final DockerInstance dockerInstance = DockerInstance(
    dockerImage: dockerImage,
    testRunId: context.testRunId,
    uniqueIdentifier: '_$metadata',
  );
  final List<String> command = ['/bin/bash', '-c', script];
  _admitContainer(context, dockerInstance.containerName, command);
  return dockerInstance
      .run(
        networkName: networkName,
        additionalDockerArgs: hostGatewayAddHostArgs(),
        entrypoint: command,
        volumeMappings: [
          keyfileVolume(clientApkamKeysFile),
        ],
        stdoutLogFile: testLogger.getClientStdoutLogFile(
          clientVersion: clientVersion,
          daemonVersion: daemonVersion,
          relayVersion: relayInstanceCase.relayVersion,
          testMetadata: metadata,
        ),
        stderrLogFile: testLogger.getClientStderrLogFile(
          clientVersion: clientVersion,
          daemonVersion: daemonVersion,
          relayVersion: relayInstanceCase.relayVersion,
          testMetadata: metadata,
        ),
      )
      .then((_) => dockerInstance);
}

Future<DockerInstance> _runSshnpPrimeCommand({
  required RelayTestsContext context,
  required RelayTestLogger testLogger,
  required NoPortsVersion clientVersion,
  required RelayDaemonTarget daemonTarget,
  required String networkName,
  required String metadata,
}) {
  final DockerImage dockerImage = _dockerImageForVersion(
    context: context,
    version: clientVersion,
  );
  final NoPortsVersion daemonVersion = daemonTarget.daemonVersion;
  final File clientApkamKeysFile = context.keysFor(
    daemonTarget.clientAtsign,
    clientVersion,
  );
  final String containerKeyFilePath =
      '/atsign/.atsign/keys/${path.basename(clientApkamKeysFile.path)}';
  final List<String> sshnpArgs = [
    '/usr/local/bin/sshnp',
    '-f',
    daemonTarget.clientAtsign,
    '-t',
    daemonTarget.daemonAtsign,
    '-i',
    '/atsign/.ssh/id_ed25519',
    '-d',
    daemonTarget.deviceName,
    '-h',
    context.bootstrapRelayAtsign,
    '-u',
    _remoteUsername,
    '--root-domain',
    context.rootDomain,
    '-s',
    '-k',
    containerKeyFilePath,
    ...legacyEncryptionArgs(clientVersion),
    ..._sshnpNonInteractiveArgs(
      clientVersion: clientVersion,
      daemonVersion: daemonVersion,
    ),
  ];
  final String script = 'set -e\n${sshnpArgs.map(_shellQuote).join(' ')}\n';
  final DockerInstance dockerInstance = DockerInstance(
    dockerImage: dockerImage,
    testRunId: context.testRunId,
    uniqueIdentifier: '_$metadata',
  );
  final List<String> command = ['/bin/bash', '-c', script];
  _admitContainer(context, dockerInstance.containerName, command);
  return dockerInstance
      .run(
        networkName: networkName,
        additionalDockerArgs: hostGatewayAddHostArgs(),
        entrypoint: command,
        volumeMappings: [
          keyfileVolume(clientApkamKeysFile),
        ],
        stdoutLogFile: testLogger.getClientStdoutLogFile(
          clientVersion: clientVersion,
          daemonVersion: daemonVersion,
          testMetadata: metadata,
        ),
        stderrLogFile: testLogger.getClientStderrLogFile(
          clientVersion: clientVersion,
          daemonVersion: daemonVersion,
          testMetadata: metadata,
        ),
      )
      .then((_) => dockerInstance);
}

String _clientScript({
  required RelayTestsContext context,
  required NoPortsVersion clientVersion,
  required RelayDaemonTarget daemonTarget,
  required RelayInstanceCase relayInstanceCase,
  required NptRelayCase relayCase,
  required String clientKeyPath,
}) {
  final List<String> relayAuthArgs = [
    if (relayCase.relayAuthMode == escrRelayAuthMode) ...[
      '--relay-auth-mode',
      'escr',
    ],
    if (relayCase.clientUses443) '--443',
  ];
  if (relayCase.clientStyle == RelayClientStyle.sshnp) {
    final List<String> sshnpArgs = [
      '/usr/local/bin/sshnp',
      '-f',
      daemonTarget.clientAtsign,
      '-t',
      daemonTarget.daemonAtsign,
      '-d',
      daemonTarget.deviceName,
      '-h',
      relayInstanceCase.relayAtsign,
      '-u',
      _remoteUsername,
      '-i',
      '/atsign/.ssh/id_ed25519',
      '--root-domain',
      context.rootDomain,
      '--ssh-client',
      'openssh',
      '-x',
      '--verbose',
      '-k',
      clientKeyPath,
      ...relayAuthArgs,
      ...legacyEncryptionArgs(clientVersion),
    ];
    return '''
set -e
CMD=\$(${sshnpArgs.map(_shellQuote).join(' ')})
echo "sshnp printed: \$CMD"
case "\$CMD" in
  "ssh "*) ;;
  *) echo "sshnp printed no ssh command"; exit 1 ;;
esac
eval "\$CMD -o StrictHostKeyChecking=accept-new echo TEST PASSED"
''';
  }
  final List<String> nptArgs = [
    '/usr/local/bin/npt',
    '-f',
    daemonTarget.clientAtsign,
    '-t',
    daemonTarget.daemonAtsign,
    '-d',
    daemonTarget.deviceName,
    '-r',
    relayInstanceCase.relayAtsign,
    '--root-domain',
    context.rootDomain,
    '--remote-port',
    '22',
    '--exit-when-connected',
    '--verbose',
    '-k',
    clientKeyPath,
    ...relayAuthArgs,
    ...legacyEncryptionArgs(clientVersion),
  ];
  final String nptCommand = nptArgs.map(_shellQuote).join(' ');
  if (!relayCase.expectSuccess) {
    return '''
OUT=\$($nptCommand)
RC=\$?
echo "$nptOutputBegins"
echo "\$OUT"
echo "$nptOutputEnds"
echo "$nptExitCodePrefix\$RC"
exit \$RC
''';
  }
  return '''
set -e
PORT=\$($nptCommand)
echo "npt local port: \$PORT"
ssh -p "\$PORT" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -i /atsign/.ssh/id_ed25519 $_remoteUsername@localhost echo TEST PASSED
''';
}

List<String> _sshnpNonInteractiveArgs({
  required NoPortsVersion clientVersion,
  required NoPortsVersion daemonVersion,
}) {
  if (daemonVersion.language == Language.c) {
    return ['-x'];
  }
  if (versionIsAtLeast(
    clientVersion,
    NoPortsVersion(language: Language.dart, version: 'v5.0.0'),
  )) {
    return ['-x', '--no-ad', '--no-et'];
  }
  return const [];
}

Future<void> _printFailureLogs(
  DockerInstance? client,
  DockerInstance daemon, {
  RelayInstanceCase? relayInstanceCase,
  LogFragment? daemonLogFragment,
  LogFragment? relayLogFragment,
}) async {
  for (final (String label, DockerInstance? instance) in [
    ('client', client),
    ('daemon', daemon),
    ('relay', relayInstanceCase?.relayInstance),
  ]) {
    if (instance == null) {
      continue;
    }
    final File? stdout = instance.stdoutLogFile;
    final File? stderr = instance.stderrLogFile;
    if (stdout != null && await stdout.exists()) {
      print('$label stdout:\n${await stdout.readAsString()}');
    }
    if (stderr != null && await stderr.exists()) {
      print('$label stderr:\n${await stderr.readAsString()}');
    }
  }
  await _printLogFragment('daemon', daemonLogFragment);
  await _printLogFragment('relay', relayLogFragment);
}

Future<void> _printLogFragment(String label, LogFragment? fragment) async {
  if (fragment == null) {
    return;
  }
  if (await fragment.stdoutFile.exists()) {
    print(
      '$label stdout fragment:\n${await fragment.stdoutFile.readAsString()}',
    );
  }
  if (await fragment.stderrFile.exists()) {
    print(
      '$label stderr fragment:\n${await fragment.stderrFile.readAsString()}',
    );
  }
}

Future<void> _stopLogFragmentQuietly(LogFragment? fragment) async {
  if (fragment == null) {
    return;
  }
  try {
    await fragment.stop();
  } catch (_) {
    // Best-effort cleanup for log followers; test failure logging is still useful.
  }
}

DockerImage _dockerImageForVersion({
  required RelayTestsContext context,
  required NoPortsVersion version,
}) {
  return context.dockerImages.firstWhere(
    (image) =>
        image.language == version.language && image.tag == version.version,
    orElse: () => throw Exception(
      'Docker image for language ${version.language.name} and version ${version.version} not found in dockerImages list',
    ),
  );
}

bool _supportsRelayCase(
  NoPortsVersion clientVersion,
  NoPortsVersion daemonVersion,
  NoPortsVersion relayVersion,
  NptRelayCase relayCase,
) {
  if (!relayCase.clientUses443 &&
      relayCase.relayAuthMode != escrRelayAuthMode) {
    return true;
  }
  return _supportsEscr(clientVersion) &&
      _supportsEscr(daemonVersion) &&
      _supportsEscr(relayVersion);
}

/// Whether the relay of [relayVersion] accepts the relay authentication
/// [relayCase] needs from its client and daemon, saying so when it does not.
bool _relayAcceptsAuthentication(
  NoPortsVersion clientVersion,
  NoPortsVersion daemonVersion,
  NoPortsVersion relayVersion,
  NptRelayCase relayCase,
) {
  if (!relayCase.expectSuccess ||
      (!relayCase.clientUses443 &&
          relayCase.relayAuthMode != escrRelayAuthMode) ||
      relayAuthenticatesV6(clientVersion, daemonVersion, relayVersion)) {
    return true;
  }
  stdout.writeln(
    'Not run: ${relayCase.testName} (client ${clientVersion.language.name}:'
    '${clientVersion.version}, daemon ${daemonVersion.language.name}:'
    '${daemonVersion.version}, relay ${relayVersion.language.name}:'
    '${relayVersion.version}), since $oldRelayRefusesV6',
  );
  return false;
}

bool _supportsEscr(NoPortsVersion version) => versionIsAtLeast(
  version,
  NoPortsVersion(
    language: version.language,
    version: version.language == Language.c ? 'c1.1.0' : 'v5.10.0',
  ),
);

RelayTestResult _relayTestResult({
  required RelayTestsContext context,
  required RelayCell cell,
  required TestStatus status,
  required int exitCode,
  String? failure,
}) {
  final NptRelayCase relayCase = cell.relayCase;
  final String clientMode = [
    relayCase.relayAuthMode,
    if (relayCase.clientUses443) '443',
    if (relayCase.clientStyle == RelayClientStyle.sshnp) 'sshnp',
  ].join(',');
  return RelayTestResult(
    testName: cell.title,
    clientBuild:
        '${buildName(cell.clientVersion, context.releasedVersion)} '
        '${cell.daemonTarget.clientAtsign}',
    daemonBuild:
        '${buildName(cell.daemonTarget.daemonVersion, context.releasedVersion)} '
        '${cell.daemonTarget.daemonAtsign}',
    relayBuild: '${cell.relay.build} ${cell.relay.relayAtsign}',
    caseName: relayCase.metadata,
    clientMode: clientMode,
    relayMode: cell.relay.relayOnly443 ? '443' : 'normal',
    expectedSuccess: relayCase.expectSuccess,
    status: status,
    exitCode: exitCode,
    failure: failure,
  );
}

String _metadata({
  required RelayTestsContext context,
  required int cellNumber,
  required NoPortsVersion clientVersion,
  required NoPortsVersion daemonVersion,
  required RelayInstanceCase relayInstanceCase,
  required NptRelayCase relayCase,
}) {
  return sanitizeForDockerName(
    '${context.testRunId}_$cellNumber'
    '_${relayCase.metadata}'
    '_${relayInstanceCase.metadata}'
    '_c_${clientVersion.language.name}_${clientVersion.version}'
    '_d_${daemonVersion.language.name}_${daemonVersion.version}',
    maxLength: 64,
  );
}

String _daemonDeviceName(
  RelayTestsContext context,
  NoPortsVersion daemonVersion,
) {
  final String runId = sanitizeForDeviceName(context.testRunId, maxLength: 7);
  final String daemon =
      '${daemonVersion.language.name[0]}${_shortVersion(daemonVersion.version)}';
  return sanitizeForDeviceName('r${runId}_d$daemon', maxLength: 32);
}

String _shortVersion(String version) {
  if (version == 'current') {
    return 'c';
  }
  return version.replaceAll(RegExp(r'[^0-9]'), '');
}

String _shellQuote(String value) {
  return "'${value.replaceAll("'", "'\"'\"'")}'";
}
