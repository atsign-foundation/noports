import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/validation_utils.dart';

final RegExp _heartbeatKey = RegExp(
  '^(?:report\\.)?($sshnpDeviceNameRegex)\\.devices\\.policy'
  '\\.${DefaultArgs.namespace}\$',
);

/// The device a daemon's heartbeat key names, folded: `<device>` in
/// `<device>.devices.policy.sshnp` or `report.<device>.devices.policy.sshnp`,
/// once the key's recipient and owner are set aside; null when [key] is
/// neither or `<device>` is not a valid device name.
String? heartbeatDeviceName(String key) {
  var name = key.toLowerCase();
  name = name.substring(name.indexOf(':') + 1);
  final int at = name.lastIndexOf('@');
  if (at >= 0) name = name.substring(0, at);
  return _heartbeatKey.firstMatch(name)?.group(1);
}
