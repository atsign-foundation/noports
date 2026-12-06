/// The devices a listing found, by name, with each one's device info and
/// whether it answered.
class SshnpDeviceList {
  /// The field of a device's info that says, in words of NoPorts' own, why
  /// its device info could not be read, when it could not.
  static const String unreadableField = 'unreadable';

  final Map<String, dynamic> info = {};
  final Set<String> activeDevices = {};

  SshnpDeviceList();

  void setActive(String device) {
    if (info.containsKey(device)) {
      activeDevices.add(device);
    }
  }

  Set<String> get inactiveDevices =>
      info.keys.toSet().difference(activeDevices);

  void add(SshnpDeviceList o) {
    info.addEntries(o.info.entries);
    activeDevices.addAll(o.activeDevices);
  }
}
