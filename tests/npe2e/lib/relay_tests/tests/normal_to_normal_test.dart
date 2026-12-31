import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';

const NptRelayCase normalToNormalRelayCase = NptRelayCase(
  name: 'normal client to normal relay',
  metadata: 'normal_to_normal',
  clientUses443: false,
  relayAuthMode: payloadRelayAuthMode,
  relayUses443: false,
  expectSuccess: true,
  mode: RelayMode.defaultNormal,
);
