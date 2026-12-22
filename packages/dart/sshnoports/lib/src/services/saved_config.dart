import 'dart:convert';

import 'package:noports_services/noports_services.dart';

import 'daemon_settings.dart';

/// The name of the record the endpoint [settings] describe reads its
/// configuration from, which names its Atsign, device and config Atsign.
String _recordOf(DaemonSettings settings) => '${configRecordKey(
      device: settings.device,
      atsign: settings.atsign,
      configAtsign: settings.configAtsign,
    )}';

/// The text saved in the state directory while [config] is in force on the
/// endpoint [settings] describe.
String encodeSavedConfig(ServicesConfig config, DaemonSettings settings) =>
    jsonEncode({'record': _recordOf(settings), 'config': config.toJson()});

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
  if (tree case {'record': final Object? record, 'config': final Object? config}
      when record == _recordOf(settings)) {
    return switch (ServicesConfig.read(config)) {
      Parsed(:final value) => value,
      Refused() => null,
    };
  }
  return null;
}
