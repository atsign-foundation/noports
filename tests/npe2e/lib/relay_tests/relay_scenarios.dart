/// The titles of the scenarios in `features/srvd/production_relay.feature`
/// that the relay pack proves, each word for word.
library;

/// A relay case's mode, as the scenarios' examples name it.
enum RelayMode {
  defaultNormal('default auth, normal ports'),
  escrNormal('ESCR auth, normal ports'),
  escr443('ESCR auth, port 443'),
  default443('default auth, relay on 443');

  final String label;

  const RelayMode(this.label);
}

String productionRelayDartTitle(RelayMode mode) =>
    'A branch client and a branch daemon open a session through the '
    'production relay (${mode.label})';

String productionRelayCTitle(RelayMode mode) =>
    'A branch client and a branch C daemon open a session through the '
    'production relay (${mode.label})';

const String productionRelaySshnpTitle =
    'sshnp from the branch opens a session through the production relay';

const String productionRelayReleasedDaemonTitle =
    'A branch client reaches a released daemon through the production relay';

const String productionRelayReleasedClientTitle =
    'A released client reaches a branch daemon through the production relay';

const String productionRelayControlTitle =
    'Control: a released client reaches a released daemon through the '
    'production relay';

String branchRelayEarlierTitle(RelayMode mode) =>
    'An earlier client and an earlier daemon open a session through the '
    'branch relay (${mode.label})';

String branchRelayMixedTitle(String clientBuild, String daemonBuild) =>
    'The $clientBuild client and the $daemonBuild daemon open a session '
    'through the branch relay';

const String branchRelayRefuses443Title =
    'A client that uses only port 443 is refused by a branch relay that is '
    'not in 443 mode';

String pqActiveTitle(String relay, RelayMode mode) =>
    'A branch client and a branch daemon with pqActive keys open a session '
    'through the $relay relay (${mode.label})';

const String productionRelayIsolationTitle =
    'The production relay runs only inside the test environment';

/// The title of a branch-relay matrix cell: scenario 7, 8 or 9 when the cell
/// is one they state, else null. A version is the branch's when it is
/// `current` and earlier otherwise.
String? branchRelayMatrixTitle({
  required bool clientIsBranch,
  required bool daemonIsBranch,
  required bool relayIsBranch,
  required RelayMode? mode,
}) {
  if (!relayIsBranch) return null;
  if (mode == null) {
    return clientIsBranch && daemonIsBranch ? branchRelayRefuses443Title : null;
  }
  if (!clientIsBranch && !daemonIsBranch) return branchRelayEarlierTitle(mode);
  return branchRelayMixedTitle(
    clientIsBranch ? 'branch' : 'earlier',
    daemonIsBranch ? 'branch' : 'earlier',
  );
}
