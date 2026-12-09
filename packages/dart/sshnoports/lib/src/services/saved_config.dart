import 'dart:convert';

import 'package:noports_services/noports_services.dart';

/// The configuration in force on the endpoint, and where it was read from.
final class SavedConfig {
  /// The configuration.
  final ServicesConfig config;

  /// Where it was read from.
  final ConfigSource from;

  /// Creates a saved configuration.
  const SavedConfig(this.config, this.from);

  /// The text saved in the state directory.
  String encode() => '{"from":${jsonEncode(from.name)},'
      '"config":${config.encode()}}';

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
    return switch (ServicesConfig.parse(jsonEncode(tree['config']))) {
      Parsed(:final value) => SavedConfig(value, source),
      Refused() => null,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is SavedConfig && other.config == config && other.from == from;

  @override
  int get hashCode => Object.hash(config, from);
}
