import 'dart:convert';

import 'package:sshnoports/src/services/clock.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';

/// The endpoint of the scenarios, as its settings file describes it.
const DaemonSettings endpoint1 = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'endpoint_1',
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
);

/// One systemd unit as the fake holds it.
class FakeUnit {
  String activeState = 'inactive';
  int restarts = 0;
  int execMainCode = 0;
  int execMainStatus = 0;
}

/// A [ServiceManager] over units in memory, logging each action to [events].
class FakeServiceManager implements ServiceManager {
  final List<String> events;
  final Map<String, FakeUnit> units = {};

  /// Units whose start or restart fails.
  final Set<String> failing = {};

  /// Awaited before each start, stop or restart, when set.
  Future<void> Function()? beforeAction;

  FakeServiceManager(this.events);

  /// The unit [name], created inactive when absent.
  FakeUnit unit(String name) => units.putIfAbsent(name, FakeUnit.new);

  /// Every start, stop and restart, in order.
  List<String> get actions => [
        for (final e in events)
          if (e.startsWith('start ') ||
              e.startsWith('stop ') ||
              e.startsWith('restart '))
            e,
      ];

  Future<void> _act(String verb, String name) async {
    await beforeAction?.call();
    events.add('$verb $name');
    if (verb != 'stop' && failing.contains(name)) {
      throw UnitActionException('$name failed to $verb');
    }
    unit(name).activeState = verb == 'stop' ? 'inactive' : 'active';
  }

  @override
  Future<void> start(String unit) => _act('start', unit);

  @override
  Future<void> stop(String unit) => _act('stop', unit);

  @override
  Future<void> restart(String unit) => _act('restart', unit);

  @override
  Future<void> resetFailed(String unit) async {
    events.add('reset-failed $unit');
    if (units[unit]?.activeState != 'active') units.remove(unit);
  }

  @override
  Future<UnitState> show(String name) async {
    final FakeUnit u = units[name] ?? FakeUnit();
    return UnitState(
      activeState: u.activeState,
      restarts: u.restarts,
      execMainCode: u.execMainCode,
      execMainStatus: u.execMainStatus,
    );
  }
}

/// A [RecordStore] in memory.
class FakeRecordStore implements RecordStore {
  /// What the next read of the configuration record gives.
  ConfigFetch fetch = const NoConfigRecord();

  /// How many times the configuration record was read.
  int reads = 0;

  /// The status texts written, in order.
  final List<String> written = [];

  /// Whether writing the status fails.
  bool failWrite = false;

  @override
  Future<ConfigFetch> readConfig(DaemonSettings settings) async {
    reads++;
    return fetch;
  }

  @override
  Future<void> writeStatus(DaemonSettings settings, String text) async {
    if (failWrite) throw StateError('the atServer refused the write');
    written.add(text);
  }

  @override
  Future<void> close() async {}
}

/// A [StateDir] in memory, logging each write to [events].
class FakeStateDir implements StateDir {
  final List<String> events;
  final Map<String, String> files = {};

  /// Whether some run holds the lock.
  bool held = false;

  /// How many times a run tried to take the lock.
  int lockAttempts = 0;

  FakeStateDir(this.events);

  @override
  Future<String?> read(String name) async => files[name];

  @override
  Future<void> write(String name, String text) async {
    events.add('write $name');
    files[name] = text;
  }

  @override
  Future<bool> tryLock() async {
    lockAttempts++;
    if (held) return false;
    held = true;
    return true;
  }

  @override
  Future<void> unlock() async => held = false;
}

/// A clock whose sleeps move its time on at once.
class FakeClock implements Clock {
  DateTime time = DateTime.utc(2026, 12, 9, 12);

  @override
  DateTime now() => time;

  @override
  Future<void> sleep(Duration duration) {
    time = time.add(duration);
    return Future<void>.delayed(Duration.zero);
  }
}

/// A tunnel of a configuration, as JSON, with the scenarios' defaults.
Map<String, Object?> tunnel(
  String name, {
  bool on = true,
  String to = '@hub',
  String device = 'hub',
  String remoteHost = 'localhost',
  int remotePort = 1883,
  int localPort = 11883,
  List<String> relays = const ['@relay'],
}) =>
    {
      'name': name,
      'on': on,
      'to': to,
      'device': device,
      'remoteHost': remoteHost,
      'remotePort': remotePort,
      'localPort': localPort,
      'relays': relays,
    };

/// A configuration's JSON text.
String configText({
  required int version,
  bool sshnpd = true,
  List<Map<String, Object?>> tunnels = const [],
  Map<String, Object?> extra = const {},
}) =>
    jsonEncode({
      'schema': 1,
      'version': version,
      'sshnpd': sshnpd,
      'tunnels': tunnels,
      ...extra,
    });

/// Version 4 of the scenarios' configuration: the daemon on and the tunnel
/// "mqtt".
String version4() => configText(version: 4, tunnels: [tunnel('mqtt')]);

/// An endpoint with fakes, and the reconciler over them.
class Endpoint {
  final List<String> events = [];
  late final FakeServiceManager services = FakeServiceManager(events);
  final FakeRecordStore records = FakeRecordStore();
  late final FakeStateDir state = FakeStateDir(events);
  final FakeClock clock = FakeClock();
  DaemonSettings Function() settings = () => endpoint1;

  /// A reconciler over this endpoint's fakes.
  Reconciler reconciler() => Reconciler(
        services: services,
        records: records,
        state: state,
        clock: clock,
        settings: settings,
      );

  /// Runs `atsc services apply` once, with [fileText] as `--file` gives it.
  Future<ApplyResult> apply({String? fileText}) =>
      reconciler().apply(fileText: fileText);

  /// Makes the endpoint run [text] from its atServer, then forgets the
  /// events that took.
  Future<void> running(String text) async {
    records.fetch = ConfigText(text);
    final ApplyResult result = await apply();
    if (result.exitCode != 0) throw StateError('${result.error}');
    events.clear();
  }

  /// The status the last run saved, as JSON.
  Map<String, Object?> get status =>
      jsonDecode(state.files[statusFile]!) as Map<String, Object?>;

  /// The status the last run saved, for tunnel [name].
  Map<String, Object?> tunnelStatus(String name) =>
      (status['tunnels'] as List).cast<Map<String, Object?>>().singleWhere(
            (t) => t['name'] == name,
          );

  /// The saved configuration in force, as JSON.
  Map<String, Object?> get applied =>
      jsonDecode(state.files[appliedFile]!) as Map<String, Object?>;
}
