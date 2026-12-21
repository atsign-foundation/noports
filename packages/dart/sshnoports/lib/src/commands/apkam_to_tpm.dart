// SPIKE: hardware-held APKAM keys.
import 'dart:io';

import 'package:args/args.dart';
import 'package:at_client_cli/at_client_cli.dart';
import 'package:at_utils/at_utils.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';

/// Moves the APKAM key of the enrollment in a keyfile into this machine's
/// TPM 2.0, so that the keyfile no longer authenticates anywhere else.
///
/// The enrollment keeps its id and its permissions: its key is replaced on
/// the atServer by one generated in the TPM. Afterwards NoPorts commands
/// using the keyfile need `NOPORTS_APKAM_CUSTODY=tpm2`.
Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addOption('atsign', abbr: 'a', mandatory: true, help: 'The atSign')
    ..addOption('key-file', abbr: 'k', help: 'The atSign\'s atKeys file')
    ..addOption('algorithm',
        defaultsTo: 'ecc_secp256r1',
        allowed: ['ecc_secp256r1', 'rsa2048'],
        help: 'The algorithm of the key to generate in the TPM')
    ..addOption('root-domain', defaultsTo: DefaultArgs.rootDomain)
    ..addFlag('help', abbr: 'h', negatable: false);
  PostQuantumOptions.addTo(parser);
  final ArgResults parsed;
  try {
    parsed = parser.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n${parser.usage}');
    exit(64);
  }
  if (parsed.flag('help')) {
    stdout.writeln(parser.usage);
    return;
  }

  final atsign = AtUtils.fixAtSign(parsed.option('atsign')!);
  final home = getHomeDirectory(throwIfNull: true)!;
  final keyFile =
      parsed.option('key-file') ?? getDefaultAtKeysFilePath(home, atsign);
  final hardware = Tpm2ApkamHardware();
  final algorithm = SigningAlgoType.values.byName(parsed.option('algorithm')!);

  try {
    final client = await createAtClientCli(
      atsign: atsign,
      atKeysFilePath: keyFile,
      rootDomain: parsed.option('root-domain')!,
      storagePath: standardAtClientStoragePath(
        baseDir: home,
        atSign: atsign,
        progName: '.apkam_to_tpm',
        uniqueID: '${DateTime.now().millisecondsSinceEpoch}',
      ),
      namespace: DefaultArgs.namespace,
      appName: 'atsc.apkam_to_tpm',
      postQuantum: PostQuantumOptions.fromArgResults(parsed),
      atServiceFactory: ServiceFactoryWithNoOpSyncService(),
      apkamHardware: hardware,
    );
    final enrollmentId = await moveApkamKeyToHardware(
      atSign: atsign,
      keys: CliKeys.fileFor(atsign, path: keyFile, apkamHardware: hardware),
      atLookUp: client.getRemoteSecondary()!.atLookUp,
      algorithm: algorithm,
    );
    await client.stop();
    stdout.writeln(
      'Enrollment $enrollmentId of $atsign now authenticates with a '
      '${algorithm.name} key held in this machine\'s TPM.\n'
      'Set $apkamCustodyEnvironmentVariable=tpm2 for commands that use '
      '$keyFile.',
    );
    exit(0);
  } catch (e) {
    stderr.writeln(e.toString());
    exit(1);
  }
}
