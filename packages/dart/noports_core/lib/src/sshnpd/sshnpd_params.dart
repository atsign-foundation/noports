import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:config/config.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/common/validation_utils.dart';
import 'package:noports_core/src/sshnpd/sshnpd_config.dart';

/// The daemon's options and configuration file do not resolve to a daemon
/// that can run, and will not until someone edits them.
class SshnpdConfigurationError extends ArgumentError {
  /// Creates the error with [message], what the options or the file got wrong.
  SshnpdConfigurationError(super.message);
}

class SshnpdParams {
  final String device;
  final String username;

  /// Empty when the environment names no home directory, which [fromArgs]
  /// allows only when the keys file and the storage path are both given.
  final String homeDirectory;
  final List<String> managerAtsigns;
  final String? policyManagerAtsign;
  final String atKeysFilePath;
  final String passPhrase;
  final String deviceAtsign;
  final bool verbose;
  final bool debug;
  final bool makeDeviceInfoVisible;
  final bool addSshPublicKeys;

  /// The `--ssh-client` given on the command line, in the environment or in a
  /// config file, or null when none was.
  final SupportedSshClient? sshClient;
  final String rootDomain;
  final int localSshdPort;
  final String sshPublicKeyPermissions;
  final String ephemeralPermissions;
  final SupportedSshAlgorithm sshAlgorithm;
  final String deviceGroup;
  final String storagePath;
  final String permitOpen;
  final bool clearCachedPKs;
  final bool strict;
  final int clientKeyCheckSecs;
  final bool requireEnrollmentSignature;
  final PostQuantumOptions postQuantum;

  /// Whether requests to connect to a unix socket are entertained at all
  final bool unixSockets;

  SshnpdParams({
    required this.device,
    required this.username,
    required this.homeDirectory,
    required this.managerAtsigns,
    required this.policyManagerAtsign,
    required this.atKeysFilePath,
    required this.passPhrase,
    required this.deviceAtsign,
    required this.verbose,
    required this.debug,
    required this.makeDeviceInfoVisible,
    required this.addSshPublicKeys,
    required this.sshClient,
    required this.rootDomain,
    required this.localSshdPort,
    required this.sshPublicKeyPermissions,
    required this.ephemeralPermissions,
    required this.sshAlgorithm,
    required this.deviceGroup,
    required this.storagePath,
    required this.permitOpen,
    required this.clearCachedPKs,
    required this.strict,
    required this.clientKeyCheckSecs,
    required this.requireEnrollmentSignature,
    required this.postQuantum,
    this.unixSockets = false,
  }) {
    if (invalidDeviceName(device)) {
      throw SshnpdConfigurationError(invalidDeviceNameMsg);
    }
  }

  static Future<SshnpdParams> fromArgs(
    List<String> args, {
    void Function()? helpCallback,
    void Function()? versionCallback,
    Future<void> Function()? doctorCallback,
  }) async {
    // Arg check
    final ParsedArgs parsedArgs;
    try {
      parsedArgs = SshnpdOption.parseArgs(args);
    } on FormatException catch (e) {
      throw SshnpdConfigurationError(e.message);
    }
    // NOTE these are taken from the command line alone, so that they work
    // whatever the settings file holds.
    bool given(SshnpdOption<bool> option) =>
        parsedArgs.flag(option.option as FlagOption);
    if (given(SshnpdOption.version)) {
      versionCallback?.call();
    }

    if (given(SshnpdOption.help)) {
      helpCallback?.call();
    }

    if (given(SshnpdOption.doctor)) {
      await doctorCallback?.call();
    }

    final Configuration<SshnpdOption> c = SshnpdConfigBroker().resolve(
      parsedArgs,
    );

    if ((c.optionalValue(SshnpdOption.managers)?.isEmpty ?? true) &&
        c.optionalValue(SshnpdOption.policyManager) == null) {
      final File file = c.value(SshnpdOption.configFile);
      throw SshnpdConfigurationError(
        file.existsSync()
            ? '${file.path}: ${SshnpdOption.managers.option.configKey} or'
                  ' ${SshnpdOption.policyManager.option.configKey} must be set'
            : '--${SshnpdOption.managers.option.argName} or'
                  ' --${SshnpdOption.policyManager.option.argName} must be set',
      );
    }
    final Atsign deviceAtsign = c.value(SshnpdOption.atsign).toAtsign();
    final String homeDirectory = getHomeDirectory() ?? '';
    final String? keyFile = c.optionalValue(SshnpdOption.keyfile);
    final String? storagePath = c.optionalValue(SshnpdOption.storagePath)?.path;
    final List<String> needHome = [
      if (keyFile == null) '--${SshnpdOption.keyfile.option.argName}',
      if (storagePath == null) '--${SshnpdOption.storagePath.option.argName}',
    ];
    if (homeDirectory.isEmpty && needHome.isNotEmpty) {
      throw SshnpdConfigurationError(
        '${Platform.isWindows ? 'USERPROFILE' : 'HOME'} is not set: set it,'
        ' or give ${needHome.join(' and ')}',
      );
    }

    final String device = snakifyDeviceName(c.value(SshnpdOption.device));
    bool makeDeviceInfoVisible =
        !(c.optionalValue(SshnpdOption.hide) ?? !c.value(SshnpdOption.unHide));
    // Normalize/validate the sshPublicKeyPermissions
    String normalizedPermissions = c
        .value(SshnpdOption.sshPublicKeyPermissions)
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join(",");

    var permitOpen = c.optionalValue(SshnpdOption.permitOpen)?.join(",");
    // #1295 - if we have a policy-manager arg and no permit-open arg
    // then we set permit-open '*:*' (since the policy manager will
    // be taking care of decisions in any event)
    permitOpen ??= c.optionalValue(SshnpdOption.policyManager) == null
        ? DefaultSshnpdArgs.permitOpen
        : '*:*';
    final managers = c
        .optionalValue(SshnpdOption.managers)
        ?.map((m) => m.toAtsign())
        .toList();

    final Atsign? policyManagerAtsign = c
        .optionalValue(SshnpdOption.policyManager)
        ?.toAtsign();
    return SshnpdParams(
      device: device,
      username: getUserName(throwIfNull: true)!,
      homeDirectory: homeDirectory,
      managerAtsigns: managers ?? [],
      policyManagerAtsign: policyManagerAtsign,
      atKeysFilePath:
          keyFile ?? getDefaultAtKeysFilePath(homeDirectory, deviceAtsign),
      passPhrase: c.optionalValue(SshnpdOption.passPhrase) ?? "",
      deviceAtsign: deviceAtsign,
      verbose: c.value(SshnpdOption.verbose),
      debug: c.value(SshnpdOption.debug),
      makeDeviceInfoVisible: makeDeviceInfoVisible,
      addSshPublicKeys: c.value(SshnpdOption.addSshPublicKey),
      sshClient:
          c.valueSourceType(SshnpdOption.sshClient) ==
              ValueSourceType.defaultValue
          ? null
          : c.value(SshnpdOption.sshClient),
      rootDomain: c.value(SshnpdOption.rootServer),
      localSshdPort: c.value(SshnpdOption.localSshdPort),
      sshPublicKeyPermissions: normalizedPermissions,
      ephemeralPermissions: c
          .value(SshnpdOption.sshEphemeralPermissions)
          .join(","),
      sshAlgorithm: c.value(SshnpdOption.sshAlgorithm),
      deviceGroup: c.value(SshnpdOption.deviceGroup),
      storagePath:
          storagePath ??
          standardAtClientStoragePath(
            baseDir: homeDirectory,
            atSign: deviceAtsign,
            progName: 'sshnpd',
            uniqueID: device,
          ),
      permitOpen: permitOpen,
      clearCachedPKs: c.value(SshnpdOption.clearCachedPks),
      strict:
          c.optionalValue(SshnpdOption.strict) ?? policyManagerAtsign != null,
      clientKeyCheckSecs: c.value(SshnpdOption.clientKeyCheckSecs),
      requireEnrollmentSignature:
          c.value(SshnpdOption.requireEnrollmentSignature),
      postQuantum: PostQuantumOptions(
        allowLegacyEncryption: c.value(SshnpdOption.allowLegacyEncryption),
        kems: PostQuantumOptions.parseKems(c.value(SshnpdOption.kems)),
      ),
      unixSockets: c.value(SshnpdOption.unixSockets),
    );
  }
}
