import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart'
    show getDefaultAtKeysFilePath, getHomeDirectory;
import 'package:config/config.dart';
import 'package:noports_core/sshnpd.dart';
import 'package:noports_core/utils.dart';

/// The path of the daemon's settings file on Linux.
const String defaultDaemonSettingsPath = '/etc/noports/sshnpd.yaml';

/// Where the settings file names the config Atsign; sshnpd never reads it.
const String _configAtsignKey = '/services/config-atsign';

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
        '$path names no keys file at /atsign/keys and the home directory is not'
        ' known');
  }
  return getDefaultAtKeysFilePath(home, atsign);
}

/// The config Atsign the settings file at [path] of the endpoint [atsign]
/// names as [value] under [_configAtsignKey], in canonical form. The endpoint's
/// own Atsign is refused: its enrollment can write records under that Atsign,
/// so the endpoint could write its own configuration.
String _configAtsign(String path, Object? value, {required String atsign}) {
  if (value == null) {
    throw SettingsException('$path: the settings file names no config Atsign'
        ' at $_configAtsignKey');
  }
  final String? configAtsign =
      value is String ? canonicalAtsign(value) : null;
  if (configAtsign == null) {
    throw SettingsException(
        '$path: $_configAtsignKey is not a valid Atsign'
        '${value is num || value is bool ? ' (quote it)' : ''}');
  }
  if (configAtsign == atsign) {
    throw SettingsException('$path: the config Atsign must be another Atsign'
        ' than the endpoint\'s own (at $_configAtsignKey)');
  }
  return configAtsign;
}

/// What [check] returns, with what it refuses thrown as a [SettingsException].
T _asSettings<T>(T Function() check) {
  try {
    return check();
  } on SshnpdConfigurationError catch (e) {
    throw SettingsException('${e.message}');
  }
}

/// Reads the daemon's settings from the file at [path], as sshnpd reads it,
/// and the config Atsign, which sshnpd does not read.
///
/// Throws [SettingsException] when the file does not exist or cannot be read,
/// names no valid Atsign, names no device or an invalid one, lists a KEM that
/// is not valid, names a root server that is not valid, names no keys file
/// when the home directory is not known, or names no config Atsign, one that
/// is not a valid Atsign, or the endpoint's own. The message names the file:
/// it gives the line and column where the file is not valid YAML, the type of
/// an unexpected error, and the key of a setting that is missing or invalid,
/// with the reason for an invalid Atsign, device name, KEM list or root
/// server. A value of the wrong type is never in it.
DaemonSettings readDaemonSettings(String path) {
  if (!File(path).existsSync()) {
    throw SettingsException('$path does not exist or is not a file');
  }
  final SshnpdConfigBroker broker = SshnpdConfigBroker();
  final ParsedArgs args = SshnpdOption.parseArgs(['--config', path]);
  final Configuration<SshnpdOption> c =
      Configuration<SshnpdOption>.resolveNoExcept(
    options: SshnpdOption.values,
    parsedArgs: args,
    env: const {},
    configBroker: broker,
  );
  final String? problem = broker.problem(c, args);
  if (problem != null) {
    throw SettingsException(problem);
  }
  final Object? configAtsign = broker.valueOrNull(_configAtsignKey, c);
  final String atsign = _asSettings(() => SshnpdParams.parseAtsign(
      c.value(SshnpdOption.atsign),
      setting: broker.nameOf(SshnpdOption.atsign, args)));
  if (c.valueSourceType(SshnpdOption.device) != ValueSourceType.config) {
    throw SettingsException('$path names no device at /device/name');
  }
  final String device = _asSettings(() => SshnpdParams.parseDevice(
      c.value(SshnpdOption.device),
      setting: broker.nameOf(SshnpdOption.device, args)));
  final String? passPhrase = c.optionalValue(SshnpdOption.passPhrase);
  final List<String> kems = _asSettings(() => SshnpdParams.parseKems(
      c.value(SshnpdOption.kems),
      setting: broker.nameOf(SshnpdOption.kems, args)));
  final String rootServer = _asSettings(() => SshnpdParams.parseRoot(
      c.value(SshnpdOption.rootServer),
      setting: broker.nameOf(SshnpdOption.rootServer, args)));
  return DaemonSettings(
    atsign: atsign,
    device: device,
    configAtsign: _configAtsign(path, configAtsign, atsign: atsign),
    keysFile:
        c.optionalValue(SshnpdOption.keyfile) ?? _defaultKeysFile(path, atsign),
    passPhrase: passPhrase == null || passPhrase.isEmpty ? null : passPhrase,
    rootServer: rootServer,
    allowLegacyEncryption: c.value(SshnpdOption.allowLegacyEncryption),
    kems: kems,
  );
}
