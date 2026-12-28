import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_client/src/client/pq_client_bootstrap.dart'
    show PqClientBootstrap;
import 'package:at_lookup/at_lookup.dart'
    show AtLookUpException, AtLookUpExceptionUtil;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart' show LogRecord;
import 'package:mocktail/mocktail.dart' show Fake;
import 'package:noports_services/noports_services.dart';
import 'package:path/path.dart' as path;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/services/clock.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/install_note.dart';
import 'package:sshnoports/src/services/reconciler.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:test/test.dart';

/// The endpoint of the scenarios, as its settings file describes it.
const DaemonSettings endpoint1 = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'endpoint_1',
  configAtsign: '@vault',
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
);

/// [endpoint1] with its runs set to stay.
const DaemonSettings staying1 = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'endpoint_1',
  configAtsign: '@vault',
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
  stay: true,
);

/// The package version the fakes report, one no release has.
const String testPackageVersion = '9.8.7-test.1+build.5';

/// The install time the fakes report until a test changes it.
final DateTime testInstalledAt = DateTime.utc(2026, 12, 9, 11, 30);

/// One systemd unit as the fake holds it.
class FakeUnit {
  String activeState = 'inactive';
  int restarts = 0;
}

/// A [ServiceManager] over units in memory, logging each action to [events].
class FakeServiceManager implements ServiceManager {
  final List<String> events;
  final Map<String, FakeUnit> units = {};

  /// Units whose start or restart fails.
  final Set<String> failing = {};

  /// Units whose stop fails.
  final Set<String> failingStop = {};

  /// Units whose failed state may not be cleared.
  final Set<String> refusedReset = {};

  /// Whether a unit that has failed stays so when it is stopped, as systemd
  /// has it, until its failed state is cleared.
  bool stopLeavesFailed = false;

  /// Units systemd cannot report on.
  final Set<String> unreadable = {};

  /// Called before each look at the units, when set.
  void Function()? onShow;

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
    if ((verb == 'stop' ? failingStop : failing).contains(name)) {
      throw UnitActionException('$name failed to $verb');
    }
    final FakeUnit acted = unit(name);
    if (verb == 'stop' && acted.activeState == 'failed' && stopLeavesFailed) {
      return;
    }
    acted.activeState = verb == 'stop' ? 'inactive' : 'active';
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
    if (refusedReset.contains(unit)) {
      throw UnitActionException('systemctl reset-failed $unit: $notPermitted');
    }
    if (units[unit]?.activeState != 'active') units.remove(unit);
  }

  @override
  Future<List<String>> tunnelsLoaded() async => [
        for (final String name in units.keys)
          if (RegExp(r'^npt@(.+)\.service$').firstMatch(name) case final m?)
            m.group(1)!,
      ];

  @override
  Future<Map<String, UnitState>> show(Set<String> names) async {
    onShow?.call();
    return {
      for (final String name in names.difference(unreadable))
        name: UnitState(
          activeState: units[name]?.activeState ?? 'inactive',
          restarts: units[name]?.restarts ?? 0,
        ),
    };
  }
}

/// The id in the status [text].
String idOf(String text) => (jsonDecode(text) as Map)['id'] as String;

/// Matches a well-formed status id.
final Matcher aStatusId =
    predicate((id) => id is String && isStatusId(id), 'a status id');

/// What `systemctl` prints for `show` with [args], every unit being
/// [activeState] and never restarted.
String shownUnits(List<String> args, {String activeState = 'inactive'}) => [
      for (final String unit in args.skip(2))
        'Names=$unit\nActiveState=$activeState\nNRestarts=0\n',
    ].join('\n');

/// What at_client's `get` and `put` throw when the lookup under them throws
/// [lookup]: the exception its code stands for, with [lookup] as its original
/// error, rebuilt as a bare [AtClientException].
AtClientException thrownByClient(AtLookUpException lookup) =>
    AtExceptionManager.createException(
      AtExceptionUtils.get(lookup.errorCode, lookup.errorMessage)
        ..originalError = lookup,
    );

/// What at_client throws for an atServer's AT0009 reply.
AtClientException refusedByAtServer() => thrownByClient(
      AtLookUpException.errorReply('AT0009', 'not authorised for this key'),
    );

/// What at_client throws for a connection that dropped, a request that timed
/// out, and an atServer's reply that it failed or refused.
List<AtClientException> failuresAsThrown() => [
      thrownByClient(AtLookUpException(
        AtLookUpExceptionUtil.getErrorCode(
            ConnectionInvalidException('connection closed')),
        'connection closed',
      )),
      thrownByClient(AtLookUpException('AT0014', 'Request timed out')),
      thrownByClient(
          AtLookUpException.errorReply('AT0011', 'Internal server exception')),
      refusedByAtServer(),
    ];

/// Runs [body] with every timer of [defaultRecordTimeout], which
/// [defaultStartUpWait] equals, firing at once, as though that long had passed
/// with no answer.
Future<T> withRecordTimeoutsElapsed<T>(Future<T> Function() body) => runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) =>
            parent.createTimer(
          zone,
          duration == defaultRecordTimeout ? Duration.zero : duration,
          callback,
        ),
      ),
    );

/// A logging handler that keeps the messages it is given.
class JournalHandler implements LoggingHandler {
  /// The messages, in order.
  final List<String> messages = [];

  @override
  void call(LogRecord record) => messages.add(record.message);
}

/// Makes [handler] the destination of every logger made from now on, until
/// the test ends.
void journalTo(JournalHandler handler) {
  final LoggingHandler before = AtSignLogger.defaultLoggingHandler;
  AtSignLogger.defaultLoggingHandler = handler;
  addTearDown(() => AtSignLogger.defaultLoggingHandler = before);
}

/// A [RecordStore] in memory.
class FakeRecordStore implements RecordStore {
  /// What the next read of the configuration record gives.
  ConfigFetch fetch = const NoConfigRecord();

  /// How many times the configuration record was read.
  int reads = 0;

  /// How many of those reads were to be fresh.
  int freshReads = 0;

  /// The config Atsign of each read of the configuration record, in order.
  final List<String> readFrom = [];

  /// The status texts written, in order.
  final List<String> written = [];

  /// The config Atsign each status text was shared with, in order.
  final List<String> sharedWith = [];

  /// Whether writing the status fails.
  bool failWrite = false;

  /// Whether a status is stored and the write then answers that no answer came.
  bool loseAnswer = false;

  /// Awaited before a status write or a heartbeat answers, when set.
  Future<void> Function()? beforeWriteAnswers, beforeHeartbeatAnswers;

  /// Called as a status is written, when set.
  void Function()? onWrite;

  /// Thrown by the next read of the configuration record, when set.
  Object? failWith;

  /// Called as the configuration record is read, when set.
  void Function()? onRead;

  @override
  Future<ConfigFetch> readConfig(
    DaemonSettings settings, {
    bool fresh = false,
  }) async {
    reads++;
    if (fresh) freshReads++;
    onRead?.call();
    readFrom.add(settings.configAtsign);
    if (failWith case final Object e) throw e;
    return fetch;
  }

  @override
  Future<String?> writeStatus(DaemonSettings settings, String text) async {
    calls.add('write');
    onWrite?.call();
    await beforeWriteAnswers?.call();
    if (failWrite) return 'refused';
    written.add(text);
    sharedWith.add(settings.configAtsign);
    return loseAnswer ? 'no answer came' : null;
  }

  /// The status id of each heartbeat asked for, in order.
  final List<String?> heartbeats = [];

  /// The config Atsign each heartbeat was for, in order.
  final List<String> heartbeatsTo = [];

  /// Called as a heartbeat is sent, when set.
  void Function()? onHeartbeat;

  /// Forgets every read, write and heartbeat so far.
  void forget() {
    reads = 0;
    freshReads = 0;
    for (final List<Object?> list in [
      readFrom,
      written,
      sharedWith,
      heartbeats,
      heartbeatsTo,
      calls,
    ]) {
      list.clear();
    }
  }

  /// Why each heartbeat is not sent, when set.
  String? heartbeatFails;

  /// `write` and `heartbeat`, for each status write and heartbeat asked for,
  /// in order.
  final List<String> calls = [];

  @override
  Future<String?> sendHeartbeat(
    DaemonSettings settings,
    String? statusId,
  ) async {
    calls.add('heartbeat');
    onHeartbeat?.call();
    await beforeHeartbeatAnswers?.call();
    heartbeats.add(statusId);
    heartbeatsTo.add(settings.configAtsign);
    return heartbeatFails;
  }

  /// How many times a run asked to watch the configuration record.
  int watches = 0;

  /// Why the configuration record is not watched, when set.
  String? watchFails;

  void Function()? _onChange;

  /// Tells the run watching the configuration record that it was written, if
  /// one is.
  void configWritten() => _onChange?.call();

  @override
  Future<String?> watchConfig(
    DaemonSettings settings,
    void Function() onChange,
  ) async {
    watches++;
    if (watchFails == null) _onChange = onChange;
    return watchFails;
  }

  /// How many times the store was closed.
  int closes = 0;

  /// Called when the store is closed, when set.
  void Function()? onClose;

  @override
  Future<void> close() async {
    closes++;
    _onChange = null;
    onClose?.call();
  }
}

/// A client's post-quantum start-up, which completes when the future
/// [_complete] gives does.
class FakeStartUp extends Fake implements PqClientBootstrap {
  final Future<void> Function() _complete;

  FakeStartUp(this._complete);

  /// A start-up that never completes.
  FakeStartUp.never() : this(() => Completer<void>().future);

  @override
  Future<void> get startupComplete => _complete();
}

/// What one call of a client's `send` was given.
typedef Sent = ({
  Atsign to,
  String idAndNamespace,
  String body,
  bool shouldEncrypt,
  bool ephemeral,
  Duration expiration,
  bool cacheAtRecipient,
  DateTime? recipientCacheExpiration,
  String? cryptoProviderId,
  String? sealToNamespace,
});

/// A client's notification service, which keeps what `send` is asked to send
/// and gives a subscriber the notifications a test says arrive.
class FakeNotifications extends Fake implements NotificationService {
  /// The regex and decryption of each `subscribe`, in order.
  final List<({String? regex, bool shouldDecrypt})> subscribed = [];

  /// Thrown by every `subscribe`, when set.
  Object? subscribeFails;

  /// Called when a subscriber cancels, when set.
  void Function()? onCancel;

  final List<StreamController<AtNotification>> _subscribers = [];

  @override
  Stream<AtNotification> subscribe({
    String? regex,
    bool shouldDecrypt = false,
  }) {
    if (subscribeFails case final Object e) throw e;
    subscribed.add((regex: regex, shouldDecrypt: shouldDecrypt));
    final StreamController<AtNotification> subscriber =
        StreamController<AtNotification>(
      sync: true,
      onCancel: () => onCancel?.call(),
    );
    _subscribers.add(subscriber);
    return subscriber.stream;
  }

  /// Gives every subscriber the notification of [key] from [from], whatever
  /// regex it asked for.
  void arrives(String key, {String from = '@vault'}) {
    for (final StreamController<AtNotification> subscriber in _subscribers) {
      subscriber.add(AtNotification(
        'id-$key-$from',
        key,
        from,
        '@endpoint_1',
        0,
        'MessageType.key',
        true,
        value: 'sealed',
        operation: 'update',
      ));
    }
  }

  /// Every `send`, in order, whether or not it was sent.
  final List<Sent> sent = [];

  /// Thrown by every `send`, when set.
  Object? sendFails;

  /// Whether every `send` waits for an answer that never comes.
  bool sendHangs = false;

  @override
  Future<String> send({
    required Atsign to,
    required String idAndNamespace,
    String body = '',
    bool shouldEncrypt = true,
    String? cryptoProviderId,
    String? sealToNamespace,
    Duration expiration = NotificationService.defaultExpiration,
    bool cacheAtRecipient = false,
    DateTime? recipientCacheExpiration,
    bool ephemeral = false,
  }) async {
    sent.add((
      to: to,
      idAndNamespace: idAndNamespace,
      body: body,
      shouldEncrypt: shouldEncrypt,
      ephemeral: ephemeral,
      expiration: expiration,
      cacheAtRecipient: cacheAtRecipient,
      recipientCacheExpiration: recipientCacheExpiration,
      cryptoProviderId: cryptoProviderId,
      sealToNamespace: sealToNamespace,
    ));
    if (sendHangs) return Completer<String>().future;
    if (sendFails case final Object e) throw e;
    return 'notification-${sent.length}';
  }
}

/// An [AtClient] holding the records of one atServer by the text of their
/// keys: it answers `get` from [stored], and keeps what `put` writes.
class StoredRecordsClient extends Fake implements AtClientImpl {
  /// The client's post-quantum start-up, or null for none.
  @override
  PqClientBootstrap? pqBootstrap;

  /// What the client sends its notifications with.
  @override
  final FakeNotifications notificationService = FakeNotifications();

  /// The records the atServer holds, by key.
  final Map<String, String> stored = {};

  /// Every key asked for, in order.
  final List<String> asked = [];

  /// Whether each `get` was asked to bypass the atServer's cache, in order.
  final List<bool> bypassed = [];

  /// Thrown by every `get`, when set.
  Object? getFails;

  /// Thrown by every `put`, when set.
  Object? putFails;

  /// Whether every `get` waits for an answer that never comes.
  bool getHangs = false;

  /// Whether every `put` waits for an answer that never comes.
  bool putHangs = false;

  /// Every key a `put` was asked to write, in order, whether or not it was
  /// written.
  final List<String> putAsked = [];

  /// The options each key was last put with, by key.
  final Map<String, PutRequestOptions?> putOptions = {};

  /// What happened to the client that a test chose to log, with `stop`
  /// added when the client is stopped.
  final List<String> events = [];

  @override
  Future<AtValue> get(AtKey key, {GetRequestOptions? getRequestOptions}) async {
    asked.add(key.toString());
    bypassed.add(getRequestOptions?.bypassCache ?? false);
    if (getHangs) return Completer<AtValue>().future;
    if (getFails case final Object e) throw e;
    final String? text = stored[key.toString()];
    if (text == null) throw AtKeyNotFoundException('no such key');
    return AtValue()..value = text;
  }

  @override
  Future<bool> put(
    AtKey key,
    dynamic value, {
    PutRequestOptions? putRequestOptions,
  }) async {
    putAsked.add(key.toString());
    if (putHangs) return Completer<bool>().future;
    if (putFails case final Object e) throw e;
    putOptions[key.toString()] = putRequestOptions;
    stored[key.toString()] = '$value';
    return true;
  }

  @override
  Future<void> stop() async => events.add('stop');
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

  /// Called before the named file is written, when set.
  void Function(String name)? onWrite;

  @override
  Future<void> write(String name, String text) async {
    onWrite?.call(name);
    events.add('write $name');
    files[name] = text;
  }

  @override
  Future<void> delete(String name) async => files.remove(name);

  @override
  Future<List<String>> names() async => files.keys.toList();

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
  /// The time of day, which a test may set without changing [elapsed].
  DateTime time = DateTime.utc(2026, 12, 9, 12);

  @override
  Duration elapsed = Duration.zero;

  /// Every sleep asked for, in order.
  final List<Duration> sleeps = [];

  /// Called during each sleep, when set.
  void Function()? onSleep;

  @override
  DateTime now() => time;

  @override
  Future<void> sleep(Duration duration) {
    sleeps.add(duration);
    onSleep?.call();
    time = time.add(duration);
    elapsed += duration;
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

  /// What the settings file holds.
  String settingsBytes = '';

  /// When the package was installed, as the next run finds it.
  DateTime? installedAt = testInstalledAt;

  /// The store the reconciler reads and writes records with, instead of
  /// [records], when set.
  RecordStore? store;

  /// A reconciler over this endpoint's fakes.
  Reconciler reconciler() => Reconciler(
        services: services,
        records: store ?? records,
        state: state,
        clock: clock,
        settings: settings,
        settingsBytes: () => settingsBytes,
        packageVersion: testPackageVersion,
        installedAt: () => installedAt,
        stopAsked: () {
          stopsWatched++;
          return _stop.future;
        },
      );

  final Completer<void> _stop = Completer<void>();

  /// How many runs asked to be told when to stop.
  int stopsWatched = 0;

  /// Asks the run to stop, as SIGTERM does.
  void askToStop() => _stop.complete();

  /// Runs `atsc services apply` once, and throws unless every status it wrote
  /// passes the record's own checks.
  Future<String?> apply() async {
    final String? error = await reconciler().apply();
    for (final String? text in [
      state.files[statusFile],
      if (records.written.isNotEmpty) records.written.last,
    ]) {
      if (text == null) continue;
      if (ServicesStatus.parse(text) case Refused(:final problems)) {
        throw StateError('the status written fails its checks: $problems');
      }
    }
    return error;
  }

  /// The time by [clock] since the endpoint was made, or since [stayingOn].
  Duration get elapsed => clock.elapsed - _madeAt;
  Duration _madeAt = Duration.zero;

  /// Does each of [happenings] in the first sleep of a run that starts when
  /// [elapsed] has reached its key.
  void during(Map<Duration, void Function()> happenings) {
    final Map<Duration, void Function()> left = {...happenings};
    clock.onSleep = () {
      final Duration now = elapsed;
      for (final Duration at in left.keys.toList()) {
        if (now >= at) left.remove(at)!();
      }
    };
  }

  /// Makes the endpoint run [text] from its atServer, then forgets the
  /// events that took.
  Future<void> running(String text) async {
    records.fetch = ConfigText(text);
    if (await apply() case final String error) throw StateError(error);
    events.clear();
  }

  /// Makes the endpoint run [text] from its atServer, then sets its runs to
  /// stay and forgets what that took and the time it took.
  Future<void> stayingOn(String text) async {
    settings = () => endpoint1;
    await running(text);
    settings = () => staying1;
    records.forget();
    clock.sleeps.clear();
    _madeAt = clock.elapsed;
  }

  /// The status the last run saved, as JSON.
  Map<String, Object?> get status =>
      jsonDecode(state.files[statusFile]!) as Map<String, Object?>;

  /// The version of the configuration the last run saved as running, or null
  /// when none was.
  Object? get inForce => switch (status['running']) {
        final Map<String, Object?> running => running['version'],
        _ => null,
      };

  /// The status the last run saved, for the daemon.
  Map<String, Object?> get daemonStatus =>
      (status['running'] as Map)['sshnpd'] as Map<String, Object?>;

  /// The status the last run saved, for tunnel [name].
  Map<String, Object?> tunnelStatus(String name) =>
      ((status['running'] as Map)['tunnels'] as List)
          .cast<Map<String, Object?>>()
          .singleWhere((t) => t['name'] == name);

  /// The saved configuration in force, as JSON.
  Map<String, Object?> get applied =>
      jsonDecode(state.files[appliedFile]!) as Map<String, Object?>;
}

/// The passphrase the settings file of a [DiskEndpoint] is given.
const String testPassPhrase = 'a pass phrase';

/// An endpoint on disk, driven through `atsc services` as systemd drives it,
/// with systemd and the atServer faked.
class DiskEndpoint {
  final Directory dir = Directory.systemTemp.createTempSync('services_disk');
  final StringBuffer out = StringBuffer();
  final StringBuffer err = StringBuffer();
  final FakeRecordStore records = FakeRecordStore();

  /// Each systemctl call, as its arguments.
  final List<List<String>> systemctl = [];

  /// The arguments of each run of npt.
  final List<List<String>> nptRuns = [];

  /// What systemctl says every unit is: active, or else inactive.
  bool active = false;

  DiskEndpoint({String? passPhrase}) {
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory(state).createSync();
    writeSettings(passPhrase);
  }

  String get state => path.join(dir.path, 'state');

  /// Where this endpoint's install note is, when the package wrote one.
  late String installNote = path.join(dir.path, 'installed');

  /// The settings file.
  String get settings => path.join(dir.path, 'sshnpd.yaml');

  /// Writes the settings file, with [passPhrase] when given, and
  /// [configAtsign], or none when it is null; [stay] says that a run stays.
  void writeSettings(
    String? passPhrase, {
    String? configAtsign = '@vault',
    bool stay = false,
  }) =>
      File(settings).writeAsStringSync(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        '${passPhrase == null ? '' : '  passphrase: "$passPhrase"\n'}'
        'device:\n  name: endpoint_1\n'
        '${configAtsign == null ? '' : 'services:\n'
            '  config-atsign: "$configAtsign"\n'}'
        '${stay ? '  stay: true\n' : ''}',
      );

  /// The text of every file under the state directory, by relative path.
  Map<String, String> get keptFiles => {
        for (final FileSystemEntity e
            in Directory(state).listSync(recursive: true))
          if (e is File)
            path.relative(e.path, from: state): e.readAsStringSync(),
      };

  /// The systemctl calls that start, stop or restart a unit.
  List<List<String>> get changes => [
        for (final List<String> call in systemctl)
          if (const {'start', 'stop', 'restart'}.contains(call.first)) call,
      ];

  /// The host for one run of `atsc services`; [root] says whether it runs as
  /// root, or null when it cannot tell, [records] makes the store the run
  /// reads and writes with, instead of this endpoint's fake, [clock] is the
  /// run's clock, and [stopAsked] says when it is asked to stop.
  ServicesHost host({
    bool? Function() root = notRoot,
    RecordStore Function(String storagePath)? records,
    FakeClock? clock,
    Future<void> Function() stopAsked = neverAsked,
  }) =>
      ServicesHost(
        settingsPath: settings,
        stateDir: state,
        clock: clock ?? FakeClock(),
        services: SystemctlServiceManager(run: (exe, args) async {
          systemctl.add(args);
          return ProcessResult(
            0,
            0,
            args.first == 'show'
                ? shownUnits(args, activeState: active ? 'active' : 'inactive')
                : '',
            '',
          );
        }),
        records: records ?? (_) => this.records,
        npt: (args) async => nptRuns.add(args),
        root: root,
        installedAt: () => readInstallTime(installNote),
        stopAsked: stopAsked,
        out: out,
        err: err,
      );
}

/// A root check that says the process is not root.
bool? notRoot() => false;

/// Never completes, as when nobody asks a run to stop.
Future<void> neverAsked() => Completer<void>().future;

/// The package formats that run the maintainer scripts.
enum PackageFormat { deb, rpm }

/// What a package manager does to an installed package.
enum PackageChange { install, upgrade, reinstall, remove }

/// The maintainer scripts [format] runs for [change], in the order it runs
/// them, each with the arguments it gives: deb runs the old package's prerm
/// before the new postinst, and rpm runs the new postinstall before the old
/// package's preremove.
List<(String, List<String>)> maintainerSteps(
  PackageFormat format,
  PackageChange change,
) =>
    switch ((format, change)) {
      (PackageFormat.deb, PackageChange.install) => [
          ('postinstall.sh', ['configure']),
        ],
      (PackageFormat.deb, PackageChange.upgrade || PackageChange.reinstall) => [
          ('preremove.sh', ['upgrade', '6.0.0']),
          ('postinstall.sh', ['configure', '6.0.0']),
        ],
      (PackageFormat.deb, PackageChange.remove) => [
          ('preremove.sh', ['remove']),
        ],
      (PackageFormat.rpm, PackageChange.install) => [
          ('postinstall.sh', ['1']),
        ],
      (PackageFormat.rpm, PackageChange.upgrade || PackageChange.reinstall) => [
          ('postinstall.sh', ['2']),
          ('preremove.sh', ['1']),
        ],
      (PackageFormat.rpm, PackageChange.remove) => [
          ('preremove.sh', ['0']),
        ],
    };

/// The directory the package's scripts are shipped from.
final String packageScripts =
    path.absolute(path.join('bundles', 'shell', 'systemd.nfpm'));

/// A scratch root in which the package's own lines that keep the install
/// note run, as root's package manager runs them, with a `date` that says
/// what the test tells it.
class PackageRoot {
  final Directory dir = Directory.systemTemp.createTempSync('package_root');

  /// Creates the root with `/var/lib/noports` in it. With [realDate] the real
  /// `date` is used.
  PackageRoot({this.realDate = false}) {
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory(path.dirname(note)).createSync(recursive: true);
    Directory(path.join(dir.path, 'bin')).createSync();
    File(path.join(dir.path, 'bin', 'date'))
      ..writeAsStringSync(
        '#!/bin/sh\n'
        '[ "\$*" = "-u +%Y-%m-%dT%H:%M:%SZ" ] || '
        '{ echo "date: unexpected arguments: \$*" >&2; exit 2; }\n'
        'cat "${path.join(dir.path, 'now')}"\n',
      )
      ..createSync();
    Process.runSync('chmod', ['755', path.join(dir.path, 'bin', 'date')]);
  }

  /// Whether the real `date` is used.
  final bool realDate;

  /// The install note under this root, at the path atsc reads.
  String get note => '${dir.path}$defaultInstallNotePath';

  /// Sets what `date -u +%Y-%m-%dT%H:%M:%SZ` prints; null makes it fail.
  set now(String? time) {
    final File file = File(path.join(dir.path, 'now'));
    if (time == null) {
      if (file.existsSync()) file.deleteSync();
    } else {
      file.writeAsStringSync('$time\n');
    }
  }

  /// The statement in [script] that runs the install note's script, as
  /// shipped, with the package's directory for its files.
  String shippedLine(String script) {
    final List<String> lines =
        File(path.join(packageScripts, script)).readAsLinesSync();
    final int first =
        lines.indexWhere((String l) => l.contains('install-note.sh'));
    expect(first, isNonNegative, reason: script);
    expect(
      lines.where((String l) => l.contains('install-note.sh')),
      hasLength(1),
      reason: script,
    );
    final List<String> statement = [lines[first]];
    while (statement.last.trimRight().endsWith('||')) {
      statement.add(lines[first + statement.length]);
    }
    return statement.join('\n').replaceAll('/usr/lib/noports', packageScripts);
  }

  /// Runs the shipped line of [script] as the package manager does with
  /// [args], optionally after [umask].
  ProcessResult run(String script, List<String> args, {String? umask}) =>
      Process.runSync(
        'sh',
        [
          '-c',
          '${umask == null ? '' : 'umask $umask; '}${shippedLine(script)}',
          'sh',
          ...args,
        ],
        environment: {
          'NOPORTS_ROOT': dir.path,
          if (!realDate)
            'PATH': '${path.join(dir.path, 'bin')}:'
                '${Platform.environment['PATH']}',
        },
      );

  /// Sets the clock to [at], then runs what [format] runs for [change]; every
  /// script must succeed.
  void change(PackageFormat format, PackageChange change, {String? at}) {
    if (at != null) now = at;
    for (final (String script, List<String> args)
        in maintainerSteps(format, change)) {
      final ProcessResult result = run(script, args);
      expect(
        result.exitCode,
        0,
        reason: '$format $change $script $args: ${result.stdout}'
            '${result.stderr}',
      );
    }
  }

  /// The text of the install note, or null when there is none.
  String? get noteText =>
      File(note).existsSync() ? File(note).readAsStringSync() : null;
}
