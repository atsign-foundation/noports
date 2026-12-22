import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The text saved in the state directory while [config] is in force on the
/// endpoint [settings] describe.
String encodeSavedConfig(ServicesConfig config, DaemonSettings settings) =>
    jsonEncode({
      'atsign': settings.atsign,
      'device': settings.device,
      'configAtsign': settings.configAtsign,
      'config': config.toJson(),
    });

/// The configuration [text] holds, as [encodeSavedConfig] wrote it for the
/// Atsign, device and config Atsign [settings] name; null when it is not such
/// text, or its configuration has problems.
ServicesConfig? decodeSavedConfig(String? text, DaemonSettings settings) {
  if (text == null) return null;
  final Object? tree;
  try {
    tree = jsonDecode(text);
  } on FormatException {
    return null;
  }
  if (tree is! Map ||
      tree['atsign'] != settings.atsign ||
      tree['device'] != settings.device ||
      tree['configAtsign'] != settings.configAtsign) {
    return null;
  }
  return switch (ServicesConfig.read(tree['config'])) {
    Parsed(:final value) => value,
    Refused() => null,
  };
}
