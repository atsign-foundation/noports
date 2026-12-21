import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The configuration in force on the endpoint, and the Atsign, device and
/// config Atsign it was applied under.
final class SavedConfig {
  /// The configuration.
  final ServicesConfig config;

  /// The Atsign it was applied under; null in text that names none.
  final String? atsign;

  /// The device it was applied under; null in text that names none.
  final String? device;

  /// The config Atsign it was applied under; null in text that names none.
  final String? configAtsign;

  /// Creates a saved configuration.
  const SavedConfig(
    this.config, {
    this.atsign,
    this.device,
    this.configAtsign,
  });

  /// Whether the saved text names both an Atsign and a device.
  bool get namesIdentity => atsign != null && device != null;

  /// Whether this was applied under the Atsign and device [settings] name.
  bool isForEndpoint(DaemonSettings settings) =>
      atsign == settings.atsign && device == settings.device;

  /// Whether this was applied under the Atsign, device and config Atsign
  /// [settings] name; under any config Atsign when they name none.
  bool isFor(DaemonSettings settings) =>
      isForEndpoint(settings) &&
      (settings.configAtsign == null ||
          configAtsign == settings.configAtsign);

  /// The text saved in the state directory.
  String encode() => jsonEncode({
        'atsign': atsign,
        'device': device,
        'configAtsign': configAtsign,
        'config': config.toJson(),
      });

  /// Reads [text] as [encode] wrote it; null when it is not such text or
  /// its configuration has problems.
  static SavedConfig? decode(String text) {
    final Object? tree;
    try {
      tree = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (tree is! Map<String, Object?>) return null;
    final Map<String, Object?> fields = tree;
    String? stringAt(String name) => switch (fields[name]) {
          final String value => value,
          _ => null,
        };
    return switch (ServicesConfig.read(fields['config'])) {
      Parsed(:final value) => SavedConfig(
          value,
          atsign: stringAt('atsign'),
          device: stringAt('device'),
          configAtsign: stringAt('configAtsign'),
        ),
      Refused() => null,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is SavedConfig &&
      other.config == config &&
      other.atsign == atsign &&
      other.device == device &&
      other.configAtsign == configAtsign;

  @override
  int get hashCode => Object.hash(config, atsign, device, configAtsign);
}
