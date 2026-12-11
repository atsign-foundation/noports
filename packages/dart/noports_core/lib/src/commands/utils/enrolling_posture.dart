import 'package:args/args.dart';
import 'package:at_client/at_client.dart' show AtClient, PqPosture;
import 'package:noports_core/src/common/post_quantum.dart';

/// The posture an enrolling or approving command runs at when `--posture`
/// names none.
const PqPosture defaultEnrollingPosture = PqPosture.pqActive;

/// [posture] minting keys for, and sealing to, [kems], preferred first.
PqPosture withKems(PqPosture posture, List<String> kems) => posture.copyWith(
  keyEstablishmentAlgorithms: kems,
  sealsToKeyAlgorithms: kems,
);

/// Adds `--kems` to [parser], as every NoPorts program takes it.
void addKemsOption(ArgParser parser, {bool hide = false}) => parser.addOption(
  PostQuantumOptions.kemsOption,
  defaultsTo: PostQuantumOptions.defaultKemsValue,
  help: PostQuantumOptions.kemsHelp,
  hide: hide,
);

/// The KEMs `--kems` names in [results], checked by
/// [PostQuantumOptions.parseKems], which throws an [ArgumentError] for a list
/// it refuses.
List<String> kemsIn(ArgResults results) =>
    PostQuantumOptions.parseKems(results[PostQuantumOptions.kemsOption]);

/// Opens the client an approving command runs on, as at_client_cli's
/// `createAtClient` does.
typedef ApproverClientOpener =
    Future<AtClient> Function({
      required String atSign,
      String? atKeysFilePath,
      String? rootDomain,
      String? passPhrase,
      PqPosture? posture,
      bool waitForPqStartup,
      int maxConnectAttempts,
      String? appName,
      String? appVersion,
    });
