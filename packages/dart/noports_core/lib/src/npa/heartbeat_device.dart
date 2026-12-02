import 'package:noports_core/src/common/default_args.dart';

final RegExp _heartbeatDevice = RegExp(
  r'([^.:@]+)\.devices\.policy\.'
  '${DefaultArgs.namespace}'
  r'(?:@|$)',
  caseSensitive: false,
);

/// The device a daemon's heartbeat key names: the label just before
/// `.devices.policy.sshnp`, folded, as in `pump.devices.policy.sshnp` or
/// `report.pump.devices.policy.sshnp`, or null when [key] has none.
///
/// A device whose enrollment covers only its own keys cannot send a key with
/// another device's label, while it can put any name in the payload.
String? heartbeatDeviceName(String key) =>
    _heartbeatDevice.firstMatch(key)?.group(1)?.toLowerCase();
