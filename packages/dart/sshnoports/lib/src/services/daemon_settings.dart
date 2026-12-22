import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart'
    show getDefaultAtKeysFilePath, getHomeDirectory;
import 'package:config/config.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/utils.dart';
import 'package:yaml/yaml.dart';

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

/// What to do about a [value] that should be text and is a number or a bool.
String _quoteIt(Object? value) =>
    value is num || value is bool ? ' (quote it)' : '';

/// Why the settings file does not parse, and where: the parser's message with
/// its line and column.
String _notYaml(YamlException e) {
  // NOTE an undefined tag is reported without its name.
  final String what = e.message.startsWith('Undefined tag:')
      ? 'Undefined tag.'
      : e.message;
  final span = e.span!;
  return 'is not valid YAML ("$what" at line ${span.start.line + 1}, column'
      ' ${span.start.column + 1})'
      '${span.text == '@' ? ': quote a value that starts with @' : ''}';
}

/// The config Atsign the settings file at [path] of the endpoint [atsign]
/// names as [value] under [configAtsignSettingsKey], in canonical form.
String _configAtsign(String path, Object? value, {required String atsign}) {
  if (value == null) {
    throw SettingsException('$path: the settings file names no config Atsign'
        ' at $configAtsignSettingsKey');
  }
  final String? configAtsign =
      value is String ? canonicalAtsign(value) : null;
  if (configAtsign == null) {
    throw SettingsException(
        '$path: $configAtsignSettingsKey is not a valid Atsign'
        '${_quoteIt(value)}');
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
/// names no config Atsign, one that is not a valid Atsign, or the endpoint's
/// own. The message names the setting's key, or the line and column.
DaemonSettings readDaemonSettings(String path) {
  if (!File(path).existsSync()) {
    throw SettingsException('$path does not exist');
  }
  final SshnpdConfigBroker broker = SshnpdConfigBroker();
  final Configuration<SshnpdOption> c =
      Configuration<SshnpdOption>.resolveNoExcept(
    options: SshnpdOption.values,
    parsedArgs: SshnpdOption.parseArgs(['--config', path]),
    env: const {},
    configBroker: broker,
  );
  final Object? configAtsign;
  try {
    // NOTE throws when the broker could not read or parse the file.
    configAtsign = broker.valueOrNull(configAtsignSettingsKey, c);
  } on YamlException catch (e) {
    throw SettingsException('$path ${_notYaml(e)}');
  } on FileSystemException catch (e) {
    throw SettingsException(
        '$path could not be read: ${e.osError?.message ?? e.message}');
  }
  final List<String> invalid = [
    for (final SshnpdOption o in SshnpdOption.values)
      if (c.error(o) != null)
        if (o.option case StringOption(:final configKey!))
          '$configKey${_quoteIt(broker.valueOrNull(configKey, c))}'
        else
          '${o.option.configKey}',
  ];
  if (invalid.isNotEmpty) {
    throw SettingsException('$path: no valid value at ${invalid.join(', ')}');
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
  } on ArgumentError {
    throw SettingsException('$path: no valid value at'
        ' ${SshnpdOption.kems.option.configKey}, such as'
        ' ${PostQuantumOptions.defaultKemsValue}');
  }
  return DaemonSettings(
    atsign: atsign,
    device: device,
    configAtsign: _configAtsign(path, configAtsign, atsign: atsign),
    keysFile:
        c.optionalValue(SshnpdOption.keyfile) ?? _defaultKeysFile(path, atsign),
    passPhrase: passPhrase == null || passPhrase.isEmpty ? null : passPhrase,
    rootServer: c.value(SshnpdOption.rootServer),
    allowLegacyEncryption: c.value(SshnpdOption.allowLegacyEncryption),
    kems: kems,
  );
}
