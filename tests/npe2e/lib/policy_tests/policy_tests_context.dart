import 'dart:io';

import 'package:npe2e/client_binary.dart';
import 'package:npe2e/docker_image.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';

class PolicyTestsContext {
  final String testRunId;
  final Directory baseDirectory;
  final Directory logsDirectory;
  final Directory daemonLogsDirectory;
  final Directory nppLogsDirectory;
  final Directory nppAtServerLogsDirectory;
  final Map<String, File> apkamKeys;

  /// The legacy-posture enrollments of the same atSigns, for released
  /// programs and C daemons.
  final Map<String, File> legacyApkamKeys;

  /// The device a narrow daemon runs as: its enrollment holds only the
  /// namespaces named for this device.
  final String narrowDeviceName;

  /// The daemon Atsign's keyfile for [narrowDeviceName]'s narrow enrollment.
  final File narrowDaemonApkamKeysFile;

  /// The legacy-posture twin of [narrowDaemonApkamKeysFile], for the C
  /// daemon.
  final File legacyNarrowDaemonApkamKeysFile;

  /// The daemon Atsign's keyfile for an enrollment that may only read
  /// [narrowDeviceName]'s namespace.
  final File readOnlyDaemonApkamKeysFile;
  final List<ClientBinary> clientBinaries;
  final List<DockerImage> dockerImages;
  final String clientAtsign;
  final String daemonAtsign;
  final String relayAtsign;
  final String nppAtsign;
  final String nppAtServerAtsign;
  final String rootDomain;

  /// Run-level plain-text copy of the harness's narration. Lives under
  /// [logsDirectory] because CI archives only that tree, so this is the only
  /// place the narration survives a failed run.
  final File transcriptLogFile;

  final bool verbose;

  PolicyTestsContext({
    required this.testRunId,
    required this.baseDirectory,
    required this.logsDirectory,
    required this.daemonLogsDirectory,
    required this.nppLogsDirectory,
    required this.nppAtServerLogsDirectory,
    required this.apkamKeys,
    required this.legacyApkamKeys,
    required this.narrowDeviceName,
    required this.narrowDaemonApkamKeysFile,
    required this.legacyNarrowDaemonApkamKeysFile,
    required this.readOnlyDaemonApkamKeysFile,
    required this.clientBinaries,
    required this.dockerImages,
    required this.clientAtsign,
    required this.daemonAtsign,
    required this.relayAtsign,
    required this.nppAtsign,
    required this.nppAtServerAtsign,
    required this.rootDomain,
    required this.transcriptLogFile,
    required this.verbose,
  });

  /// The keyfile a program of [version] reads as [atsign].
  File keysFor(String atsign, NoPortsVersion version) => runsNoPortsV6(version)
      ? apkamKeys[atsign] ??
            (throw StateError('$atsign has no v6 enrollment in this run'))
      : legacyApkamKeys[atsign]!;

  /// The narrow daemon keyfile a daemon of [version] reads.
  File narrowKeysFor(NoPortsVersion version) => keyfileFor(
    version,
    v6: narrowDaemonApkamKeysFile,
    legacy: legacyNarrowDaemonApkamKeysFile,
  );
}
