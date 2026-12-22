import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The configuration in force on the endpoint, and the Atsign, device and
/// config Atsign it was applied under.
final class SavedConfig {
  /// The configuration.
  final ServicesConfig config;

  /// The Atsign it was applied under.
  final String atsign;

  /// The device it was applied under.
  final String device;

  /// The config Atsign it was applied under.
  final String configAtsign;

  /// Creates a saved configuration.
  const SavedConfig(
    this.config, {
    required this.atsign,
    required this.device,
    required this.configAtsign,
  });

  /// Whether this was applied under the Atsign, device and config Atsign
  /// [settings] name.
  bool isFor(DaemonSettings settings) =>
      atsign == settings.atsign &&
      device == settings.device &&
      configAtsign == settings.configAtsign;

  /// The text saved in the state directory.
  String encode() => jsonEncode({
        'atsign': atsign,
        'device': device,
        'configAtsign': configAtsign,
        'config': config.toJson(),
      });

  /// Reads [text] as [encode] wrote it; null when it is not such text, names
  /// no Atsign, device or config Atsign, or its configuration has problems.
  static SavedConfig? decode(String text) {
    final Object? tree;
    try {
      tree = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (tree
        case {
          'atsign': final String atsign,
          'device': final String device,
          'configAtsign': final String configAtsign,
          'config': final Object? config,
        }) {
      return switch (ServicesConfig.read(config)) {
        Parsed(:final value) => SavedConfig(
            value,
            atsign: atsign,
            device: device,
            configAtsign: configAtsign,
          ),
        Refused() => null,
      };
    }
    return null;
  }
}
