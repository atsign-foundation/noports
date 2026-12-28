import 'dart:convert';

import 'daemon_settings.dart';

/// A status the atServer accepted, and when it did.
typedef AcceptedStatus = ({String status, DateTime acceptedAt});

/// The text saved in the state directory once the atServer has accepted the
/// status [status] of the endpoint [settings] describe at [acceptedAt]; it
/// holds [status] unchanged.
String encodeAcceptedStatus(
  String status,
  DaemonSettings settings, {
  required DateTime acceptedAt,
}) =>
    jsonEncode({
      'atsign': settings.atsign,
      'device': settings.device,
      'configAtsign': settings.configAtsign,
      'acceptedAt': acceptedAt.toUtc().toIso8601String(),
      'status': status,
    });

/// What [text] holds, as [encodeAcceptedStatus] wrote it for the Atsign, device
/// and config Atsign [settings] name; null when it is not such text.
AcceptedStatus? decodeAcceptedStatus(String? text, DaemonSettings settings) {
  final Object? tree = text == null ? null : _decode(text);
  if (tree is! Map ||
      tree['atsign'] != settings.atsign ||
      tree['device'] != settings.device ||
      tree['configAtsign'] != settings.configAtsign) {
    return null;
  }
  final Object? status = tree['status'];
  final Object? time = tree['acceptedAt'];
  final DateTime? acceptedAt = time is String ? DateTime.tryParse(time) : null;
  if (status is! String || acceptedAt == null) return null;
  return (status: status, acceptedAt: acceptedAt);
}

/// Whether the statuses [a] and [b] say the same apart from their time `at`;
/// false when either is not a JSON object.
bool sameStatusButForTime(String a, String b) {
  final Object? first = _decode(a);
  final Object? second = _decode(b);
  if (first is! Map || second is! Map) return false;
  return _sameJson({...first}..remove('at'), {...second}..remove('at'));
}

/// Whether the statuses [a] and [b] say the same apart from their time `at` and
/// how many restarts have been seen; false when either is not a JSON object.
bool sameStatusButForRestarts(String a, String b) {
  final Object? first = _decode(a);
  final Object? second = _decode(b);
  if (first is! Map || second is! Map) return false;
  return _sameJson(
    _withoutRestarts({...first}..remove('at')),
    _withoutRestarts({...second}..remove('at')),
  );
}

Object? _withoutRestarts(Object? json) => switch (json) {
      final Map map => {
          for (final MapEntry(:key, :value) in map.entries)
            if (key != 'restarts') key: _withoutRestarts(value),
        },
      final List list => [for (final Object? e in list) _withoutRestarts(e)],
      _ => json,
    };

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
