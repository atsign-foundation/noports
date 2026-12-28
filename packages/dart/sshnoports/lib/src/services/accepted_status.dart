import 'dart:convert';

import 'daemon_settings.dart';

/// The text saved in the state directory once the status [status] of the
/// endpoint [settings] describe has been accepted; it holds [status] unchanged.
String encodeAcceptedStatus(String status, DaemonSettings settings) =>
    jsonEncode({
      'atsign': settings.atsign,
      'device': settings.device,
      'configAtsign': settings.configAtsign,
      'status': status,
    });

/// The status [text] holds, as [encodeAcceptedStatus] wrote it for the Atsign,
/// device and config Atsign [settings] name; null when it is not such text.
String? decodeAcceptedStatus(String? text, DaemonSettings settings) {
  final Object? tree = text == null ? null : _decode(text);
  if (tree is! Map ||
      tree['atsign'] != settings.atsign ||
      tree['device'] != settings.device ||
      tree['configAtsign'] != settings.configAtsign) {
    return null;
  }
  final Object? status = tree['status'];
  return status is String ? status : null;
}

/// Whether the statuses [a] and [b] say the same apart from their time `at`;
/// false when either is not a JSON object.
bool sameStatusButForTime(String a, String b) {
  final Object? first = _decode(a);
  final Object? second = _decode(b);
  if (first is! Map || second is! Map) return false;
  return _sameJson({...first}..remove('at'), {...second}..remove('at'));
}

Object? _decode(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
  }
}

bool _sameJson(Object? a, Object? b) => switch ((a, b)) {
      (final Map a, final Map b) => a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && _sameJson(a[k], b[k])),
      (final List a, final List b) => a.length == b.length &&
          Iterable<int>.generate(a.length).every((i) => _sameJson(a[i], b[i])),
      _ => a == b,
    };
