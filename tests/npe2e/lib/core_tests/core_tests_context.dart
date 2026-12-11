import 'dart:io';
import 'package:npe2e/client_binary.dart';
import 'package:npe2e/docker_instance.dart';
import 'package:npe2e/noports_v6.dart';
import 'package:npe2e/noports_version.dart';

class CoreTestsContext {
  final String testRunId;
  final String clientAtsign;
  final String daemonAtsign;
  final String relayAtsign;
  final String unauthorizedAtsign;
  final String rootDomain;
  final String remoteUsername;
  final String identityFilePath;
  final List<ClientBinary> clientBinaries;
  final List<(String, DockerInstance)>
  dockerInstances; // deviceName, DockerInstance
  final Map<String, File> apkamKeys;
  final Map<String, File> legacyApkamKeys;

  /// A copy of the unauthorized atSign's own keyfile, for the one client that
  /// runs as it.
  final File unauthorizedKeysFile;
  final Directory logsDirectory;

  CoreTestsContext({
    required this.testRunId,
    required this.clientAtsign,
    required this.daemonAtsign,
    required this.relayAtsign,
    required this.unauthorizedAtsign,
    required this.rootDomain,
    required this.remoteUsername,
    required this.identityFilePath,
    required this.clientBinaries,
    required this.dockerInstances,
    required this.apkamKeys,
    required this.legacyApkamKeys,
    required this.unauthorizedKeysFile,
    required this.logsDirectory,
  });

  /// The client keyfile for a client of [clientVersion].
  File clientKeysFile(NoPortsVersion clientVersion) => keyfileFor(
    clientVersion,
    v6: apkamKeys[clientAtsign]!,
    legacy: legacyApkamKeys[clientAtsign]!,
  );

  /// The `-k` a client of [clientVersion] is given, with the options that let
  /// it reach peers with no post-quantum key.
  List<String> clientKeysArgs(NoPortsVersion clientVersion) => [
    '-k',
    clientKeysFile(clientVersion).path,
    ...legacyEncryptionArgs(clientVersion),
  ];
}
