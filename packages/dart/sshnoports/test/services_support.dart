import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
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

/// [endpoint1] with no config Atsign in its settings file.
const DaemonSettings noConfigAtsign = DaemonSettings(
  atsign: '@endpoint_1',
  device: 'endpoint_1',
  configAtsign: null,
  keysFile: '/home/np/.atsign/keys/@endpoint_1_key.atKeys',
  passPhrase: null,
  rootServer: 'root.atsign.org',
  allowLegacyEncryption: false,
  kems: ['ml-kem-1024', 'x-wing'],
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

  /// Units systemd cannot report on.
  final Set<String> unreadable = {};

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
  Future<UnitState> show(String name) async {
    if (unreadable.contains(name)) {
      throw UnitActionException('systemctl show $name: no answer');
    }
    final FakeUnit u = units[name] ?? FakeUnit();
    return UnitState(activeState: u.activeState, restarts: u.restarts);
  }
}

/// What at_client's `get` and `put` throw when the lookup under them throws
/// [lookup]: the exception its code stands for, with [lookup] as its original
/// error, rebuilt as a bare [AtClientException].
AtClientException thrownByClient(AtLookUpException lookup) =>
    AtExceptionManager.createException(
      AtExceptionUtils.get(lookup.errorCode, lookup.errorMessage)
        ..originalError = lookup,
    );

/// The lookup exception at_lookup throws for [failure] during a verb.
AtLookUpException lookupFailedWith(Exception failure) => AtLookUpException(
      AtLookUpExceptionUtil.getErrorCode(failure),
      failure.toString(),
      cause: failure,
    );

/// What at_client throws for a connection that dropped during a read.
AtClientException droppedConnection() =>
    thrownByClient(lookupFailedWith(ConnectionInvalidException('closed')));

/// What at_client throws for a read that timed out, as an
/// [AtTimeoutException] and as at_lookup's reply-less "Request timed out".
List<AtClientException> timedOutReads() => [
      thrownByClient(lookupFailedWith(AtTimeoutException('no reply'))),
      thrownByClient(AtLookUpException('AT0014', 'Request timed out')),
    ];

/// What at_client throws when the endpoint's atServer answers a lookup of a
/// record [configAtsign] shares with the error its connect to
/// [configAtsign]'s atServer failed with, holding no copy of the record.
AtClientException configAtsignUnreachable(String configAtsign) =>
    thrownByClient(AtLookUpException.errorReply(
      'AT0011',
      'Internal server exception : Connection failed to $configAtsign :'
          ' SocketException: Connection refused (OS Error: Connection'
          ' refused, errno = 111), address = vault.example, port = 6464',
    ));

AtClientException _answered(String code, String description) =>
    thrownByClient(AtLookUpException.errorReply(code, description));

/// What at_client throws when the endpoint's atServer answers a lookup with
/// at_server's text for a connection to [configAtsign]'s atServer that
/// failed for a transport reason, by what failed.
List<(String, AtClientException)> configAtsignTransportAnswers(
  String configAtsign,
) =>
    [
      ('connection refused', configAtsignUnreachable(configAtsign)),
      (
        'TLS handshake',
        _answered(
            'AT0011',
            'Internal server exception : Connection failed to $configAtsign :'
                ' HandshakeException: Handshake error in client (OS Error:'
                ' CERTIFICATE_VERIFY_FAILED: unable to get local issuer'
                ' certificate(handshake.cc:393))'),
      ),
      (
        'TLS',
        _answered(
            'AT0011',
            'Internal server exception : Connection failed to $configAtsign :'
                ' TlsException: Failure in SecureSocket (OS Error: '
                'WRONG_VERSION_NUMBER)'),
      ),
      (
        'timeout on connecting',
        _answered(
            'AT0011',
            'Internal server exception : Connection failed to $configAtsign :'
                ' TimeoutException after 0:00:30.000000: Future not'
                ' completed'),
      ),
      (
        'connection closed',
        _answered(
            'AT0011',
            'Internal server exception : Connection to remote secondary'
                ' $configAtsign at vault.example:6464 was closed before a'
                ' response was received'),
      ),
      (
        'no response',
        _answered(
            'AT0023',
            'Timeout waiting for response : No response after 30000 millis'
                ' from remote secondary $configAtsign at vault.example:6464'),
      ),
      (
        'nothing received',
        _answered(
            'AT0023',
            'Timeout waiting for response : Nothing received for 10000 millis'
                ' from remote secondary $configAtsign at vault.example:6464'),
      ),
    ];

/// What at_client throws when the endpoint's atServer answers a lookup with
/// at_server's text naming [configAtsign]'s atServer for anything but a
/// transport failure, by what failed.
List<(String, AtClientException)> configAtsignOtherAnswers(
  String configAtsign,
) =>
    [
      (
        'no atServer in the atDirectory',
        _answered(
            'AT0011',
            'Internal server exception : Connection failed to $configAtsign :'
                ' Exception: No entry in atDirectory for $configAtsign'),
      ),
      (
        'handshake refused',
        _answered(
            'AT0011',
            'Internal server exception : Connection failed to $configAtsign :'
                ' Exception: Exception: pol challenge names @other but we'
                ' dialed $configAtsign; refusing to sign'),
      ),
      (
        'no answer to from',
        _answered(
            'AT0011',
            'Internal server exception : Connection failed to $configAtsign :'
                ' Exception: Exception: No response received for'
                ' From:$configAtsign command'),
      ),
      (
        'error response',
        _answered(
            'AT0011',
            'Internal server exception : Request to remote secondary'
                ' $configAtsign at vault.example:6464 received error response'
                " 'SocketException in a reply with no code'"),
      ),
      (
        'unexpected response',
        _answered(
            'AT0011',
            "Internal server exception : Unexpected response 'garbage' from"
                ' remote secondary $configAtsign at vault.example:6464'),
      ),
    ];

/// What at_client throws for an atServer's AT0009 reply.
AtClientException refusedByAtServer() => thrownByClient(
      AtLookUpException.errorReply('AT0009', 'not authorised for this key'),
    );

/// Runs [body] with every timer of [defaultRecordTimeout] firing at once, as
/// though that long had passed with no answer.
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

  /// The config Atsign of each read of the configuration record, in order.
  final List<String> readFrom = [];

  /// The status texts written, in order.
  final List<String> written = [];

  /// The config Atsign each status text was shared with, in order.
  final List<String> sharedWith = [];

  /// Whether writing the status fails.
  bool failWrite = false;

  /// Thrown by the next read of the configuration record, when set.
  Object? failWith;

  @override
  Future<ConfigFetch> readConfig(
    DaemonSettings settings,
    String configAtsign,
  ) async {
    reads++;
    readFrom.add(configAtsign);
    if (failWith case final Object e) throw e;
    return fetch;
  }

  @override
  Future<void> writeStatus(
    DaemonSettings settings,
    String configAtsign,
    String text,
  ) async {
    if (failWrite) {
      throw const StatusNotWritten('refused', unreachable: false);
    }
    written.add(text);
    sharedWith.add(configAtsign);
  }

  /// Called when the store is closed, when set.
  void Function()? onClose;

  @override
  Future<void> close() async => onClose?.call();
}

/// An [AtClient] holding the records of one atServer by the text of their
/// keys: it answers `get` from [stored], and keeps what `put` writes.
class StoredRecordsClient extends Fake implements AtClient {
  /// The records the atServer holds, by key.
  final Map<String, String> stored = {};

  /// Every key asked for, in order.
  final List<String> asked = [];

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

  @override
  Future<void> write(String name, String text) async {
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
        packageVersion: testPackageVersion,
        installedAt: () => installedAt,
      );

  /// Runs `atsc services apply` once, with [file] as `--file` gives it, and
  /// throws unless every status it wrote passes the record's own checks.
  Future<ApplyResult> apply({ConfigFile? file}) async {
    final ApplyResult result = await reconciler().apply(file: file);
    for (final String? text in [
      state.files[statusFile],
      if (records.written.isNotEmpty) records.written.last,
    ]) {
      if (text == null) continue;
      if (ServicesStatus.parse(text) case Refused(:final problems)) {
        throw StateError('the status written fails its checks: $problems');
      }
    }
    return result;
  }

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

  /// The version and source of the configuration the last run saved as
  /// running, or null when none was.
  Map<String, Object?>? get inForce => switch (status['running']) {
        final Map<String, Object?> running => {
            'version': running['version'],
            'from': running['from'],
          },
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

  /// The config Atsign the settings file names; none when null.
  final String? configAtsign;

  DiskEndpoint({String? passPhrase, this.configAtsign = '@vault'}) {
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory(state).createSync();
    writeSettings(passPhrase);
  }

  String get state => path.join(dir.path, 'state');

  /// Where this endpoint's install note is, when the package wrote one.
  late String installNote = path.join(dir.path, 'installed');

  /// Writes the settings file, with [passPhrase] when given, and
  /// [configAtsign].
  void writeSettings(String? passPhrase) =>
      File(path.join(dir.path, 'sshnpd.yaml')).writeAsStringSync(
        'atsign:\n  atsign: "@endpoint_1"\n  keys: /k/e.atKeys\n'
        '${passPhrase == null ? '' : '  passphrase: "$passPhrase"\n'}'
        'device:\n  name: endpoint_1\n'
        '${configAtsign == null ? '' : 'services:\n'
            '  config-atsign: "$configAtsign"\n'}',
      );

  /// Writes [text] to the file [name] beside the state directory.
  String write(String name, String text) {
    final String file = path.join(dir.path, name);
    File(file).writeAsStringSync(text);
    return file;
  }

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
  /// root, or null when it cannot tell, and [records] makes the store the
  /// run reads and writes with, instead of this endpoint's fake.
  ServicesHost host({
    bool? Function() root = notRoot,
    RecordStore Function(String storagePath)? records,
  }) =>
      ServicesHost(
        settingsPath: path.join(dir.path, 'sshnpd.yaml'),
        stateDir: state,
        services: SystemctlServiceManager(run: (exe, args) async {
          systemctl.add(args);
          return ProcessResult(
            0,
            0,
            args.first == 'show'
                ? 'ActiveState=${active ? 'active' : 'inactive'}\n'
                    'NRestarts=0\n'
                : '',
            '',
          );
        }),
        records: records ?? (_) => this.records,
        npt: (args) async => nptRuns.add(args),
        root: root,
        installedAt: () => readInstallTime(installNote),
        out: out,
        err: err,
      );
}

/// A root check that says the process is not root.
bool? notRoot() => false;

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
