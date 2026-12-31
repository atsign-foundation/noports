import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';

const NptRelayCase normalTo443RelayCase = NptRelayCase(
  name: 'normal client to 443 relay',
  metadata: 'normal_to_443',
  clientUses443: false,
  relayAuthMode: payloadRelayAuthMode,
  relayUses443: true,
  expectSuccess: true,
  mode: RelayMode.default443,
);
