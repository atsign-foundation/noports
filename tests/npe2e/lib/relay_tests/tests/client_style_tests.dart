import 'package:npe2e/noports_version.dart';
import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_tests_context.dart';
import 'package:npe2e/relay_tests/relay_tests_test_result.dart';

/// Relay cases for the session styles beside `npt --exit-when-connected`:
/// an inline npt held open as NoPorts Desktop holds it, and sshnp.
const List<NptRelayCase> clientStyleRelayCases = [
  NptRelayCase(
    name: 'inline npt to normal relay',
    metadata: 'inline_normal_to_normal',
    clientUses443: false,
    relayAuthMode: payloadRelayAuthMode,
    relayUses443: false,
    expectSuccess: true,
    clientStyle: RelayClientStyle.nptInline,
    clientTimeout: Duration(seconds: 240),
  ),
  NptRelayCase(
    name: 'inline ESCR npt to normal relay',
    metadata: 'inline_escr_to_normal',
    clientUses443: false,
    relayAuthMode: escrRelayAuthMode,
    relayUses443: false,
    expectSuccess: true,
    clientStyle: RelayClientStyle.nptInline,
    clientTimeout: Duration(seconds: 240),
  ),
  NptRelayCase(
    name: 'inline 443 npt to 443 relay',
    metadata: 'inline_443_to_443',
    clientUses443: true,
    relayAuthMode: escrRelayAuthMode,
    relayUses443: true,
    expectSuccess: true,
    clientStyle: RelayClientStyle.nptInline,
    clientTimeout: Duration(seconds: 240),
  ),
  NptRelayCase(
    name: 'sshnp to normal relay',
    metadata: 'sshnp_normal_to_normal',
    clientUses443: false,
    relayAuthMode: payloadRelayAuthMode,
    relayUses443: false,
    expectSuccess: true,
    clientStyle: RelayClientStyle.sshnp,
  ),
  NptRelayCase(
    name: 'ESCR sshnp to normal relay',
    metadata: 'sshnp_escr_to_normal',
    clientUses443: false,
    relayAuthMode: escrRelayAuthMode,
    relayUses443: false,
    expectSuccess: true,
    clientStyle: RelayClientStyle.sshnp,
  ),
  NptRelayCase(
    name: '443 sshnp to 443 relay',
    metadata: 'sshnp_443_to_443',
    clientUses443: true,
    relayAuthMode: escrRelayAuthMode,
    relayUses443: true,
    expectSuccess: true,
    clientStyle: RelayClientStyle.sshnp,
  ),
];

List<Future<RelayTestResult> Function()> runClientStyleTests({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required List<NoPortsVersion> clientVersions,
}) {
  return [
    for (final NptRelayCase relayCase in clientStyleRelayCases)
      ...runNptRelayCaseTests(
        context: context,
        environment: environment,
        clientVersions: clientVersions,
        relayCase: relayCase,
      ),
  ];
}
