import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/docker_utils.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/policy_tests/policy_flow_shared.dart';
import 'package:npe2e/policy_tests/policy_server.dart';
import 'package:npe2e/policy_tests/policy_test_case.dart';
import 'package:npe2e/policy_tests/policy_tests_context.dart';
import 'package:npe2e/policy_tests/policy_tests_logging.dart';
import 'package:npe2e/policy_tests/policy_tests_test_result.dart';
import 'package:npe2e/test_result.dart';
import 'package:npe2e/transcript.dart';
import 'package:noports_core/npa.dart' show NPAAuthCheckRequest;
import 'package:noports_core/npp.dart' as npp;
import 'package:path/path.dart' as path;

const String narrowDeviceTestName = 'narrow_device_test';

const String scenario14 =
    '14 The policy service answers checks under both key names';
const String scenario15 =
    "15 The policy service refuses a check under one device's name about "
    'another device';
const String scenario17 =
    '17 The policy service shares an events config for each device, up to a '
    'limit';
const String scenario24 =
    '24 The events receiver records events under both key names';

final NoPortsVersion _current = NoPortsVersion(
  language: Language.dart,
  version: 'current',
);

/// The narrow-device cases: scenario 14 for each daemon on this release, and
/// scenarios 15, 17 and 24 with the Dart daemon on this release. Each needs a
/// client and a policy service on this release; 17 and 24 use the npp_atserver
/// Atsign as their events receiver.
List<PolicyTestCase> getNarrowDeviceTestCases({
  required final PolicyTestsContext context,
  required final List<NoPortsVersion> clientVersions,
  required final List<NoPortsVersion> daemonVersions,
  required final List<NoPortsVersion> nppVersions,
}) {
  if (!clientVersions.contains(_current) || !nppVersions.contains(_current)) {
    return [];
  }
  final PolicyTestLogger testLogger = PolicyTestLogger(
    logsDirectory: context.logsDirectory,
    testName: narrowDeviceTestName,
  );
  final List<PolicyTestCase> cases = [];
  void add(
    String scenario,
    String label,
    NoPortsVersion daemonVersion,
    Future<void> Function(_NarrowRig rig) body,
  ) {
    final String tag =
        '${context.narrowDeviceName}_${label}_'
        '${daemonVersion.language.name[0]}';
    cases.add(
      PolicyTestCase(
        testName: scenario,
        tag: tag,
        clientVersion: _current,
        daemonVersion: daemonVersion,
        policyVersion: _current,
        policyAtsign: context.nppAtsign,
        run: () => _NarrowRig(
          context: context,
          testLogger: testLogger,
          transcript: Transcript(tag: tag, file: context.transcriptLogFile),
          scenario: scenario,
          label: label,
          daemonVersion: daemonVersion,
        ).run(body),
      ),
    );
  }

  for (final NoPortsVersion daemonVersion in daemonVersions) {
    if (daemonVersion.version != 'current') continue;
    add(scenario14, 's14', daemonVersion, _answersItsOwnCheck);
    if (daemonVersion.language != Language.dart) continue;
    add(scenario15, 's15', daemonVersion, _refusesAnotherDevice);
    add(scenario17, 's17', daemonVersion, _sharesDeviceEventsConfig);
    add(scenario24, 's24', daemonVersion, _recordsDeviceEvents);
  }
  return cases;
}

Future<void> _answersItsOwnCheck(_NarrowRig rig) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectSession(daemon);

  rig.stage = 'daemon asked under its device';
  final String logs = await _logsOf(daemon);
  final String deviceAsk = 'under __rpcs.${rig.device}.sshnp';
  _expectLine(logs, deviceAsk, 'the daemon asks under its device');
  for (final String reAsk in ['No decision', 'again under __rpcs.sshnp']) {
    if (logs.contains(reAsk)) {
      throw StateError(
        'the policy service answered under ${rig.device}.sshnp, so the '
        'daemon should not have asked again, but its log has "$reAsk"',
      );
    }
  }
}

Future<void> _refusesAnotherDevice(_NarrowRig rig) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();

  rig.stage = 'narrow AtClient';
  final AtClient atClient = await createPolicyAtClient(
    atsign: rig.context.daemonAtsign,
    apkamKeysFile: rig.context.narrowDaemonApkamKeysFile,
    rootDomain: rig.context.rootDomain,
    storageDirectory: Directory(
      path.join(rig.context.baseDirectory.path, 'atClientStorage', rig.tag),
    ),
  );
  try {
    final AtRpcClient asker = AtRpcClient(
      serverAtsign: rig.context.nppAtsign,
      atClient: atClient,
      baseNameSpace: '${rig.device}.sshnp',
      domainNameSpace: 'auth_checks',
      answererNameSpace: 'sshnp',
    );
    Future<Map<String, dynamic>> ask(String device) => asker
        .call(
          NPAAuthCheckRequest(
            daemonAtsign: rig.context.daemonAtsign,
            daemonDeviceName: device,
            daemonDeviceGroupName: policyDeviceGroupName,
            clientAtsign: rig.context.clientAtsign,
          ).toJson(),
        )
        .timeout(const Duration(seconds: 30));

    const String refusal = 'A device may ask only about itself';
    rig.stage = 'ask about its own device';
    final Map<String, dynamic> own = await ask(rig.device);
    rig.transcript.info('answer about ${rig.device}: $own');
    if (own['authorized'] != true) {
      throw StateError('a check about its own device was refused: $own');
    }

    final String other = '${rig.device}_other';
    rig.stage = 'ask about another device';
    final Map<String, dynamic> answer = await ask(other);
    rig.transcript.info('answer about $other: $answer');
    if (answer['authorized'] != false || answer['message'] != refusal) {
      throw StateError(
        'expected authorized false and "$refusal" for a check about $other, '
        'got $answer',
      );
    }
  } finally {
    await atClient.stop();
  }
}

Future<void> _sharesDeviceEventsConfig(_NarrowRig rig) async {
  await rig.startEventsReceiver();
  await rig.startNpp(eventLogging: true);
  await rig.allowSsh();
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectDeviceEventsConfig(daemon);
}

Future<void> _recordsDeviceEvents(_NarrowRig rig) async {
  final DockerInstance receiver = await rig.startEventsReceiver();
  await rig.startNpp(eventLogging: true);
  await rig.allowSsh();
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectDeviceEventsConfig(daemon);
  await rig.expectSession(daemon);

  final String daemonSender = '"sender":"${rig.context.daemonAtsign}"';
  final String relaySender = '"sender":"${rig.context.relayAtsign}"';
  final String device = '"device":"${rig.device}"';
  rig.stage = 'npevents records the daemon under its device';
  await _waitForLine(
    receiver,
    (line) => line.contains(daemonSender) && line.contains(device),
    'an event from ${rig.context.daemonAtsign} with $device',
  );
  rig.stage = 'npevents records the relay under the shared name';
  await _waitForLine(
    receiver,
    (line) => line.contains(relaySender),
    'an event from ${rig.context.relayAtsign}',
  );
}

/// One narrow-device case: the containers it starts, and the stage it has
/// reached, so a failure names where it stopped.
class _NarrowRig {
  final PolicyTestsContext context;
  final PolicyTestLogger testLogger;
  final Transcript transcript;
  final String scenario;
  final String label;
  final NoPortsVersion daemonVersion;

  String stage = 'setup';
  late final PolicyServer policyServer;
  bool _policyServerStarted = false;
  final List<DockerInstance> _containers = [];
  NppPolicyRules? _rules;

  _NarrowRig({
    required this.context,
    required this.testLogger,
    required this.transcript,
    required this.scenario,
    required this.label,
    required this.daemonVersion,
  });

  String get device => context.narrowDeviceName;

  String get tag => transcript.tag;

  String get _eventsAtsign => context.nppAtServerAtsign;

  DockerImage get _currentImage => context.dockerImages.firstWhere(
    (image) => image.language == Language.dart && image.tag == 'current',
  );

  Future<PolicyTestResult> run(Future<void> Function(_NarrowRig) body) async {
    transcript.section('$scenario: narrow device $device');
    try {
      await body(this);
      transcript.ok('$scenario passed');
      return _result(TestStatus.passed);
    } catch (e, st) {
      transcript.error('threw ${e.runtimeType} during "$stage"', e, st);
      return _result(
        TestStatus.failed,
        failure: PolicyTestFailure(
          stage: stage,
          reason: '$e',
          logFiles: [
            for (final DockerInstance c in _containers)
              if (c.stdoutLogFile != null) c.stdoutLogFile!,
            if (_policyServerStarted && policyServer.stdoutLogFile != null)
              policyServer.stdoutLogFile!,
          ],
          error: e,
          stackTrace: st,
        ),
      );
    } finally {
      await _tearDown();
    }
  }

  PolicyTestResult _result(TestStatus status, {PolicyTestFailure? failure}) =>
      PolicyTestResult(
        testName: scenario,
        clientVersion: _current,
        daemonVersion: daemonVersion,
        policyVersion: _current,
        status: status,
        exitCode: status == TestStatus.passed ? 0 : 1,
        tag: tag,
        failure: failure,
      );

  Future<DockerInstance> startEventsReceiver() async {
    stage = 'events receiver startup';
    final File keys = context.apkamKeys[_eventsAtsign]!;
    final String containerKeys =
        '/atsign/.atsign/keys/${path.basename(keys.path)}';
    final DockerInstance receiver = await runDockerInstance(
      dockerImage: _currentImage,
      testRunId: context.testRunId,
      logsDirectory: context.nppLogsDirectory,
      uniqueIdentifier: '_npevents_$label',
      entrypoint: [
        '/usr/local/bin/npevents',
        '-a',
        _eventsAtsign,
        '-k',
        containerKeys,
        '--root-domain',
        context.rootDomain,
        '-A',
        context.nppAtsign,
        '-v',
      ],
      additionalDockerArgs: hostGatewayAddHostArgs(),
      volumeMappings: [
        VolumeMapping(local: keys.absolute.path, container: containerKeys),
      ],
      printCommand: false,
    );
    _containers.add(receiver);
    await waitForLogMessage(
      receiver,
      'Shared AtEventLogger config',
      transcript: transcript,
    );
    return receiver;
  }

  Future<void> startNpp({required bool eventLogging}) async {
    stage = 'npp startup';
    policyServer = PolicyServer(
      type: PolicyServerType.npp,
      version: _current,
      atsign: context.nppAtsign,
      rootDomain: context.rootDomain,
      testRunId: context.testRunId,
      logsDirectory: context.nppLogsDirectory,
      apkamKeysFile: context.apkamKeys[context.nppAtsign]!,
      dockerImage: _currentImage,
      uniqueIdentifierSuffix: '_$label',
      additionalArgs: [
        '--persistence-method',
        'none',
        '--manager-allow-list',
        context.nppAtsign,
        if (eventLogging) ...['--event-logging-atsign', _eventsAtsign],
      ],
    );
    await policyServer.start();
    _policyServerStarted = true;
    await policyServer.ensureProcessMessage();
    transcript.ok('npp ready: ${policyServer.containerName}');
  }

  Future<void> allowSsh() async {
    stage = 'policy rules';
    final AtClient atClient = await createPolicyAtClient(
      atsign: context.nppAtsign,
      apkamKeysFile: context.apkamKeys[context.nppAtsign]!,
      rootDomain: context.rootDomain,
      storageDirectory: Directory(
        path.join(context.baseDirectory.path, 'atClientStorage', 'npp_$tag'),
      ),
    );
    final NppPolicyRules rules = NppPolicyRules(
      npp.NppClient(
        atClient: atClient,
        serverAtSign: context.nppAtsign,
        baseNameSpace: 'sshnp',
        domainNameSpace: 'npp',
      ),
      transcript: transcript,
    );
    _rules = rules;
    await rules.clear();
    await rules.allowPermitOpen(
      clientAtsign: context.clientAtsign,
      daemonAtsign: context.daemonAtsign,
      deviceName: device,
      permitOpen: policySshPermitOpen,
    );
    final List<String> permitted = await rules.permitOpensFor(
      clientAtsign: context.clientAtsign,
      daemonAtsign: context.daemonAtsign,
      deviceName: device,
    );
    if (!permitted.contains(policySshPermitOpen)) {
      throw StateError(
        'the policy rules for $device permit $permitted, '
        'not $policySshPermitOpen',
      );
    }
  }

  Future<DockerInstance> startDaemon() async {
    stage = 'daemon startup';
    final DockerInstance daemon = await startPolicyFlowDaemon(
      context: context,
      transcript: transcript,
      daemonVersion: daemonVersion,
      policyVersion: _current,
      clientVersion: _current,
      policyLabel: 'narrow_$label',
      policyManagerAtsign: context.nppAtsign,
      deviceName: device,
      apkamKeysFile: context.narrowDaemonApkamKeysFile,
    );
    _containers.add(daemon);
    return daemon;
  }

  Future<void> expectDeviceEventsConfig(DockerInstance daemon) async {
    stage = 'daemon fetched its device events config';
    await waitForLogMessage(
      daemon,
      'Fetched event logging config',
      transcript: transcript,
    );
  }

  Future<void> expectSession(DockerInstance daemon) async {
    stage = 'session';
    final PolicyTestResult? failed = await runNptPolicyExpectation(
      context: context,
      testLogger: testLogger,
      transcript: transcript,
      testName: scenario,
      clientVersion: _current,
      daemonVersion: daemonVersion,
      policyVersion: _current,
      daemon: daemon,
      deviceName: device,
      remotePort: 22,
      expectSuccess: true,
      metadata: 'narrow_${label}_session',
      policyLabel: 'narrow_$label',
      policyServer: policyServer.dockerInstance,
    );
    if (failed != null) {
      throw StateError(failed.failure?.reason ?? 'the session failed');
    }
  }

  Future<void> _tearDown() async {
    final NppPolicyRules? rules = _rules;
    if (rules != null) {
      try {
        await rules.clear();
      } catch (e) {
        transcript.warn('teardown: policy rules clear failed: $e');
      }
    }
    for (final DockerInstance c in _containers.reversed) {
      await c.stopAllLogFragments();
      await c.stop();
    }
    if (_policyServerStarted) {
      try {
        await policyServer.stop();
      } catch (e) {
        transcript.warn('teardown: policyServer.stop() failed: $e');
      }
    }
  }
}

Future<String> _logsOf(DockerInstance instance) async {
  String logs = '';
  for (final File? file in [instance.stdoutLogFile, instance.stderrLogFile]) {
    if (file != null && await file.exists()) {
      logs += await file.readAsString();
    }
  }
  return logs;
}

void _expectLine(String logs, String fragment, String what) {
  final String? line = logs
      .split('\n')
      .cast<String?>()
      .firstWhere((l) => l!.contains(fragment), orElse: () => null);
  if (line == null) {
    throw StateError('$what: no log line contains "$fragment"');
  }
}

Future<void> _waitForLine(
  DockerInstance instance,
  bool Function(String line) matches,
  String what, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final Stopwatch stopwatch = Stopwatch()..start();
  while (stopwatch.elapsed < timeout) {
    if ((await _logsOf(instance)).split('\n').any(matches)) return;
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  throw TimeoutException(
    'no line in ${instance.containerName} within ${timeout.inSeconds}s: $what',
  );
}
