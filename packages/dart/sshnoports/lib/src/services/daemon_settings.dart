import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart'
    show getDefaultAtKeysFilePath, getHomeDirectory;
import 'package:config/config.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/utils.dart';

/// The path of the daemon's settings file on Linux.
const String defaultDaemonSettingsPath = '/etc/noports/sshnpd.yaml';

/// Where the settings file names the config Atsign; sshnpd never reads it.
const String configAtsignSettingsKey = '/services/config-atsign';

/// The settings of the endpoint's own daemon that `atsc services` takes:
/// who the endpoint is, how its Atsign opens, and which Atsign shares its
/// configuration with it.
final class DaemonSettings {
  /// The endpoint's Atsign, in canonical form.
  final String atsign;

  /// The endpoint's device name.
  final String device;

  /// The Atsign that shares the endpoint's configuration with it and is
  /// shared its status, in canonical form; null when the settings file
  /// names none. Never the endpoint's own Atsign.
  final String? configAtsign;

  /// The path of the Atsign's keys file.
  final String keysFile;

  /// The keys file's passphrase; null when the settings file sets none.
  final String? passPhrase;

  /// The atDirectory address.
  final String rootServer;

  /// Whether the daemon, and the tunnels `atsc services` runs, may send with
  /// legacy encryption. `atsc services` itself never does.
  final bool allowLegacyEncryption;

  /// The KEMs the daemon mints and seals to, preferred first, as at_client
  /// names them.
  final List<String> kems;

  /// Creates settings.
  const DaemonSettings({
    required this.atsign,
    required this.device,
    required this.configAtsign,
    required this.keysFile,
    required this.passPhrase,
    required this.rootServer,
    required this.allowLegacyEncryption,
    required this.kems,
  });

  /// The post-quantum options the daemon runs with.
  PostQuantumOptions get postQuantum => PostQuantumOptions(
        allowLegacyEncryption: allowLegacyEncryption,
        kems: kems,
      );
}

/// The daemon's settings file could not be read, or lacks what is needed.
final class SettingsException implements Exception {
  /// What is wrong, in words a person can act on.
  final String message;

  /// Creates the exception.
  const SettingsException(this.message);

  @override
  String toString() => message;
}

/// Where sshnpd looks for [atsign]'s keys when the file at [path] names none.
String _defaultKeysFile(String path, String atsign) {
  final String? home = getHomeDirectory();
  if (home == null) {
    throw SettingsException(
        '$path names no keys file and the home directory is not known');
  }
  return getDefaultAtKeysFilePath(home, atsign);
}

/// The config Atsign the settings file at [path] names under
/// [configAtsignSettingsKey], in canonical form, or null when it names none.
String? _configAtsign(
  String path,
  Object? value, {
  required String atsign,
}) {
  if (value == null) return null;
  final String? configAtsign =
      value is String ? canonicalAtsign(value) : null;
  if (configAtsign == null) {
    throw SettingsException(
        '$path: $configAtsignSettingsKey is not a valid Atsign');
  }
  if (configAtsign == atsign) {
    throw SettingsException('$path: the config Atsign at'
        ' $configAtsignSettingsKey must be another Atsign than the'
        ' endpoint\'s own');
  }
  return configAtsign;
}

/// Reads the daemon's settings from the file at [path], as sshnpd reads it,
/// and the config Atsign, which sshnpd does not read.
///
/// Throws [SettingsException] when the file does not exist or cannot be read,
/// names no valid Atsign, names no device or an invalid one, lists a KEM that
/// is not valid, names no keys file when the home directory is not known, or
/// names a config Atsign that is not a valid Atsign or is the endpoint's own.
DaemonSettings readDaemonSettings(String path) =>
    _readDaemonSettings(path, strict: true).settings;

/// The daemon's settings, and what is wrong with the config Atsign the
/// settings file names when it was set aside; null when it was not.
typedef SettingsRead = ({DaemonSettings settings, String? configAtsignProblem});

/// Reads the daemon's settings as [readDaemonSettings] does, except that a
/// config Atsign that is not a valid Atsign or is the endpoint's own is
/// treated as unset, and the read says what is wrong with it.
SettingsRead readDaemonSettingsLeniently(String path) =>
    _readDaemonSettings(path, strict: false);

SettingsRead _readDaemonSettings(String path, {required bool strict}) {
  if (!File(path).existsSync()) {
    throw SettingsException('$path does not exist');
  }
  final SshnpdConfigBroker broker = SshnpdConfigBroker();
  final Configuration<SshnpdOption> c;
  try {
    c = Configuration<SshnpdOption>.resolveNoExcept(
      options: SshnpdOption.values,
      parsedArgs: SshnpdOption.parseArgs(['--config', path]),
      env: const {},
      configBroker: broker,
    );
  } catch (e) {
    throw SettingsException('$path could not be read: $e');
  }
  if (c.errors.isNotEmpty) {
    throw SettingsException('$path: ${c.errors.join('; ')}');
  }
  final String? atsign = canonicalAtsign(c.optionalValue(SshnpdOption.atsign));
  if (atsign == null) {
    throw SettingsException('$path names no valid Atsign at /atsign/atsign');
  }
  if (c.valueSourceType(SshnpdOption.device) != ValueSourceType.config) {
    throw SettingsException('$path names no device at /device/name');
  }
  final String device = snakifyDeviceName(c.value(SshnpdOption.device));
  if (invalidDeviceName(device)) {
    throw SettingsException('$path: $invalidDeviceNameMsg');
  }
  final String? passPhrase = c.optionalValue(SshnpdOption.passPhrase);
  final List<String> kems;
  try {
    kems = PostQuantumOptions.parseKems(c.value(SshnpdOption.kems));
  } on ArgumentError catch (e) {
    throw SettingsException('$path: ${e.message}');
  }
  String? configAtsign;
  String? configAtsignProblem;
  try {
    configAtsign = _configAtsign(
      path,
      broker.valueOrNull(configAtsignSettingsKey, c),
      atsign: atsign,
    );
  } on SettingsException catch (e) {
    if (strict) rethrow;
    configAtsignProblem = e.message;
  }
  return (
    settings: DaemonSettings(
      atsign: atsign,
      device: device,
      configAtsign: configAtsign,
      keysFile: c.optionalValue(SshnpdOption.keyfile) ??
          _defaultKeysFile(path, atsign),
      passPhrase: passPhrase == null || passPhrase.isEmpty ? null : passPhrase,
      rootServer: c.value(SshnpdOption.rootServer),
      allowLegacyEncryption: c.value(SshnpdOption.allowLegacyEncryption),
      kems: kems,
    ),
    configAtsignProblem: configAtsignProblem,
  );
}
