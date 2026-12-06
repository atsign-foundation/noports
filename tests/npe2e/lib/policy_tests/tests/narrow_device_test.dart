import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:at_client/at_client.dart';
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/docker_utils.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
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
import 'package:noports_core/utils.dart' show signAndWrapAndJsonEncode;
import 'package:path/path.dart' as path;

const String narrowDeviceTestName = 'narrow_device_test';

const String scenario5 = '5 A narrow device cannot answer for another device';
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
const String scenario11 =
    '11 Two daemons for one device, one wide and one narrow, handle a session '
    'once';
const String scenario12 =
    "12 A daemon whose enrollment cannot write its device's lock declines the "
    'session';
const String scenario29 =
    '29 A daemon whose device name enrolling refuses never names a key or a '
    'lock for its device';
const String scenario30 =
    '30 Two wide daemons for one device, one on an older release, handle a '
    'session once';
const String scenario27 =
    '27 An events receiver older than the new release records none of a '
    "narrow daemon's events";
const String scenario16 =
    '16 A narrow daemon behind an older policy service refuses its clients, '
    'and says why';
const String scenario33 =
    '33 A narrow device whose daemon is a wide daemon is refused by its '
    'atServer';

/// What the C daemon logs when its atServer refuses its policy ask.
const String cDaemonNarrowHint =
    'This daemon uses only the key names every device shares. A device whose '
    'enrollment has access only to its own namespaces needs the Dart daemon.';

/// A device name enrolling refuses, so its daemon names keys as today's do.
const String reservedDeviceName = 'policy';

/// The release before this one whose daemon (30), policy service (16) and
/// events receiver (27) the narrow-device cases run; it takes session locks
/// and ships npevents.
final NoPortsVersion narrowDeviceOlderRelease = NoPortsVersion(
  language: Language.dart,
  version: 'v5.20.0',
);

final NoPortsVersion _current = NoPortsVersion(
  language: Language.dart,
  version: 'current',
);

/// The narrow-device cases: scenario 33 with the C daemon on this release,
/// and scenarios 5, 11, 12, 14, 15, 16, 17, 24, 27, 29 and 30 with the Dart
/// daemon on this release, the last three with [narrowDeviceOlderRelease].
/// None but 33 runs with the C daemon, which is a wide daemon whatever its
/// enrollment holds, so never asks or reports under its device's name, and
/// refuses this release's client, so 33 runs [narrowDeviceOlderRelease]'s.
/// Each runs only when [clientVersions] holds this release; 17, 24, 27 and 29
/// use the npp_atserver Atsign as their events receiver.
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
        clientVersion: _narrowClientFor(daemonVersion),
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

  final NoPortsVersion older = narrowDeviceOlderRelease;
  for (final NoPortsVersion daemonVersion in daemonVersions) {
    if (daemonVersion.version != 'current') continue;
    if (daemonVersion.language == Language.c) {
      add(scenario33, 's33', daemonVersion, _wideDaemonIsRefused);
    }
    if (daemonVersion.language != Language.dart) continue;
    add(scenario14, 's14', daemonVersion, _answersItsOwnCheck);
    add(scenario5, 's5', daemonVersion, _cannotAnswerForAnother);
    add(scenario15, 's15', daemonVersion, _refusesAnotherDevice);
    add(scenario17, 's17', daemonVersion, _sharesDeviceEventsConfig);
    add(scenario24, 's24', daemonVersion, _recordsDeviceEvents);
    add(scenario11, 's11', daemonVersion, _wideAndNarrowHandleOnce);
    add(scenario12, 's12', daemonVersion, _declinesWithoutItsLock);
    add(scenario29, 's29', daemonVersion, _reservedNameKeepsTodaysKeys);
    add(
      scenario30,
      's30',
      daemonVersion,
      (rig) => _currentAndOlderHandleOnce(rig, older),
    );
    add(
      scenario16,
      's16',
      daemonVersion,
      (rig) => _olderPolicyServiceRefuses(rig, older),
    );
    add(
      scenario27,
      's27',
      daemonVersion,
      (rig) => _olderReceiverRecordsNone(rig, older),
    );
  }
  return cases;
}

/// The client a narrow-device case runs against a daemon of [daemon]: this
/// release's, or [narrowDeviceOlderRelease]'s for a daemon it cannot reach.
NoPortsVersion _narrowClientFor(NoPortsVersion daemon) =>
    clientReachesDaemon(_current, daemon) ? _current : narrowDeviceOlderRelease;

/// The clients the narrow-device cases need beyond this release's:
/// [narrowDeviceOlderRelease], when a case runs a daemon this release's
/// client cannot reach.
List<NoPortsVersion> narrowDeviceClientVersions(
  List<NoPortsVersion> daemonVersions,
) => [
  if (daemonVersions.any(
    (v) => v.version == 'current' && !clientReachesDaemon(_current, v),
  ))
    narrowDeviceOlderRelease,
];

/// The Docker images the narrow-device cases need beyond [daemonVersions]:
/// [narrowDeviceOlderRelease], when any case runs a daemon on this release.
List<NoPortsVersion> narrowDeviceImageVersions(
  List<NoPortsVersion> daemonVersions,
) => [
  if (daemonVersions.any((v) => v.version == 'current'))
    narrowDeviceOlderRelease,
];

Future<void> _answersItsOwnCheck(_NarrowRig rig) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectSession(daemon);

  rig.stage = 'daemon asked under its device';
  final String logs = await _logsOf(daemon);
  _expectLine(
    logs,
    'under __rpcs.${rig.device}.sshnp ',
    'the daemon asks under its device',
  );
  _expectNoLine(logs, 'under __rpcs.sshnp ', 'the ask');
}

Future<void> _cannotAnswerForAnother(_NarrowRig rig) async {
  rig.stage = 'narrow AtClient';
  // NOTE: at the post-quantum posture this AtClient writes a conveyance key
  // under "sshnp", outside the narrow enrollment's grant, and the atServer
  // refuses it before it checks the notified key's name
  final AtClient narrow = await createPolicyAtClient(
    atsign: rig.context.daemonAtsign,
    apkamKeysFile: rig.context.legacyNarrowDaemonApkamKeysFile,
    rootDomain: rig.context.rootDomain,
    storageDirectory: Directory(
      path.join(rig.context.baseDirectory.path, 'atClientStorage', rig.tag),
    ),
  );
  rig._clients.add(narrow);
  final String client = rig.context.clientAtsign;
  final String other = '${rig.device}_other';

  Future<NotificationResult> notify(AtClient sender, String to, String name) {
    final List<String> parts = name.split('.');
    return sender.notificationService.notify(
      NotificationParams.forUpdate(
        AtKey()
          ..key = parts.first
          ..namespace = parts.skip(1).join('.')
          ..sharedBy = sender.getCurrentAtSign()
          ..sharedWith = to
          ..metadata = (Metadata()..ttl = 10000),
        value: 'scenario 5',
      ),
      checkForFinalDeliveryStatus: false,
      waitForFinalDeliveryStatus: false,
    );
  }

  Future<String?> refusalOf(AtClient sender, String to, String name) async {
    try {
      return (await notify(sender, to, name)).atClientException?.toString();
    } on AtException catch (e) {
      return e.toString();
    }
  }

  for (final String name in [
    'heartbeat.${rig.device}.sshnp',
    'heartbeat.$other.sshnp',
    'heartbeat.sshnp',
  ]) {
    rig.stage = 'the narrow enrollment sends $name';
    final String? refusal = await refusalOf(narrow, client, name);
    rig.transcript.info('$name: ${refusal ?? 'accepted'}');
    final bool isOwn = name == 'heartbeat.${rig.device}.sshnp';
    if (isOwn != (refusal == null) ||
        (!isOwn && !refusal!.contains('not authorized to notify key'))) {
      throw StateError(
        '$name from ${rig.device}\'s narrow enrollment: '
        '${refusal ?? 'accepted'}',
      );
    }
  }

  rig.stage = 'the narrow enrollment is given only its own device';
  final List<String> given = rig.watchKeys(narrow, 'npt_request');
  final AtClient sender = await rig.openClient(client);
  final String daemon = rig.context.daemonAtsign;
  final RegExp own = RegExp('npt_request\\.${rig.device}\\.sshnp');
  Future<String> give(String name) async {
    final NotificationResult result = await notify(sender, daemon, name);
    if (result.atClientException != null) {
      throw StateError('$client could not send $name');
    }
    return result.notificationID;
  }

  await give('npt_request.${rig.device}.sshnp');
  await _waitForKey(given, own, 'the first npt_request for ${rig.device}');
  final String otherId = await give('npt_request.$other.sshnp');
  await give('npt_request.${rig.device}.sshnp');
  final int before = given.where(own.hasMatch).length;
  final Stopwatch waited = Stopwatch()..start();
  while (given.where(own.hasMatch).length == before &&
      waited.elapsed < const Duration(seconds: 30)) {
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  if (given.where(own.hasMatch).length == before) {
    throw TimeoutException(
      'the second npt_request for ${rig.device} never came',
    );
  }
  _expectNoKey(given, 'npt_request.$other.sshnp', 'the narrow enrollment');

  rig.stage = '$daemon\'s atServer holds npt_request.$other.sshnp';
  final AtClient wide = await rig.openClient(daemon);
  final Stopwatch fetching = Stopwatch()..start();
  AtNotification held = await wide.notificationService.fetch(otherId);
  while (!held.key.contains('npt_request.$other.sshnp') &&
      fetching.elapsed < const Duration(seconds: 30)) {
    await Future<void>.delayed(const Duration(seconds: 1));
    held = await wide.notificationService.fetch(otherId);
  }
  if (!held.key.contains('npt_request.$other.sshnp')) {
    throw StateError(
      '$daemon\'s atServer does not hold notification $otherId, '
      'npt_request.$other.sshnp: ${held.status}',
    );
  }
}

Future<void> _refusesAnotherDevice(_NarrowRig rig) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();

  rig.stage = 'narrow AtClient';
  final AtClient atClient = await createPolicyAtClient(
    atsign: rig.context.daemonAtsign,
    apkamKeysFile: rig.context.legacyNarrowDaemonApkamKeysFile,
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

Future<void> _olderReceiverRecordsNone(
  _NarrowRig rig,
  NoPortsVersion older,
) async {
  final DockerInstance receiver = await rig.startEventsReceiver(version: older);
  final List<String> events = rig.watchKeys(
    await rig.openClient(rig.context.nppAtServerAtsign),
    r'events\.logging',
  );
  await rig.startNpp(eventLogging: true);
  await rig.allowSsh();
  final String daemonAtsign = rig.context.daemonAtsign;
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectDeviceEventsConfig(daemon);
  await rig.expectSession(daemon);

  rig.stage = 'the older receiver records the relay';
  await _waitForLine(
    receiver,
    (line) => line.contains('"sender":"${rig.context.relayAtsign}"'),
    'an event from ${rig.context.relayAtsign}',
  );
  rig.stage = 'the daemon sent an event';
  await _waitForKey(
    events,
    RegExp(
      '^${RegExp.escape(rig.context.nppAtServerAtsign)}:[a-z0-9]+'
      '\\.events\\.logging\\.${RegExp.escape(rig.device)}\\.sshnp'
      '${RegExp.escape(daemonAtsign)}\$',
    ),
    'an event from $daemonAtsign',
  );
  await Future<void>.delayed(const Duration(seconds: 5));
  rig.stage = 'the older receiver records none of the daemon';
  _expectNoLine(
    await _logsOf(receiver),
    '"sender":"$daemonAtsign"',
    'the older receiver',
  );
  rig.stage = 'the daemon sent its events under its device';
  _expectNoKey(events, '.events.logging.sshnp$daemonAtsign', 'an event');
}

Future<void> _wideAndNarrowHandleOnce(_NarrowRig rig) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();
  final DockerInstance wide = await rig.startDaemon(
    name: 'wide',
    keys: rig.context.keysFor(rig.context.daemonAtsign, rig.daemonVersion),
  );
  final DockerInstance narrow = await rig.startDaemon(name: 'narrow');
  await rig.expectSession(narrow);
  await rig.expectHandledOnce([wide, narrow]);
}

Future<void> _currentAndOlderHandleOnce(
  _NarrowRig rig,
  NoPortsVersion older,
) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();
  final DockerInstance current = await rig.startDaemon(
    name: 'wide',
    keys: rig.context.keysFor(rig.context.daemonAtsign, rig.daemonVersion),
  );
  final DockerInstance old = await rig.startDaemon(
    name: 'older',
    version: older,
    keys: rig.context.keysFor(rig.context.daemonAtsign, older),
  );
  await rig.expectSession(current);
  await rig.expectHandledOnce([current, old]);
}

Future<void> _declinesWithoutItsLock(_NarrowRig rig) async {
  final DockerInstance daemon = await rig.startDaemon(
    keys: rig.context.readOnlyDaemonApkamKeysFile,
    policy: false,
    managers: rig.context.clientAtsign,
  );

  rig.stage = 'session request';
  final String sessionId = _newSessionId();
  final AtClient client = await rig.openClient(rig.context.clientAtsign);
  final NotificationResult sent = await client.notificationService.notify(
    NotificationParams.forUpdate(
      AtKey()
        ..key = 'npt_request'
        ..namespace = '${rig.device}.sshnp'
        ..sharedBy = rig.context.clientAtsign
        ..sharedWith = rig.context.daemonAtsign
        ..metadata = (Metadata()..ttl = 10000),
      value: await signAndWrapAndJsonEncode(client, {'sessionId': sessionId}),
    ),
    checkForFinalDeliveryStatus: false,
    waitForFinalDeliveryStatus: false,
  );
  if (sent.atClientException != null) {
    throw StateError('the session request was not sent: $sent');
  }
  rig.transcript.info('sent npt_request for session $sessionId: $sent');

  rig.stage = 'daemon declined';
  final String lock =
      '$sessionId.session_mutexes.${rig.device}.sshnp'
      '${rig.context.daemonAtsign}';
  await _waitForLine(
    daemon,
    (line) =>
        line.contains(
          'Will not handle npt_request request from '
          '${rig.context.clientAtsign}',
        ) &&
        line.contains('refused its session mutex $lock as unauthorized'),
    'the daemon declining because the atServer refused $lock',
  );
  final String logs = await _logsOf(daemon);
  if (logs.contains('Will handle npt_request')) {
    throw StateError(
      'the daemon declined, yet its log also has "Will handle npt_request"',
    );
  }
}

Future<void> _reservedNameKeepsTodaysKeys(_NarrowRig rig) async {
  const String device = reservedDeviceName;
  final String daemonAtsign = rig.context.daemonAtsign;
  final DockerInstance receiver = await rig.startEventsReceiver();
  await rig.startNpp(eventLogging: true);
  final AtClient nppClient = await rig.allowSsh(deviceName: device);
  final List<String> reports = rig.watchKeys(
    nppClient,
    r'devices\.policy\.sshnp@',
  );
  final List<String> events = rig.watchKeys(
    await rig.openClient(rig.context.nppAtServerAtsign),
    r'events\.logging',
  );
  final DockerInstance daemon = await rig.startDaemon(
    keys: rig.context.keysFor(daemonAtsign, rig.daemonVersion),
    deviceName: device,
  );
  await rig.expectDeviceEventsConfig(daemon);
  await rig.expectSession(daemon, deviceName: device);

  rig.stage = 'daemon asked under today\'s name';
  final String logs = await _logsOf(daemon);
  final String npp = rig.context.nppAtsign;
  _expectLine(logs, 'at $npp under __rpcs.sshnp :', 'the ask');
  _expectNoLine(logs, 'under __rpcs.$device.sshnp', 'the ask');

  rig.stage = 'daemon took today\'s lock';
  _expectLine(
    logs,
    RegExp(
      'acquired mutex [0-9a-f-]{36}\\.session_mutexes\\.sshnp'
      '${RegExp.escape(daemonAtsign)}\$',
    ),
    'the lock',
  );
  _expectNoLine(logs, 'session_mutexes.$device.', 'the lock');

  rig.stage = 'daemon sent its logging config to the relay';
  _expectLine(
    logs,
    RegExp(
      'Sending session logging config to relay : '
      '${RegExp.escape(rig.context.relayAtsign)}:logging\\.[0-9a-f-]{36}'
      '\\.sessions\\.sshrvd${RegExp.escape(daemonAtsign)}\$',
    ),
    'the relay logging config',
  );

  rig.stage = 'policy service received the report';
  await _waitForKey(
    reports,
    RegExp(
      '^${RegExp.escape(npp)}:$device\\.devices\\.policy\\.sshnp'
      '${RegExp.escape(daemonAtsign)}\$',
    ),
    'the report',
  );
  _expectNoKey(reports, 'report.$device.', 'the report');

  rig.stage = 'events receiver received an event';
  await _waitForKey(
    events,
    RegExp(
      '^${RegExp.escape(rig.context.nppAtServerAtsign)}:[a-z0-9]+'
      '\\.events\\.logging\\.sshnp${RegExp.escape(daemonAtsign)}\$',
    ),
    'an event',
  );
  _expectNoKey(events, '.events.logging.$device.', 'an event');
  await _waitForLine(
    receiver,
    (line) => line.contains('"sender":"$daemonAtsign"'),
    'npevents recording an event from $daemonAtsign',
  );
}

Future<void> _olderPolicyServiceRefuses(
  _NarrowRig rig,
  NoPortsVersion older,
) async {
  await rig.startNpp(eventLogging: false, version: older);
  await rig.allowSsh();
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectSession(daemon, expectSuccess: false);

  rig.stage = 'daemon refused the client';
  final String client = rig.context.clientAtsign;
  final String npp = rig.context.nppAtsign;
  final String deviceUnder = '__rpcs.${rig.device}.sshnp';
  final String refused = 'from $client, which is not authorized: ';
  await _waitForLine(
    daemon,
    (line) => line.contains(refused),
    'the daemon refusing $client',
  );
  final String logs = await _logsOf(daemon);
  final String ask = _expectLine(
    logs,
    'at $npp under $deviceUnder :',
    'the ask',
  );
  final String refusal = _expectLine(
    logs,
    '$refused'
        'Timed out waiting for authorizer response: no answer came from $npp '
        'under $deviceUnder',
    'the refusal',
  );
  final Duration after = _loggedAt(refusal).difference(_loggedAt(ask));
  if (after < const Duration(milliseconds: 9500) ||
      after > const Duration(seconds: 11)) {
    throw StateError(
      'expected the refusal 10 s after the ask, it came after '
      '${after.inMilliseconds} ms',
    );
  }
  final int asks = logs
      .split('\n')
      .where((line) => line.contains('Sending auth check request'))
      .length;
  if (asks != 1) {
    throw StateError('expected one ask, under $deviceUnder; found $asks');
  }
}

Future<void> _wideDaemonIsRefused(_NarrowRig rig) async {
  await rig.startNpp(eventLogging: false);
  await rig.allowSsh();
  final DockerInstance daemon = await rig.startDaemon();
  await rig.expectSession(daemon, expectSuccess: false);

  rig.stage = 'daemon refused the client';
  final String client = rig.context.clientAtsign;
  final String npp = rig.context.nppAtsign;
  const String sharedUnder = '__rpcs.sshnp';
  final String couldNotAsk =
      'Could not ask policy service $npp about $client under $sharedUnder '
      '- denying $client';
  await _waitForLine(
    daemon,
    (line) => line.contains(couldNotAsk),
    'the daemon denying $client, naming $sharedUnder',
  );
  final String logs = await _logsOf(daemon);
  _expectLine(logs, cDaemonNarrowHint, 'the refused ask');
  _expectNoLine(logs, 'under __rpcs.${rig.device}.sshnp', 'the ask');
  _expectNoLine(logs, 'Sent auth check for $client', 'the ask');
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
  final List<AtClient> _clients = [];
  final List<StreamSubscription<AtNotification>> _watches = [];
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

  DockerImage _imageFor(NoPortsVersion version) =>
      context.dockerImages.firstWhere(
        (image) =>
            image.language == version.language && image.tag == version.version,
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

  Future<DockerInstance> startEventsReceiver({NoPortsVersion? version}) async {
    stage = 'events receiver startup';
    final File keys = context.keysFor(_eventsAtsign, version ?? _current);
    final String containerKeys =
        '/atsign/.atsign/keys/${path.basename(keys.path)}';
    final DockerInstance receiver = await runDockerInstance(
      dockerImage: _imageFor(version ?? _current),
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
        ...legacyEncryptionArgs(version ?? _current),
      ],
      additionalDockerArgs: hostGatewayAddHostArgs(),
      volumeMappings: [
        keyfileVolume(keys),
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

  Future<void> startNpp({
    required bool eventLogging,
    NoPortsVersion? version,
  }) async {
    stage = 'npp startup';
    policyServer = PolicyServer(
      type: PolicyServerType.npp,
      version: version ?? _current,
      atsign: context.nppAtsign,
      rootDomain: context.rootDomain,
      testRunId: context.testRunId,
      logsDirectory: context.nppLogsDirectory,
      apkamKeysFile: context.keysFor(context.nppAtsign, version ?? _current),
      dockerImage: _imageFor(version ?? _current),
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

  /// Opens an AtClient for [atsign] with its keyfile, stopped at teardown.
  Future<AtClient> openClient(String atsign) async {
    final AtClient client = await createPolicyAtClient(
      atsign: atsign,
      apkamKeysFile: context.apkamKeys[atsign]!,
      rootDomain: context.rootDomain,
      storageDirectory: Directory(
        path.join(
          context.baseDirectory.path,
          'atClientStorage',
          '${atsign.replaceAll('@', '')}_$tag',
        ),
      ),
    );
    _clients.add(client);
    return client;
  }

  /// The keys of the notifications [client] receives that match [regex],
  /// from now until teardown.
  List<String> watchKeys(AtClient client, String regex) {
    final List<String> keys = [];
    _watches.add(
      client.notificationService
          .subscribe(regex: regex, shouldDecrypt: false)
          .listen((n) => keys.add(n.key)),
    );
    return keys;
  }

  Future<AtClient> allowSsh({String? deviceName}) async {
    stage = 'policy rules';
    final AtClient atClient = await createPolicyAtClient(
      atsign: context.nppAtsign,
      apkamKeysFile: context.keysFor(context.nppAtsign, policyServer.version),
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
      deviceName: deviceName ?? device,
      permitOpen: policySshPermitOpen,
    );
    final List<String> permitted = await rules.permitOpensFor(
      clientAtsign: context.clientAtsign,
      daemonAtsign: context.daemonAtsign,
      deviceName: deviceName ?? device,
    );
    if (!permitted.contains(policySshPermitOpen)) {
      throw StateError(
        'the policy rules for ${deviceName ?? device} permit $permitted, '
        'not $policySshPermitOpen',
      );
    }
    return atClient;
  }

  /// Starts a daemon for [deviceName], or this rig's device: on [version],
  /// or this case's, with [keys], or the narrow keyfile, asking the policy
  /// service when [policy], and accepting [managers] without asking.
  Future<DockerInstance> startDaemon({
    String? name,
    NoPortsVersion? version,
    File? keys,
    String? deviceName,
    bool policy = true,
    String? managers,
  }) async {
    stage = 'daemon startup${name == null ? '' : ' ($name)'}';
    final NoPortsVersion v = version ?? daemonVersion;
    final DockerInstance daemon = await startPolicyFlowDaemon(
      context: context,
      transcript: transcript,
      daemonVersion: v,
      policyVersion: _current,
      clientVersion: _current,
      policyLabel: 'narrow_$label${name == null ? '' : '_$name'}',
      policyManagerAtsign: policy ? context.nppAtsign : null,
      managerAtsigns: managers,
      deviceName: deviceName ?? device,
      apkamKeysFile: keys ?? context.narrowKeysFor(v),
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

  Future<void> expectSession(
    DockerInstance daemon, {
    String? deviceName,
    bool expectSuccess = true,
  }) async {
    stage = 'session';
    final PolicyTestResult? failed = await runNptPolicyExpectation(
      context: context,
      testLogger: testLogger,
      transcript: transcript,
      testName: scenario,
      clientVersion: _narrowClientFor(daemonVersion),
      daemonVersion: daemonVersion,
      policyVersion: _current,
      daemon: daemon,
      deviceName: deviceName ?? device,
      remotePort: 22,
      expectSuccess: expectSuccess,
      metadata: 'narrow_${label}_session',
      policyLabel: 'narrow_$label',
      policyServer: policyServer.dockerInstance,
    );
    if (failed != null) {
      throw StateError(failed.failure?.reason ?? 'the session failed');
    }
  }

  /// Waits until [daemons] have, between them, handled each session request
  /// once and declined it once, each holding its lock.
  Future<void> expectHandledOnce(List<DockerInstance> daemons) async {
    stage = 'one daemon handled the session';
    const String handled = '😎 Will handle npt_request request';
    const String declined = 'Will not handle npt_request request';
    final Stopwatch stopwatch = Stopwatch()..start();
    List<String> lines = [];
    int handles = 0;
    int declines = 0;
    while (stopwatch.elapsed < const Duration(seconds: 30)) {
      lines = [
        for (final DockerInstance d in daemons)
          ...(await _logsOf(d)).split('\n'),
      ];
      handles = lines.where((l) => l.contains(handled)).length;
      declines = lines.where((l) => l.contains(declined)).length;
      if (handles > 0 && handles == declines) break;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    transcript.info('$handles handled, $declines declined');
    for (final String line in lines) {
      if (line.contains('Will handle npt_request') &&
          line.contains('without')) {
        throw StateError('a daemon handled a session without a lock: $line');
      }
    }
    if (handles == 0 || handles != declines) {
      throw StateError(
        'expected each session handled by one daemon and declined by the '
        'other; $handles handled and $declines declined',
      );
    }
  }

  Future<void> _tearDown() async {
    for (final StreamSubscription<AtNotification> watch in _watches) {
      await watch.cancel();
    }
    for (final AtClient client in _clients) {
      await client.stop();
    }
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

/// The first line of [logs] holding [fragment]; throws naming [what] when
/// none does.
String _expectLine(String logs, Pattern fragment, String what) {
  for (final String line in logs.split('\n')) {
    if (line.contains(fragment)) return line;
  }
  throw StateError('$what: no log line contains "$fragment"');
}

void _expectNoLine(String logs, String fragment, String what) {
  for (final String line in logs.split('\n')) {
    if (line.contains(fragment)) {
      throw StateError('$what: a log line contains "$fragment": $line');
    }
  }
}

/// When a daemon logged [line], from its timestamp field.
DateTime _loggedAt(String line) {
  final List<String> fields = line.split('|');
  if (fields.length < 3) throw StateError('no timestamp in "$line"');
  return DateTime.parse(fields[1]);
}

Future<void> _waitForKey(
  List<String> keys,
  RegExp pattern,
  String what, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final Stopwatch stopwatch = Stopwatch()..start();
  while (stopwatch.elapsed < timeout) {
    if (keys.any(pattern.hasMatch)) return;
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  throw TimeoutException(
    '$what: no notification key matched ${pattern.pattern} within '
    '${timeout.inSeconds}s; received $keys',
  );
}

void _expectNoKey(List<String> keys, String fragment, String what) {
  for (final String key in keys) {
    if (key.contains(fragment)) {
      throw StateError('$what: a notification key contains "$fragment": $key');
    }
  }
}

String _newSessionId() {
  final Random random = Random.secure();
  final List<int> b = List<int>.generate(16, (_) => random.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final String hex = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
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
