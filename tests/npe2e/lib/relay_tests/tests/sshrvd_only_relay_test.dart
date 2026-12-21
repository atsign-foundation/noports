import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:npe2e/language.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/policy_tests/policy_flow_shared.dart'
    show createPolicyAtClient;
import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_tests_context.dart';
import 'package:npe2e/relay_tests/relay_tests_test_result.dart';
import 'package:npe2e/relay_tests/relay_tests_utils.dart';
import 'package:npe2e/relay_tests/tests/normal_to_normal_test.dart';
import 'package:path/path.dart' as path;

/// Scenario 19 of `features/device_grants/device_grants.feature`, word for
/// word.
const String sshrvdOnlyRelayTitle =
    '19 A relay learns the namespaces it serves from its own grants when it '
    'starts, and lists them';

/// The APKAM `which` of the branch relay Atsign's `sshrvd`-only enrollment.
const String sshrvdOnlyRelayApkamWhich = 'self_relay_sshrvd';

/// The namespaces of the branch relay Atsign's `sshrvd`-only enrollment.
const String sshrvdOnlyRelayNamespaces = 'sshrvd:rw';

/// What a relay whose grants cover `sshrvd` alone says when it starts.
const String sshrvdAloneLine = 'so it serves sshrvd alone';

/// Scenario 19 for a relay enrolled with [sshrvdOnlyRelayNamespaces] alone:
/// the branch normal relay is stopped and a branch relay started in its place
/// with [keys]; it must say it serves `sshrvd` alone, list `sshrvd` alone in
/// its discover answer, and carry a session between the branch client and the
/// branch daemon. Runs after every other cell, since it takes the branch
/// normal relay's Atsign.
Future<RelayTestResult> runSshrvdOnlyRelayCase({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required File keys,
}) async {
  final RelayInstanceCase replaced = environment.branchRelay.normalRelay;
  await stopDockerInstanceQuietly(replaced.relayInstance);
  RelayInstanceCase? relay;
  try {
    relay = await startBranchRelay(
      context: context,
      environment: environment,
      relayAtsign: replaced.relayAtsign,
      keys: keys,
      kind: 'sshrvd',
    );
    final RelayCell cell = RelayCell(
      title: sshrvdOnlyRelayTitle,
      clientVersion: NoPortsVersion(
        language: Language.dart,
        version: 'current',
      ),
      daemonTarget: environment.branchDaemon,
      relay: relay,
      relayCase: normalToNormalRelayCase,
      checksPortRequest: true,
    );
    final String? failure =
        await _startLineFailure(relay) ??
        await _discoverFailure(context, relay.relayAtsign);
    final List<Future<RelayTestResult> Function()> run = runRelayCells(
      context: context,
      environment: environment,
      cells: [failure == null ? cell : cell.blocked(failure)],
      firstCellNumber: 1000,
    );
    return await run.single();
  } finally {
    await stopDockerInstanceQuietly(relay?.relayInstance);
  }
}

Future<String?> _startLineFailure(RelayInstanceCase relay) async {
  String log = '';
  for (final File? file in [
    relay.relayInstance.stdoutLogFile,
    relay.relayInstance.stderrLogFile,
  ]) {
    if (file != null && await file.exists()) {
      log += await file.readAsString();
    }
  }
  return log.contains(sshrvdAloneLine)
      ? null
      : 'the relay\'s log has no line saying "$sshrvdAloneLine"';
}

/// Why [relay]'s answer to the client's discover request for its namespaces
/// is not `sshrvd` alone, or null when it is.
Future<String?> _discoverFailure(
  RelayTestsContext context,
  String relay,
) async {
  final AtClient client = await createPolicyAtClient(
    atsign: context.clientAtsign,
    apkamKeysFile: context.apkamKeys[context.clientAtsign]!,
    rootDomain: context.rootDomain,
    storageDirectory: Directory(
      path.join(context.baseDirectory.path, 'atClientStorage', 'sshrvd_only'),
    ),
  );
  final Completer<String> answer = Completer();
  final StreamSubscription<AtNotification> watch = client.notificationService
      .subscribe(
        regex: 'discover_response\\.sshrvd${RegExp.escape(relay)}',
        shouldDecrypt: true,
      )
      .listen((n) {
        if (n.from.toLowerCase() == relay.toLowerCase() &&
            n.value != null &&
            !answer.isCompleted) {
          answer.complete(n.value!);
        }
      });
  try {
    final NotificationResult sent = await client.notificationService.notify(
      NotificationParams.forUpdate(
        AtKey()
          ..key = 'discover_request.sshrvd'
          ..sharedBy = client.getCurrentAtSign()
          ..sharedWith = relay
          ..metadata = (Metadata()
            ..ttl = 10000
            ..isPublic = false
            ..isEncrypted = true
            ..namespaceAware = false),
        value: jsonEncode({
          'items': ['namespaces'],
        }),
      ),
      checkForFinalDeliveryStatus: false,
      waitForFinalDeliveryStatus: false,
    );
    if (sent.atClientException != null) {
      return 'the discover request was not sent: ${sent.atClientException}';
    }
    final String value = await answer.future.timeout(
      const Duration(seconds: 30),
    );
    final Object? decoded = jsonDecode(value);
    final Object? listed = decoded is Map ? decoded['namespaces'] : null;
    if (listed is List && listed.length == 1 && listed.single == 'sshrvd') {
      return null;
    }
    return 'the relay\'s discover answer lists $listed, not [sshrvd]: $value';
  } on TimeoutException {
    return 'no discover answer came from $relay within 30s';
  } finally {
    await watch.cancel();
    await client.stop();
  }
}
