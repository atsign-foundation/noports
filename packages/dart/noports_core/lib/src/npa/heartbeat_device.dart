import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:noports_core/src/common/default_args.dart';

final RegExp _heartbeatDevice = RegExp(
  r'([^.:@]+)\.devices\.policy\.'
  '${DefaultArgs.namespace}'
  r'(?:@|$)',
  caseSensitive: false,
);

/// The device a daemon's heartbeat key names, folded: the label just before a
/// final `.devices.policy.sshnp`, which is followed by `@` or the end of
/// [key], as in `pump.devices.policy.sshnp` or
/// `report.pump.devices.policy.sshnp`; null when [key] has no such label.
String? heartbeatDeviceName(String key) =>
    _heartbeatDevice.firstMatch(key)?.group(1)?.toLowerCase();

/// Reports heartbeats whose payload names a device other than the one their
/// key names, once for each sender Atsign and device, for at most [limit]
/// such pairs.
class HeartbeatDeviceMismatches {
  /// Remembers at most [limit] sender Atsign and device pairs.
  HeartbeatDeviceMismatches({this.limit = defaultLimit});

  /// The most pairs remembered unless another limit is given.
  static const int defaultLimit = 1000;

  /// The most sender Atsign and device pairs reported.
  final int limit;

  final Set<(Atsign, String)> _reported = {};
  bool _limitReported = false;

  /// The line to log for a heartbeat from [from] whose key names [device] and
  /// whose payload names [claimed], or null when there is nothing new to
  /// report: the key names no device, the payload names none or the same one
  /// folded, the pair was reported before, or [limit] pairs have been and
  /// that was reported once already.
  String? report(String from, String? device, Object? claimed) {
    if (device == null || claimed == null) return null;
    final String named = '$claimed';
    if (named.isEmpty || named.toLowerCase() == device) return null;
    final (Atsign, String) pair = (from.toAtsign(), device);
    if (_reported.contains(pair)) return null;
    if (_reported.length >= limit) {
      if (_limitReported) return null;
      _limitReported = true;
      return 'Not reporting further heartbeats whose payload names another'
          ' device: $limit Atsign and device pairs are reported already';
    }
    _reported.add(pair);
    return 'A heartbeat from $from for device ${_quoted(device)} names device'
        ' ${_quoted(named)} in its payload; showing ${_quoted(device)}, as its'
        ' key names';
  }

  static final RegExp _unprintable = RegExp(r'[^\x20-\x7e]');

  /// [text] clipped to 40 characters, as a JSON string with everything
  /// outside printable ASCII escaped.
  static String _quoted(String text) {
    final String clipped = text.length > 40
        ? '${text.substring(0, 40)}...'
        : text;
    return jsonEncode(clipped).replaceAllMapped(
      _unprintable,
      (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
    );
  }
}
