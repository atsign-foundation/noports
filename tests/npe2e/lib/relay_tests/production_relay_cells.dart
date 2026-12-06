import 'package:npe2e/language.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';
import 'package:npe2e/relay_tests/relay_scenarios.dart';
import 'package:npe2e/relay_tests/relay_test_flow_shared.dart';
import 'package:npe2e/relay_tests/relay_tests_context.dart';
import 'package:npe2e/relay_tests/tests/escr_to_normal_test.dart';
import 'package:npe2e/relay_tests/tests/normal_to_443_test.dart';
import 'package:npe2e/relay_tests/tests/normal_to_normal_test.dart';
import 'package:npe2e/relay_tests/tests/port_443_to_443_test.dart';

/// The modes of every scenario that runs in each of them.
const List<NptRelayCase> sessionModeCases = [
  normalToNormalRelayCase,
  escrToNormalRelayCase,
  port443To443RelayCase,
  normalTo443RelayCase,
];

const NptRelayCase sshnpRelayCase = NptRelayCase(
  name: 'sshnp to normal relay',
  metadata: 'sshnp_normal_to_normal',
  clientUses443: false,
  relayAuthMode: payloadRelayAuthMode,
  relayUses443: false,
  expectSuccess: true,
  mode: RelayMode.defaultNormal,
  clientStyle: RelayClientStyle.sshnp,
);

/// The cells of the scenarios that hold the relay back at its production
/// build (1 to 6), and of the pqActive scenario (10), which runs through the
/// production relay and the branch relay. [pqKeysFailure] is why the pqActive
/// keys do not hold what scenario 10 needs, if they do not.
List<RelayCell> productionRelayCells({
  required RelayTestsContext context,
  required NptRelayEnvironment environment,
  required String? pqKeysFailure,
}) {
  final NoPortsVersion branch = NoPortsVersion(
    language: Language.dart,
    version: 'current',
  );
  final RelayVersionPair production = environment.productionRelay;
  final RelayVersionPair branchRelay = environment.branchRelay;
  RelayInstanceCase relayFor(RelayVersionPair pair, NptRelayCase relayCase) =>
      relayCase.relayUses443 ? pair.relay443 : pair.normalRelay;

  return [
    for (final NptRelayCase relayCase in sessionModeCases)
      RelayCell(
        title: productionRelayDartTitle(relayCase.mode!),
        clientVersion: branch,
        daemonTarget: environment.branchDaemon,
        relay: relayFor(production, relayCase),
        relayCase: relayCase,
        checksPortRequest: true,
      ),
    for (final NptRelayCase relayCase in [
      normalToNormalRelayCase,
      escrToNormalRelayCase,
    ])
      RelayCell(
        title: productionRelayCTitle(relayCase.mode!),
        // NOTE: a v6 client signs with ML-DSA-65, which a C daemon refuses
        clientVersion: clientReachesDaemon(
              branch,
              environment.branchCDaemon.daemonVersion,
            )
            ? branch
            : context.releasedVersion,
        daemonTarget: environment.branchCDaemon,
        relay: production.normalRelay,
        relayCase: relayCase,
        checksPortRequest: true,
      ),
    RelayCell(
      title: productionRelaySshnpTitle,
      clientVersion: branch,
      daemonTarget: environment.branchDaemon,
      relay: production.normalRelay,
      relayCase: sshnpRelayCase,
      checksPortRequest: true,
    ),
    RelayCell(
      title: productionRelayReleasedDaemonTitle,
      clientVersion: branch,
      daemonTarget: environment.releasedDaemon,
      relay: production.normalRelay,
      relayCase: normalToNormalRelayCase,
    ),
    RelayCell(
      title: productionRelayReleasedClientTitle,
      clientVersion: context.releasedVersion,
      daemonTarget: environment.branchDaemon,
      relay: production.normalRelay,
      relayCase: normalToNormalRelayCase,
    ),
    RelayCell(
      title: productionRelayControlTitle,
      clientVersion: context.releasedVersion,
      daemonTarget: environment.releasedDaemon,
      relay: production.normalRelay,
      relayCase: normalToNormalRelayCase,
    ),
    for (final (String name, RelayVersionPair pair) in [
      ('production', production),
      ('branch', branchRelay),
    ])
      for (final NptRelayCase relayCase in [
        escrToNormalRelayCase,
        port443To443RelayCase,
      ])
        RelayCell(
          title: pqActiveTitle(name, relayCase.mode!),
          clientVersion: branch,
          daemonTarget: environment.pqDaemon,
          relay: relayFor(pair, relayCase),
          relayCase: relayCase,
          checksPortRequest: true,
          checksEscr: true,
          blockedBy: pqKeysFailure,
        ),
  ];
}
