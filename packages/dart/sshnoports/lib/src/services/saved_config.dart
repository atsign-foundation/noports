import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The configuration in force on the endpoint, where it was read from, and
/// the Atsign and device it was applied under.
final class SavedConfig {
  /// The configuration.
  final ServicesConfig config;

  /// Where it was read from.
  final ConfigSource from;

  /// The Atsign it was applied under; null in text that names none.
  final String? atsign;

  /// The device it was applied under; null in text that names none.
  final String? device;

  /// Creates a saved configuration.
  const SavedConfig(this.config, this.from, {this.atsign, this.device});

  /// Whether the saved text names both an Atsign and a device.
  bool get namesIdentity => atsign != null && device != null;

  /// Whether this was applied under the Atsign and device [settings] name.
  bool isFor(DaemonSettings settings) =>
      atsign == settings.atsign && device == settings.device;

  /// The text saved in the state directory.
  String encode() => jsonEncode({
        'from': from.name,
        'atsign': atsign,
        'device': device,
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
    final Object? from = tree['from'];
    final ConfigSource? source =
        ConfigSource.values.where((s) => s.name == from).firstOrNull;
    if (source == null) return null;
    return switch (ServicesConfig.read(tree['config'])) {
      Parsed(:final value) => SavedConfig(
          value,
          source,
          atsign: tree['atsign'] is String ? tree['atsign'] as String : null,
          device: tree['device'] is String ? tree['device'] as String : null,
        ),
      Refused() => null,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is SavedConfig &&
      other.config == config &&
      other.from == from &&
      other.atsign == atsign &&
      other.device == device;

  @override
  int get hashCode => Object.hash(config, from, atsign, device);
}
