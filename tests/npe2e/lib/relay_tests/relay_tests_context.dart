import 'dart:io';

import 'package:npe2e/docker_image.dart';
import 'package:npe2e/noports_version.dart';

/// A container the pack started, with the command it was given and what, if
/// anything, reached outside the run.
typedef StartedContainer = ({
  String containerName,
  List<String> command,
  List<String> violations,
});

class RelayTestsContext {
  final String testRunId;
  final Directory baseDirectory;
  final Directory logsDirectory;
  final Map<String, File> apkamKeys;
  final List<DockerImage> dockerImages;
  final String clientAtsign;
  final String daemonAtsign;
  final String bootstrapRelayAtsign;
  final List<String> selfRelayAtsigns;
  final String rootDomain;

  /// The atSigns of the production relay's normal and 443 instances.
  final List<String> productionRelayAtsigns;

  /// The production relay's image, named by digest.
  final DockerImage productionRelayImage;

  /// The `v` release the released client and daemon come from.
  final NoPortsVersion releasedVersion;

  /// The client and daemon atSigns enrolled with pqActive keys, which no
  /// other scenario uses.
  final String pqClientAtsign;
  final String pqDaemonAtsign;

  /// Every container the pack started, in order.
  final List<StartedContainer> startedContainers = [];

  RelayTestsContext({
    required this.testRunId,
    required this.baseDirectory,
    required this.logsDirectory,
    required this.apkamKeys,
    required this.dockerImages,
    required this.clientAtsign,
    required this.daemonAtsign,
    required this.bootstrapRelayAtsign,
    required this.selfRelayAtsigns,
    required this.rootDomain,
    required this.productionRelayAtsigns,
    required this.productionRelayImage,
    required this.releasedVersion,
    required this.pqClientAtsign,
    required this.pqDaemonAtsign,
  });

  /// Every atSign the run enrolled keys for.
  Set<String> get runAtsigns => {
    clientAtsign,
    daemonAtsign,
    bootstrapRelayAtsign,
    ...selfRelayAtsigns,
    ...productionRelayAtsigns,
    pqClientAtsign,
    pqDaemonAtsign,
  };
}
