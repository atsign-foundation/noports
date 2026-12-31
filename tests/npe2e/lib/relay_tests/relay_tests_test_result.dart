import 'package:npe2e/noports_version.dart';
import 'package:npe2e/test_result.dart';

class RelayTestResult extends TestResult {
  /// The builds of the client, daemon and relay, as [buildName] names them.
  final String clientBuild;
  final String daemonBuild;
  final String relayBuild;
  final String caseName;
  final String clientMode;
  final String relayMode;
  final bool expectedSuccess;

  /// Why the result failed, when the pack can say.
  final String? failure;

  RelayTestResult({
    required super.testName,
    required this.clientBuild,
    required this.daemonBuild,
    required this.relayBuild,
    required this.caseName,
    required this.clientMode,
    required this.relayMode,
    required this.expectedSuccess,
    required super.status,
    required super.exitCode,
    this.failure,
  });

  /// The builds and case this result is for, as the report prints them.
  String get extra =>
      '(client: $clientBuild, daemon: $daemonBuild, relay: $relayBuild, '
      'case: $caseName, clientMode: $clientMode, relayMode: $relayMode, '
      'expect: ${expectedSuccess ? 'success' : 'failure'})';
}

/// A client's or daemon's build: `branch` for `current`, `released` for
/// [releasedVersion], `earlier` for any other release.
String buildName(NoPortsVersion version, NoPortsVersion releasedVersion) {
  final String name = '${version.language.name[0]}:${version.version}';
  if (version.version == 'current') return 'branch $name';
  if (version.language == releasedVersion.language &&
      version.version == releasedVersion.version) {
    return 'released $name';
  }
  return 'earlier $name';
}
