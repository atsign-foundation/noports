import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';

const NptRelayCase port443To443RelayCase = NptRelayCase(
  name: '443 client to 443 relay',
  metadata: '443_to_443',
  clientUses443: true,
  relayAuthMode: escrRelayAuthMode,
  relayUses443: true,
  expectSuccess: true,
  mode: RelayMode.escr443,
);
