import 'package:at_client_cli/at_client_cli.dart';
import 'package:config/config.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/post_quantum.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/common/unix_socket.dart';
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
    final SshnpdConfigBroker broker = SshnpdConfigBroker();
    final Configuration<SshnpdOption> c =
        Configuration<SshnpdOption>.resolveNoExcept(
          options: SshnpdOption.values,
          parsedArgs: parsedArgs,
          configBroker: broker,
        );

    if (c.value(SshnpdOption.version)) {
      versionCallback?.call();
    }

    if (c.value(SshnpdOption.help)) {
      helpCallback?.call();
    }

    if (c.value(SshnpdOption.doctor)) {
      await doctorCallback?.call();
    }

    final String? problem = broker.problem(c, parsedArgs);
    if (problem != null) {
      throw SshnpdConfigurationError(problem);
    }

    String nameOf(SshnpdOption option) => broker.nameOf(option, parsedArgs);

    Atsign deviceAtsign = parseAtsign(
      c.value(SshnpdOption.atsign),
      setting: nameOf(SshnpdOption.atsign),
    );

    if (c.optionalValue(SshnpdOption.managers) == null &&
        c.optionalValue(SshnpdOption.policyManager) == null) {
      final String? file = broker.file;
      throw SshnpdConfigurationError(
        file == null
            ? 'At least one of --managers and --policy-manager'
                  ' options must be supplied.'
            : '$file: ${SshnpdOption.managers.option.configKey} or'
                  ' ${SshnpdOption.policyManager.option.configKey} must be set',
      );
    }
    String homeDirectory = getHomeDirectory()!;

    final String device = parseDevice(
      c.value(SshnpdOption.device),
      setting: nameOf(SshnpdOption.device),
    );
    bool makeDeviceInfoVisible =
        !(c.optionalValue(SshnpdOption.hide) ?? !c.value(SshnpdOption.unHide));
    // Normalize/validate the sshPublicKeyPermissions
    String normalizedPermissions = c
        .value(SshnpdOption.sshPublicKeyPermissions)
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join(",");
    // don't remove newlines, since internal whitespace may be important to what they are trying to do
    if (RegExp(r'[\r\n]').hasMatch(normalizedPermissions)) {
      // bad input... newlines are dangerous
      throw SshnpdConfigurationError(
        '${nameOf(SshnpdOption.sshPublicKeyPermissions)}:'
        ' $invalidSshKeyPermissionsMsg',
      );
    }

    var permitOpen = c.optionalValue(SshnpdOption.permitOpen)?.join(",");
    // #1295 - if we have a policy-manager arg and no permit-open arg
    // then we set permit-open '*:*' (since the policy manager will
    // be taking care of decisions in any event)
    permitOpen ??= c.optionalValue(SshnpdOption.policyManager) == null
        ? DefaultSshnpdArgs.permitOpen
        : '*:*';
    for (final String entry in permitOpen.split(',').map((e) => e.trim())) {
      final String? problem = UnixSocket.ruleProblem(entry);
      if (problem != null) {
        throw SshnpdConfigurationError(
          parsedArgs.wasParsed(SshnpdOption.permitOpen.option)
              ? 'Invalid --permit-open entry $problem'
              : '${nameOf(SshnpdOption.permitOpen)}: invalid entry $problem',
        );
      }
    }

    final String rootDomain = parseRoot(
      c.value(SshnpdOption.rootServer),
      setting: nameOf(SshnpdOption.rootServer),
    );

    final managers = c
        .optionalValue(SshnpdOption.managers)
        ?.map((m) => parseAtsign(m, setting: nameOf(SshnpdOption.managers)))
        .toList();

    final String? policyManager = c.optionalValue(SshnpdOption.policyManager);
    final Atsign? policyManagerAtsign = policyManager == null
        ? null
        : parseAtsign(
            policyManager,
            setting: nameOf(SshnpdOption.policyManager),
          );
    return SshnpdParams(
      device: device,
      username: getUserName(throwIfNull: true)!,
      homeDirectory: homeDirectory,
      managerAtsigns: managers ?? [],
      policyManagerAtsign: policyManagerAtsign,
      atKeysFilePath:
          c.optionalValue(SshnpdOption.keyfile) ??
          getDefaultAtKeysFilePath(homeDirectory, deviceAtsign),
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
      rootDomain: rootDomain,
      localSshdPort: c.value(SshnpdOption.localSshdPort),
      sshPublicKeyPermissions: normalizedPermissions,
      ephemeralPermissions: c
          .value(SshnpdOption.sshEphemeralPermissions)
          .join(","),
      sshAlgorithm: c.value(SshnpdOption.sshAlgorithm),
      deviceGroup: c.value(SshnpdOption.deviceGroup),
      storagePath:
          c.optionalValue(SshnpdOption.storagePath)?.path ??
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
        kems: parseKems(
          c.value(SshnpdOption.kems),
          setting: nameOf(SshnpdOption.kems),
        ),
      ),
      unixSockets: c.value(SshnpdOption.unixSockets),
    );
  }

  /// [value] as an Atsign, throwing a [SshnpdConfigurationError] that names
  /// [setting] when it is not one.
  static Atsign parseAtsign(String value, {required String setting}) {
    try {
      return value.toAtsign();
    } on AtException catch (e) {
      throw SshnpdConfigurationError('$setting: ${e.message}');
    }
  }

  /// [value] when it names a root server, throwing a
  /// [SshnpdConfigurationError] that names [setting] when it does not.
  static String parseRoot(String value, {required String setting}) {
    try {
      AtRootDomain.parse(value);
    } on AtException catch (e) {
      throw SshnpdConfigurationError('$setting: ${e.message}');
    }
    return value;
  }

  /// The device name [value] stands for, throwing a
  /// [SshnpdConfigurationError] that names [setting] when it is not allowed.
  static String parseDevice(String value, {required String setting}) {
    final String device = snakifyDeviceName(value);
    if (invalidDeviceName(device)) {
      throw SshnpdConfigurationError('$setting: $invalidDeviceNameMsg');
    }
    return device;
  }

  /// The KEMs [value] names, throwing a [SshnpdConfigurationError] that names
  /// [setting] when the list is not allowed.
  static List<String> parseKems(String value, {required String setting}) {
    try {
      return PostQuantumOptions.parseKems(value, setting: setting);
    } on ArgumentError catch (e) {
      throw SshnpdConfigurationError(e.message);
    }
  }
}
