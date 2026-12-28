import 'dart:convert';

import 'package:noports_services/noports_services.dart' show isStatusId;

import 'daemon_settings.dart';

/// A status the atServer accepted, the id it holds, and when it was accepted.
typedef AcceptedStatus = ({String status, String id, DateTime acceptedAt});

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
/// and config Atsign [settings] name; null when it is not such text, or its
/// status has no id.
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
  return switch (_decode(status)) {
    {'id': final String id} when isStatusId(id) => (
        status: status,
        id: id,
        acceptedAt: acceptedAt,
      ),
    _ => null,
  };
}

/// Whether the statuses [a] and [b] say the same apart from their time `at` and
/// their `id`; false when either is not a JSON object.
bool sameStatusButForTime(String a, String b) {
  final Object? first = _decode(a);
  final Object? second = _decode(b);
  if (first is! Map || second is! Map) return false;
  return _sameJson(_unnamed(first), _unnamed(second));
}

/// Whether the statuses [a] and [b] say the same apart from their time `at`,
/// their `id` and how many restarts have been seen; false when either is not a
/// JSON object.
bool sameStatusButForRestarts(String a, String b) {
  final Object? first = _decode(a);
  final Object? second = _decode(b);
  if (first is! Map || second is! Map) return false;
  return _sameJson(
    _withoutRestarts(_unnamed(first)),
    _withoutRestarts(_unnamed(second)),
  );
}

/// The [status] without what differs each time it is written.
Map<Object?, Object?> _unnamed(Map<Object?, Object?> status) => {...status}
  ..remove('at')
  ..remove('id');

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
