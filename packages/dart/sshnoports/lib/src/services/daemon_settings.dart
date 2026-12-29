import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart'
    show getDefaultAtKeysFilePath, getHomeDirectory;
import 'package:config/config.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_services/noports_services.dart'
    show configAtsignSetting, staySetting;

/// The path of the daemon's settings file on Linux.
const String defaultDaemonSettingsPath = '/etc/noports/sshnpd.yaml';

/// The settings of the endpoint's own daemon that `atsc services` takes:
/// who the endpoint is, how its Atsign opens, which Atsign shares its
/// configuration with it, and whether a run stays.
final class DaemonSettings {
  /// The endpoint's Atsign, in canonical form.
  final String atsign;

  /// The endpoint's device name.
  final String device;

  /// The Atsign that shares the endpoint's configuration with it and is
  /// shared its status, in canonical form. Never the endpoint's own Atsign.
  final String configAtsign;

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

  /// Whether a run of `atsc services apply` stays once it has applied the
  /// configuration, watching for changes, instead of ending.
  final bool stay;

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
    this.stay = false,
  });
}

/// The daemon's settings file, or the configuration saved on the endpoint, does
/// not give what is needed.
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
        '$path names no keys file at ${SshnpdOption.keyfile.option.configKey!}'
        ' and the home directory is not known');
  }
  return getDefaultAtKeysFilePath(home, atsign);
}

/// The config Atsign the settings file at [path] of the endpoint [atsign]
/// names as [value] under [configAtsignSetting], in canonical form. The
/// endpoint's own Atsign is refused: its enrollment can write records under
/// that Atsign, so the endpoint could write its own configuration.
String _configAtsign(String path, Object? value, {required String atsign}) {
  if (value == null) {
    throw SettingsException('$path: the settings file names no config Atsign'
        ' at $configAtsignSetting');
  }
  final String? configAtsign =
      value is String ? canonicalAtsign(value) : null;
  if (configAtsign == null) {
    throw SettingsException(
        '$path: $configAtsignSetting is not a valid Atsign'
        '${value is num || value is bool ? ' (quote it)' : ''}');
  }
  if (configAtsign == atsign) {
    throw SettingsException('$path: the config Atsign must be another Atsign'
        ' than the endpoint\'s own (at $configAtsignSetting)');
  }
  return configAtsign;
}

/// Whether the settings file at [path] says, as [value] under [staySetting],
/// that a run stays; false when it says nothing there.
bool _stay(String path, Object? value) => switch (value) {
      null => false,
      final bool stay => stay,
      _ => throw SettingsException('$path: $staySetting must be true or false'),
    };

/// The bytes of the settings file at [path], one for each character, to tell
/// whether it has changed; null when it cannot be read.
String? readSettingsBytes(String path) {
  try {
    return String.fromCharCodes(File(path).readAsBytesSync());
  } on FileSystemException {
    return null;
  }
}

/// Reads the daemon's settings from the file at [path], as sshnpd reads it,
/// and the config Atsign and whether a run stays, which sshnpd does not read.
///
/// Throws [SettingsException] when the file does not exist or cannot be read,
/// holds a value [SshnpdConfigBroker.resolve] refuses, names no Atsign or no
/// device, names no keys file when the home directory is not known, names no
/// config Atsign, one that is not a valid Atsign, or the endpoint's own, or
/// says whether a run stays with a value that is not a boolean.
/// The message names the file and repeats no value read from it.
DaemonSettings readDaemonSettings(String path) {
  if (!File(path).existsSync()) {
    throw SettingsException('$path does not exist or is not a file');
  }
  final SshnpdConfigBroker broker = SshnpdConfigBroker();
  final Configuration<SshnpdOption> c;
  try {
    c = broker.resolve(SshnpdOption.parseArgs(['--config', path]));
  } on SshnpdConfigurationError catch (e) {
    throw SettingsException('${e.message}');
  }
  if (c.valueSourceType(SshnpdOption.device) != ValueSourceType.config) {
    throw SettingsException(
        '$path names no device at ${SshnpdOption.device.option.configKey!}');
  }
  final Object? configAtsign = broker.valueOrNull(configAtsignSetting, c);
  final Object? stay = broker.valueOrNull(staySetting, c);
  final String atsign = canonicalAtsign(c.value(SshnpdOption.atsign))!;
  final String? passPhrase = c.optionalValue(SshnpdOption.passPhrase);
  return DaemonSettings(
    atsign: atsign,
    device: snakifyDeviceName(c.value(SshnpdOption.device)),
    configAtsign: _configAtsign(path, configAtsign, atsign: atsign),
    keysFile:
        c.optionalValue(SshnpdOption.keyfile) ?? _defaultKeysFile(path, atsign),
    passPhrase: passPhrase == null || passPhrase.isEmpty ? null : passPhrase,
    rootServer: c.value(SshnpdOption.rootServer).trim(),
    allowLegacyEncryption: c.value(SshnpdOption.allowLegacyEncryption),
    kems: PostQuantumOptions.parseKems(c.value(SshnpdOption.kems)),
    stay: _stay(path, stay),
  );
}
