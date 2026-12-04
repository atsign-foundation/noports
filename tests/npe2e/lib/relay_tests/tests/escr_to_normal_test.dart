import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';

const NptRelayCase escrToNormalRelayCase = NptRelayCase(
  name: 'ESCR client to normal relay',
  metadata: 'escr_to_normal',
  clientUses443: false,
  relayAuthMode: escrRelayAuthMode,
  relayUses443: false,
  expectSuccess: true,
  mode: RelayMode.escrNormal,
);
