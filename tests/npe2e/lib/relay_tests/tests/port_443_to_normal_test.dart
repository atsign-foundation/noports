import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';

const NptRelayCase port443ToNormalRelayCase = NptRelayCase(
  name: '443 client to normal relay',
  metadata: '443_to_normal',
  clientUses443: true,
  relayAuthMode: escrRelayAuthMode,
  relayUses443: false,
  expectSuccess: false,
  mode: null,
);
