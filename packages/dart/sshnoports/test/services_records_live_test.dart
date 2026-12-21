@Timeout(Duration(minutes: 15))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart' show LogRecord;
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:test/test.dart';

/// Runs only against a virtual environment named by `NOPORTS_VE_ROOT`, which
/// `tests/tools/ve/run_services_records_live.sh` starts and names.
final Map<String, String> _env = Platform.environment;
final String? _root = _env['NOPORTS_VE_ROOT'];
final String? _skip = _root == null
    ? 'needs a virtual environment: run'
        ' tests/tools/ve/run_services_records_live.sh'
    : null;

const String _veHost = 'vip.ve.atsign.zone';

const List<String> _kems = PostQuantumOptions.defaultKems;

void live(String line) => print('LIVE | $line');

String _one(Object? o) => '$o'.replaceAll(RegExp(r'[\r\n]+'), ' / ');

/// A random lower-case UUID v4 with hyphens.
String uuidV4() {
  final Random r = Random.secure();
  final List<int> b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final String h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}'
      '-${h.substring(16, 20)}-${h.substring(20)}';
}

/// What an operation gave: its result, or what it threw.
final class Outcome {
  final Object? result;
  final Object? error;
  Outcome.ok(this.result) : error = null;
  Outcome.threw(this.error) : result = null;

  bool get threw => error != null;

  String get errorText => '${error.runtimeType}: ${_one(error)}';

  @override
  String toString() =>
      threw ? 'THREW $errorText' : 'OK ${_one(result).clip(600)}';
}

extension on String {
  String clip(int max) => length > max ? '${substring(0, max)}...' : this;
}

Future<Outcome> attempt(String label, Future<Object?> Function() body) async {
  Outcome o;
  try {
    o = Outcome.ok(await body());
  } catch (e) {
    o = Outcome.threw(e);
  }
  live('$label -> $o');
  return o;
}

/// Sends [command] on [client]'s own authenticated connection.
Future<Outcome> raw(AtClient client, String who, String command) => attempt(
      '$who raw "$command"',
      () =>
          client.getRemoteSecondary()!.executeCommand('$command\n', auth: true),
    );

/// Expects [o] to be the atServer refusing [verb] on [key], and prints the
/// atServer's text.
void expectAtServerRefused(Outcome o, String verb, String key) {
  expect(o.threw, isTrue, reason: 'the atServer accepted $verb of $key: $o');
  expect(
    '${o.error}',
    contains('not authorized to $verb key: $key'),
    reason: 'refused for another reason than the grant: ${o.errorText}',
  );
  live('REFUSED-BY-ATSERVER $verb $key: ${o.errorText}');
}

/// Expects [o] to have thrown, without the value, and prints what threw.
void expectClientCallRefused(Outcome o, String what) {
  expect(o.threw, isTrue, reason: '$what was not refused: $o');
  live('REFUSED $what: ${o.errorText}');
}

List<String> scanned(Outcome o) {
  expect(o.threw, isFalse, reason: 'scan failed: $o');
  final String r = '${o.result}'.trim();
  final String json = r.startsWith('data:') ? r.substring(5) : r;
  return (jsonDecode(json) as List).cast<String>();
}

Map<String, dynamic> appMetadataOf(Outcome meta) {
  final String r = '${meta.result}'.trim();
  final Object? decoded =
      jsonDecode(r.startsWith('data:') ? r.substring(5) : r);
  Object? app = decoded is Map ? decoded['appMetadata'] : null;
  if (app is String) app = jsonDecode(app);
  return app is Map ? app.cast<String, dynamic>() : <String, dynamic>{};
}

/// Hands each record to [_next], keeping a copy, for the loggers made while
/// it is [AtSignLogger.defaultLoggingHandler].
final class LogTee implements LoggingHandler {
  final LoggingHandler _next;
  final List<LogRecord> records = [];
  LogTee(this._next);

  @override
  void call(LogRecord record) {
    records.add(record);
    _next(record);
  }
}

/// What one store's close found: whether the client's start-up was still
/// running when close was called and had completed when it returned, how
/// the start-up ended, and the lines saying it was stopped.
typedef StoreClosed = ({
  bool pending,
  bool completeOnClose,
  PqStartupEnd end,
  List<String> stopped,
});

GetRequestOptions get _remoteGet =>
    GetRequestOptions()..useRemoteAtServer = true;
PutRequestOptions get _remotePut =>
    PutRequestOptions()..useRemoteAtServer = true;
DeleteRequestOptions get _remoteDelete =>
    DeleteRequestOptions()..useRemoteAtServer = true;

/// The posture a run's Atsign, enrollments and clients use.
enum Posture { pqActive, legacy }

/// One device enrolled on the run's Atsign.
final class Device {
  final String name;
  final String keysFile;
  final Map<String, String> grants;
  Device(this.name, this.keysFile, this.grants);
}

/// One run: an Atsign activated by a manager enrollment, its devices, and
/// how each opens.
final class Run {
  final Posture posture;
  final String atsign;
  final String cram;
  final String dir;
  final AtRootDomain root;

  Run(this.posture, this.atsign, this.cram, this.dir, this.root);

  String get rootServer => '${root.rootDomain}:${root.rootPort}';
  String get managerKeys => '$dir/manager.atKeys';
  bool get pq => posture == Posture.pqActive;
  String storageOf(Device d) => '$dir/storage/${d.name}';

  AtLookUpFactory get lookUps => secureSocketLookUps();
  SecondaryAddressFinder get finder =>
      CacheableSecondaryAddressFinder(root.rootDomain, root.rootPort);

  AtClientPreference managerPreference() {
    final AtClientPreference p = pq
        ? AtClientPreference(
            posture: PqPosture.pqActive,
            keyEstablishmentAlgorithms: _kems,
            sealsToKeyAlgorithms: _kems,
          )
        : AtClientPreference();
    return p
      ..rootDomain = root.rootDomain
      ..rootPort = root.rootPort
      ..namespace = 'cc_management';
  }

  /// The daemon settings a device's `atsc services` reads: the default
  /// configuration, which allows legacy encryption.
  DaemonSettings settingsFor(Device d) => DaemonSettings(
        atsign: atsign,
        device: d.name,
        configAtsign: '@vault',
        keysFile: d.keysFile,
        passPhrase: null,
        rootServer: rootServer,
        allowLegacyEncryption: PostQuantumOptions.defaultAllowLegacyEncryption,
        kems: _kems,
      );

  /// The preference a device opens with: the daemon's at pqActive, or the
  /// legacy posture's. [services] gives the preference `atsc services` opens
  /// with, which cannot fall back to legacy encryption.
  AtClientPreference devicePreference(Device d,
      {bool seed = true, bool services = false}) {
    if (pq) {
      return cliPreference(
        namespace: DefaultArgs.namespace,
        rootDomain: rootServer,
        appName: 'atsc.services',
        postQuantum: services
            ? recordStorePostQuantum(settingsFor(d))
            : settingsFor(d).postQuantum,
      )..seedNamespaceKeys = seed;
    }
    return AtClientPreference()
      ..rootDomain = root.rootDomain
      ..rootPort = root.rootPort
      ..namespace = DefaultArgs.namespace
      ..atClientParticulars = cliParticulars('atsc.services');
  }

  Future<AtClient> openManager() async {
    final AtClient c = await Atsign(atsign).open(
      keys: FileAtKeysIo(filePath: (_) => managerKeys),
      preference: managerPreference(),
      storage: InMemoryAtClientStorage(atSign: atsign, closedByClient: true),
      lookUps: lookUps,
      secondaryAddressFinder: finder,
      serviceFactory: ServiceFactoryWithNoOpSyncService(),
    );
    await awaitStartUp('manager', c);
    return c;
  }

  /// Opens [d] as `atsc services` opens its client, through [clientOpener],
  /// at either posture of Atsign. [seed] false opens it with namespace-key
  /// seeding off, which [clientOpener] cannot give.
  Future<AtClient> openDevice(Device d, {bool seed = true}) async {
    final String storage = storageOf(d);
    if (seed) return clientOpener(storage)(settingsFor(d));
    for (final live in AtClientImpl.liveClientsFor(atsign)) {
      await live.stop();
    }
    final AtClient c = await Atsign(atsign).open(
      keys: CliKeys.fileFor(atsign, path: d.keysFile, passPhrase: ''),
      preference: devicePreference(d, seed: seed, services: true),
      storage: HiveAtClientStorage(
        atSign: atsign,
        storagePath: storage,
        closedByClient: true,
      ),
      serviceFactory: ServiceFactoryWithNoOpSyncService(),
      lookUps: lookUps,
      secondaryAddressFinder: finder,
    );
    await onlineOrThrow(c, atsign, const Duration(seconds: 15),
        rootDomain: rootServer);
    return c;
  }

  Future<void> awaitStartUp(String who, AtClient c) async {
    final Future<void>? s =
        c is AtClientImpl ? c.pqBootstrap?.startupComplete : null;
    if (s == null) return;
    await s.timeout(const Duration(seconds: 90));
    live('$who: post-quantum start-up complete');
  }

  /// Opens [d], runs [body] with its client and a store holding that
  /// client, then closes the store, and stops the client if the store never
  /// took it.
  Future<T> asDevice<T>(
      Device d, Future<T> Function(AtClient c, AtServerRecordStore store) body,
      {bool seed = true}) async {
    final AtClient c = await openDevice(d, seed: seed);
    live('${d.name} opened as enrollment ${c.enrollmentId}');
    final AtServerRecordStore store =
        AtServerRecordStore(storagePath: storageOf(d), opener: (_) async => c);
    try {
      return await body(c, store);
    } finally {
      try {
        await store.close();
      } finally {
        await c.stop();
      }
    }
  }

  Future<T> asManager<T>(Future<T> Function(AtClient c) body) async {
    for (final live in AtClientImpl.liveClientsFor(atsign)) {
      await live.stop();
    }
    final AtClient c = await openManager();
    try {
      return await body(c);
    } finally {
      await c.stop();
    }
  }

  Future<void> activate() async {
    final AtClient m = await Atsign(atsign).activate(
      cramSecret: cram,
      keys: FileAtKeysIo(filePath: (_) => managerKeys),
      preference: managerPreference(),
      storage: InMemoryAtClientStorage(atSign: atsign, closedByClient: true),
      app: 'cfgrec_manager',
      device: 'manager',
      lookUps: lookUps,
      secondaryAddressFinder: finder,
    );
    try {
      await awaitStartUp('manager (activation)', m);
      final grants = await m.ownGrants();
      live('manager enrollment ${m.enrollmentId}: $grants');
      expect(grants.namespaces, {'*': 'rw', '__manage': 'rw'});
      await raw(m, 'manager', 'info');
    } finally {
      await m.stop();
    }
  }

  /// Enrolls [d] with the manager's passcode, approves it as the manager,
  /// and completes its keys, minting first each namespace in [mintFirst] as
  /// the manager; answers the device's enrollment id.
  Future<String> enroll(Device d,
      {List<String> mintFirst = const [],
      bool seed = true,
      EnrollmentKeyExchangeMode? keyExchange}) async {
    final AtClientPreference pref = devicePreference(d, seed: seed);
    final PendingEnrollment pending = await asManager((m) async {
      for (final ns in mintFirst) {
        final r = await m.ensureReachable(ns);
        live('manager ensureReachable($ns): ${r.outcome.name},'
            ' holdsPrivate ${r.holdsPrivate}');
        expect(r.isReachable, isTrue);
      }
      final Passcode otp = await m.enrollments.otp();
      final PendingEnrollment p = await Atsign(atsign).enroll(
        otp: otp.value,
        app: 'sshnpd',
        device: d.name,
        namespaces: d.grants,
        keys: FileAtKeysIo(filePath: (_) => d.keysFile),
        preference: pref,
        keyExchangeMode: keyExchange,
        lookUps: lookUps,
        secondaryAddressFinder: finder,
      );
      live('${d.name} requested ${p.enrollmentId} for ${d.grants}');
      final Enrollment e = await m.enrollments.approve(p.enrollmentId);
      live('${d.name} approved: ${e.status}');
      return p;
    });
    final AtClient c = await pending.client(
      pref,
      storage: InMemoryAtClientStorage(atSign: atsign, closedByClient: true),
      approvalTimeout: const Duration(minutes: 2),
    );
    try {
      await awaitStartUp(d.name, c);
      final grants = await c.ownGrants();
      live('${d.name} runs as ${c.enrollmentId}: ${grants.namespaces}');
      expect(grants.namespaces, d.grants);
      return c.enrollmentId!;
    } finally {
      await c.stop();
    }
  }
}

/// The two records of [d], and everything the tests read back.
final class Records {
  final Run run;
  final Device d;
  Records(this.run, this.d);

  AtKey get config => configRecordKey(run.settingsFor(d), '@vault');
  AtKey get status => statusRecordKey(run.settingsFor(d), '@vault');
  String get configName => '$config';
  String get statusName => '$status';
}

final String _configValue = jsonEncode({
  'schema': 1,
  'version': 4,
  'sshnpd': true,
  'tunnels': <Object>[],
});

String _statusValue(String who) => jsonEncode({
      'schema': 1,
      'writtenBy': who,
      'at': DateTime.now().toUtc().toIso8601String(),
    });

/// The enrollment ids that signed the namespace key advertisement in
/// [response], the atServer's answer to a lookup of the published record.
List<String> signersOf(String response) {
  final RegExp protectedHeader =
      RegExp(r'protected\\*"\s*:\s*\\*"([A-Za-z0-9_-]+)');
  final List<String> ids = [];
  for (final Match m in protectedHeader.allMatches(response)) {
    final Object? header = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(m.group(1)!))));
    if (header is Map && header['enid'] is String) {
      ids.add(header['enid'] as String);
    }
  }
  return ids;
}

/// Runs `atsc sshnpd` for [d] until it logs that its start-up is complete,
/// then stops it with SIGTERM; answers the lines it logged.
Future<List<String>> runDaemonStartUp(
    Run run, Device d, String manager) async {
  const String startUpComplete = 'Starting heartbeat';
  expect(File('bin/atsc.dart').existsSync(), isTrue,
      reason: 'run from packages/dart/sshnoports');
  final Process daemon = await Process.start(Platform.resolvedExecutable, [
    'bin/atsc.dart',
    'sshnpd',
    '-a',
    run.atsign,
    '-m',
    manager,
    '-d',
    d.name,
    '-k',
    d.keysFile,
    '--root-server',
    run.rootServer,
    '-v',
  ]);
  final List<String> lines = [];
  final Completer<void> ready = Completer<void>();
  void collect(Stream<List<int>> stream) => stream
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((String line) {
    lines.add(line);
    if (line.contains(startUpComplete) && !ready.isCompleted) {
      ready.complete();
    }
  });
  collect(daemon.stdout);
  collect(daemon.stderr);
  final Future<int> exited = daemon.exitCode;
  try {
    await Future.any([
      ready.future,
      exited.then((int code) => throw StateError(
          'sshnpd exited $code before "$startUpComplete":\n'
          '${lines.take(40).join('\n')}')),
    ]).timeout(const Duration(minutes: 3));
    daemon.kill(ProcessSignal.sigterm);
    live('sshnpd for ${d.name} exited ${await exited.timeout(const Duration(minutes: 1))}'
        ' after "$startUpComplete"');
  } finally {
    daemon.kill(ProcessSignal.sigkill);
  }
  return lines;
}

/// Runs `atsc services apply` for [d] once, on the real record store, with
/// systemd replaced by a stub; answers its exit code.
Future<int> runApply(Run run, Device d, String settings, String state) async {
  final StringBuffer out = StringBuffer();
  final StringBuffer err = StringBuffer();
  final int code = await runServices(
    ['apply'],
    ServicesHost(
      settingsPath: settings,
      stateDir: state,
      services: SystemctlServiceManager(
        run: (exe, args) async => ProcessResult(
            0, 0, args.first == 'show' ? 'ActiveState=inactive\nNRestarts=0\n' : '', ''),
      ),
      npt: (args) async {},
      root: () => false,
      installedAt: () => null,
      out: out,
      err: err,
    ),
  );
  live('atsc services apply for ${d.name} exited $code; out: ${_one(out)};'
      ' err: ${_one(err)}');
  return code;
}

/// Expects [who], on client [c], to be refused read, update and delete of
/// [key] by the atServer and through its own client, using [write] for the
/// client's update.
Future<void> expectRefusedAll(
  AtClient c,
  String who,
  AtKey key,
  Future<Object?> Function() write,
) async {
  final String name = '$key';
  final get = await attempt(
      '$who get $name', () => c.get(key, getRequestOptions: _remoteGet));
  expectClientCallRefused(get, '$who get of $name');
  final put = await attempt('$who client write $name', write);
  expect(put.threw || put.result == false, isTrue,
      reason: '$who client write of $name was accepted: $put');
  live('REFUSED $who client write of $name: $put');
  final del = await attempt('$who delete $name',
      () => c.delete(key, deleteRequestOptions: _remoteDelete));
  expectClientCallRefused(del, '$who delete of $name');
  expectAtServerRefused(await raw(c, who, 'llookup:$name'), 'llookup', name);
  expectAtServerRefused(
      await raw(c, who, 'update:$name forged-by-$who'), 'update', name);
  expectAtServerRefused(await raw(c, who, 'delete:$name'), 'delete', name);
}

void runSuite(Posture posture, String envAtsign) {
  final String? atsign = _env[envAtsign];
  group(posture.name, skip: atsign == null ? '$envAtsign not set' : null, () {
    late Run run;
    late Device endpoint;
    late Device ownPair;
    late Device wide;
    Device? fallback;
    Device? housekeeping;
    Device? unkeyed;
    late Records e;
    final Map<String, String> baseline = {};
    String? statusWritten;
    bool statusAbsent = false;

    /// The namespaces Control Center publishes the keys of before it approves
    /// a device: the device's configuration and status.
    List<String> controlCenter(String name) =>
        ['$name.dev.fleet.atsc', '$name.ctl.fleet.atsc'];

    Map<String, String> wideGrants() =>
        {'sshnp': 'rw', 'noports': 'rw', 'sshrvd': 'rw'};

    Map<String, String> pairGrants(String name) => {
          ...wideGrants(),
          '$name.dev.fleet.atsc': 'r',
          '$name.ctl.fleet.atsc': 'rw',
        };

    Future<String> stored(AtClient m, String name) async {
      final o = await raw(m, 'manager', 'llookup:all:$name');
      expect(o.threw, isFalse, reason: 'the manager cannot read $name: $o');
      return '${o.result}';
    }

    void requireStatusTest() {
      if (run.pq ? statusWritten == null : !statusAbsent) {
        fail('no status outcome was recorded by the test before');
      }
    }

    Future<void> expectNoStatusStored(AtClient m, Records r) async {
      final meta = await raw(m, 'manager', 'llookup:meta:${r.statusName}');
      expect(meta.threw, isTrue, reason: 'a status was written: $meta');
      expect('${meta.error}', contains('does not exist'));
    }

    /// Runs `atsc services apply` for [d], whose status namespace has no
    /// published key, and expects exit 0, no status written, no key minted
    /// and no wait for one.
    Future<void> expectApplyWritesNoStatus(Device d) async {
      final Records l = Records(run, d);
      final List<String> nskeys = [
        for (final ns in [l.status.namespace, l.config.namespace])
          'public:__nskey.$ns${run.atsign}',
      ];
      Future<List<Outcome>> published() => run.asManager((m) async => [
            for (final key in nskeys) await raw(m, 'manager', 'llookup:$key'),
          ]);
      for (final o in await published()) {
        expect(o.threw, isTrue, reason: 'a key is published: $o');
      }

      final String settings = '${run.dir}/${d.name}.sshnpd.yaml';
      File(settings).writeAsStringSync('atsign:\n  atsign: "${run.atsign}"\n'
          '  keys: ${d.keysFile}\n  root: ${run.rootServer}\n'
          'device:\n  name: ${d.name}\naccess:\n  managers:\n'
          '    - "${_env['NOPORTS_VE_LEGACY_ATSIGN'] ?? '@jeremy'}"\n');
      final String state = '${run.dir}/${d.name}-state';
      Directory(state).createSync(recursive: true);

      final Stopwatch took = Stopwatch()..start();
      final int code = await runApply(run, d, settings, state);
      took.stop();
      live('no-key endpoint apply took ${took.elapsedMilliseconds} ms');
      final String local = File('$state/status.json').readAsStringSync();
      live('no-key endpoint local status: ${_one(local).clip(600)}');

      expect(code, 0);
      expect(took.elapsed, lessThan(const Duration(seconds: 20)),
          reason: 'apply waited for a key: ${took.elapsed}');
      expect(local, contains('there is no key at ${l.status.namespace}'),
          reason: 'the local status does not say the key is missing');
      expect(local, isNot(contains('could not be reached')));
      for (final o in await published()) {
        expect(o.threw, isTrue, reason: 'the endpoint minted a key: $o');
      }
      await run.asManager((m) => expectNoStatusStored(m, l));
    }

    setUpAll(() async {
      final AtRootDomain root = AtRootDomain.parse(_root!);
      final List<InternetAddress> at =
          await InternetAddress.lookup(root.rootDomain);
      if (root.rootDomain != _veHost || at.any((a) => !a.isLoopback)) {
        fail('refusing atDirectory $_root: only $_veHost on loopback');
      }
      final String name = atsign!.replaceFirst('@', '');
      final String cram = File('${_env['NOPORTS_VE_CRAM_DIR']}/$name.cram')
          .readAsStringSync()
          .trim();
      final Directory dir = Directory(
          '${_env['NOPORTS_VE_WORK_DIR'] ?? Directory.systemTemp.path}/$name')
        ..createSync(recursive: true);
      AtSignLogger.root_level = 'warning';
      run = Run(posture, atsign, cram, dir.path, root);
      live('posture ${posture.name}, Atsign $atsign, atDirectory $_root');

      String keysOf(String n) => '${dir.path}/$n.atKeys';
      final String eName = uuidV4();
      final String aName = uuidV4();
      final String bName = uuidV4();
      for (final n in [eName, aName, bName]) {
        expect(
            n,
            matches(RegExp(
                r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
        expect(invalidDeviceName(n), isFalse, reason: n);
      }
      endpoint = Device(eName, keysOf(eName), pairGrants(eName));
      ownPair = Device(aName, keysOf(aName), pairGrants(aName));
      wide = Device(bName, keysOf(bName), wideGrants());
      live('endpoint $eName; sibling with its own pair $aName;'
          ' wide sibling $bName');

      await run.activate();
      await run.enroll(endpoint, mintFirst: run.pq ? controlCenter(eName) : []);
      await run.enroll(ownPair, mintFirst: run.pq ? controlCenter(aName) : []);
      await run.enroll(wide);
      if (run.pq) {
        final String lName = uuidV4();
        fallback = Device(lName, keysOf(lName), pairGrants(lName));
        live('endpoint opened with seeding off: $lName');
        await run.enroll(fallback!, seed: false);
        final String hName = uuidV4();
        housekeeping = Device(hName, keysOf(hName), pairGrants(hName));
        live('endpoint whose store is opened and closed as atsc services'
            ' does: $hName');
        await run.enroll(housekeeping!, mintFirst: controlCenter(hName));
        final String uName = uuidV4();
        unkeyed = Device(uName, keysOf(uName), pairGrants(uName));
        live('endpoint enrolled with legacy key exchange: $uName');
        await run.enroll(unkeyed!,
            mintFirst: ['$uName.dev.fleet.atsc'],
            keyExchange: EnrollmentKeyExchangeMode.legacy);
      }
      e = Records(run, endpoint);

      await run.asManager((m) async {
        final put = await attempt(
            'manager put ${e.configName}',
            () => m.put(e.config, _configValue,
                putRequestOptions: _remotePut
                  ..sealToNamespace = run.pq ? e.config.namespace : null));
        expect(put.result, isTrue);
        final own = Records(run, ownPair);
        final put2 = await attempt(
            'manager put ${own.configName}',
            () => m.put(own.config, _configValue,
                putRequestOptions: _remotePut
                  ..sealToNamespace = run.pq ? own.config.namespace : null));
        expect(put2.result, isTrue);
        for (final Device d in [housekeeping, unkeyed].nonNulls) {
          final r = Records(run, d);
          final put = await attempt(
              'manager put ${r.configName}',
              () => m.put(r.config, _configValue,
                  putRequestOptions: _remotePut
                    ..sealToNamespace = r.config.namespace));
          expect(put.result, isTrue);
        }
        baseline['config'] = await stored(m, e.configName);
        live('config baseline: ${baseline['config']!.clip(300)}');
      });
    });

    test(
        'The endpoint reads its configuration from the record its enrollment'
        ' can only read', () async {
      await run.asDevice(endpoint, (c, store) async {
        final ConfigFetch f =
            await store.readConfig(run.settingsFor(endpoint), '@vault');
        live('endpoint readConfig: ${f.runtimeType}'
            '${f is ConfigText ? ' ${f.text}' : f is RecordReadFailed ? ' ${f.reason}' : ''}');
        expect(f, isA<ConfigText>());
        expect((f as ConfigText).text, _configValue);
        final r = await raw(c, 'endpoint', 'llookup:${e.configName}');
        expect(r.threw, isFalse,
            reason: 'control: the endpoint\'s own raw read');
        final listing = scanned(await raw(c, 'endpoint', 'scan'));
        live('endpoint scan: ${listing.length} keys');
        expect(listing, contains(e.configName));
      });
    });

    test('An endpoint cannot change or delete its own configuration', () async {
      await run.asDevice(endpoint, (c, _) async {
        final put = await attempt(
            'endpoint put ${e.configName}',
            () => c.put(e.config, '{"forged":true}',
                putRequestOptions: _remotePut));
        expect(put.threw || put.result == false, isTrue, reason: '$put');
        live('REFUSED endpoint client write: $put');
        final del = await attempt('endpoint delete ${e.configName}',
            () => c.delete(e.config, deleteRequestOptions: _remoteDelete));
        expectClientCallRefused(del, 'endpoint delete of its configuration');
        expectAtServerRefused(
            await raw(
                c, 'endpoint', 'update:${e.configName} forged-by-endpoint'),
            'update',
            e.configName);
        expectAtServerRefused(
            await raw(c, 'endpoint', 'delete:${e.configName}'),
            'delete',
            e.configName);
      });
      await run.asManager((m) async {
        expect(await stored(m, e.configName), baseline['config']);
        final v = await attempt('manager get ${e.configName}',
            () => m.get(e.config, getRequestOptions: _remoteGet));
        expect((v.result as AtValue).value, _configValue);
      });
    });

    test('The status is written where only this endpoint can write it',
        () async {
      if (!run.pq) {
        await expectApplyWritesNoStatus(endpoint);
        await run.asManager((m) async {
          final old = await raw(m, 'manager',
              'llookup:services_status.${endpoint.name}.sshnp${run.atsign}');
          expect(old.threw, isTrue, reason: 'something is at the earlier name');
          expect('${old.error}', contains('does not exist'),
              reason: 'the earlier name failed for another reason');
        });
        statusAbsent = true;
        return;
      }
      final String text = _statusValue('endpoint');
      await run.asDevice(endpoint, (_, store) async {
        final w = await attempt('endpoint writeStatus',
            () => store.writeStatus(
                run.settingsFor(endpoint), '@vault', text));
        expect(w.threw, isFalse, reason: '$w');
      });
      await run.asManager((m) async {
        final meta = await raw(m, 'manager', 'llookup:meta:${e.statusName}');
        expect(meta.threw, isFalse, reason: 'no status at ${e.statusName}');
        final app = appMetadataOf(meta);
        live('status appMetadata providerId: ${app['providerId']},'
            ' ns: ${app['ns']}');
        expect(app['providerId'], 'at/symmetric/AES/GCM');
        expect(app['ns'], e.status.namespace);
        final old = await raw(m, 'manager',
            'llookup:services_status.${endpoint.name}.sshnp${run.atsign}');
        expect(old.threw, isTrue, reason: 'something is at the earlier name');
        expect('${old.error}', contains('does not exist'),
            reason: 'the earlier name failed for another reason');
        baseline['status'] = await stored(m, e.statusName);
      });
      statusWritten = text;
    });

    test(
        'Control Center can read the first status a new endpoint writes,'
        ' without the endpoint online', () async {
      requireStatusTest();
      expect(AtClientImpl.liveClientsFor(run.atsign), isEmpty);
      await run.asManager((m) async {
        final v = await attempt('manager get ${e.statusName}',
            () => m.get(e.status, getRequestOptions: _remoteGet));
        if (run.pq) {
          expect(v.threw, isFalse);
          expect((v.result as AtValue).value, statusWritten);
        } else {
          expect(v.threw, isTrue,
              reason: 'a status the legacy endpoint never wrote was read: $v');
          await expectNoStatusStored(m, e);
        }
        final listing = scanned(await raw(m, 'manager', 'scan'));
        live('manager scan: ${listing.length} keys');
        expect(listing, contains(e.configName));
        if (run.pq) {
          expect(listing, contains(e.statusName));
        } else {
          expect(listing, isNot(contains(e.statusName)));
        }
      });
    });

    group('a key published before the device was approved',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test(
          'The key the endpoint\'s status is sealed to is the one Control Center'
          ' published', () async {
        final String name = uuidV4();
        final Device d = Device(name, '${run.dir}/$name.atKeys', pairGrants(name));
        final Records r = Records(run, d);
        final String deviceEnid =
            await run.enroll(d, mintFirst: controlCenter(name));
        final List<String> keys = [
          for (final ns in [r.status.namespace, r.config.namespace])
            'public:__nskey.$ns${run.atsign}',
        ];

        late String approverEnid;
        Future<List<String>> published() => run.asManager((m) async {
              approverEnid = m.enrollmentId!;
              final List<String> responses = [];
              for (final key in keys) {
                final Outcome o = await raw(m, 'manager', 'llookup:$key');
                responses.add(o.threw ? o.errorText : '${o.result}');
              }
              return responses;
            });

        final List<String> before = await published();
        for (final response in before) {
          live('published ${response.clip(400)}');
          expect(signersOf(response).toSet(), {approverEnid},
              reason: 'a key was signed by ${signersOf(response)}, not by the'
                  ' approver $approverEnid; the device is $deviceEnid:'
                  ' ${response.clip(200)}');
        }

        await run.asManager((m) async {
          final put = await attempt(
              'manager put ${r.configName}',
              () => m.put(r.config, _configValue,
                  putRequestOptions: _remotePut
                    ..sealToNamespace = r.config.namespace));
          expect(put.result, isTrue);
        });

        final String settings = '${run.dir}/$name.sshnpd.yaml';
        File(settings).writeAsStringSync('atsign:\n  atsign: "${run.atsign}"\n'
            '  keys: ${d.keysFile}\n  root: ${run.rootServer}\n'
            'device:\n  name: $name\naccess:\n  managers:\n'
            '    - "${_env['NOPORTS_VE_LEGACY_ATSIGN'] ?? '@jeremy'}"\n');
        final String state = '${run.dir}/$name-state';
        Directory(state).createSync(recursive: true);
        final LoggingHandler handler = AtSignLogger.defaultLoggingHandler;
        final LogTee tee = LogTee(handler);
        AtSignLogger.defaultLoggingHandler = tee;
        addTearDown(() => AtSignLogger.defaultLoggingHandler = handler);

        expect(await runApply(run, d, settings, state), 0);
        final List<String> daemon = await runDaemonStartUp(
            run, d, _env['NOPORTS_VE_LEGACY_ATSIGN'] ?? '@jeremy');
        expect(await runApply(run, d, settings, state), 0);

        bool mints(String l) =>
            l.contains('before minting') || l.contains('Conveyed the');
        final List<String> daemonMints = daemon.where(mints).toList();
        final List<String> statusMints = [
          for (final l in daemonMints)
            if (l.contains('.ctl.fleet.atsc') || l.contains('.dev.fleet.atsc'))
              l,
        ];
        live('sshnpd mint lines: ${daemonMints.length}, naming the'
            ' configuration or status namespace: ${statusMints.length}'
            '${daemonMints.isEmpty ? '' : ' e.g. ${daemonMints.first}'}');
        expect(daemonMints.where((l) => l.contains('$name.sshnp')), isNotEmpty,
            reason: 'control: the daemon minted nothing it was allowed to');
        expect(statusMints, isEmpty);
        expect(
            tee.records.where((l) => l.message.contains('was not written')),
            isEmpty);

        final List<String> after = await published();
        expect(after, before,
            reason: 'a program on the device changed a published key');
        for (final response in after) {
          expect(signersOf(response).toSet(), {approverEnid},
              reason: 'a key was signed by ${signersOf(response)}, not by the'
                  ' approver $approverEnid; the device is $deviceEnid');
        }
        await run.asManager((m) async {
          final meta = await raw(m, 'manager', 'llookup:meta:${r.statusName}');
          expect(meta.threw, isFalse, reason: 'no status at ${r.statusName}');
          final app = appMetadataOf(meta);
          expect(app['providerId'], 'at/symmetric/AES/GCM');
          expect(app['ns'], r.status.namespace);
          final v = await attempt('manager get ${r.statusName}',
              () => m.get(r.status, getRequestOptions: _remoteGet));
          expect(v.threw, isFalse);
          expect(jsonDecode((v.result as AtValue).value as String),
              containsPair('schema', 1));
        });
      });
    });

    for (final form in ['with its own per-device pair', 'wide']) {
      group('sibling $form', () {
        Device sibling() => form == 'wide' ? wide : ownPair;

        test(
            'Another device on the same Atsign can neither read nor change'
            ' this endpoint\'s configuration', () async {
          await run.asDevice(sibling(), (c, _) async {
            await expectRefusedAll(
                c,
                'sibling',
                e.config,
                () => c.put(e.config, '{"forged":true}',
                    putRequestOptions: _remotePut));
            if (sibling() == ownPair) {
              final own = Records(run, ownPair);
              final v = await attempt(
                  'control: sibling get its own ${own.configName}',
                  () => c.get(own.config, getRequestOptions: _remoteGet));
              expect((v.result as AtValue?)?.value, _configValue);
            }
          });
          await run.asManager((m) async {
            expect(await stored(m, e.configName), baseline['config']);
          });
        });

        test(
            'Another device on the same Atsign cannot change this endpoint\'s'
            ' status', () async {
          requireStatusTest();
          await run.asDevice(sibling(), (c, store) async {
            await expectRefusedAll(
                c,
                'sibling',
                e.status,
                () => store.writeStatus(
                    run.settingsFor(endpoint), '@vault', '{"forged":true}'));
          });
          await run.asManager((m) async {
            if (run.pq) {
              expect(await stored(m, e.statusName), baseline['status']);
            } else {
              await expectNoStatusStored(m, e);
            }
          });
        });

        test(
            'Another device on the same Atsign cannot read this endpoint\'s'
            ' status', () async {
          requireStatusTest();
          await run.asDevice(sibling(), (c, _) async {
            final get = await attempt('sibling get ${e.statusName}',
                () => c.get(e.status, getRequestOptions: _remoteGet));
            expectClientCallRefused(get, 'sibling get of the status');
            expectAtServerRefused(
                await raw(c, 'sibling', 'llookup:${e.statusName}'),
                'llookup',
                e.statusName);
            final listing = scanned(await raw(c, 'sibling', 'scan'));
            live(
                'sibling scan: ${listing.length} keys, e.g. ${listing.take(4).toList()}');
            expect(listing, isNotEmpty, reason: 'denominator');
            expect(listing, isNot(contains(e.statusName)));
          });
        });

        test('a sibling\'s listing shows neither of the endpoint\'s records',
            () async {
          await run.asDevice(sibling(), (c, _) async {
            final listing = scanned(await raw(c, 'sibling', 'scan'));
            final folded = listing.map((k) => k.toLowerCase()).toList();
            final hits =
                folded.where((k) => k.contains(endpoint.name)).toList();
            live(
                'sibling scan: ${listing.length} keys; naming the endpoint: $hits');
            expect(listing, isNotEmpty, reason: 'denominator');
            expect(hits, isEmpty);
          });
        });
      });
    }

    group('an endpoint with no key at its status namespace',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test(
          'writes no status, with legacy encryption allowed by the daemon\'s'
          ' settings', () async {
        final Device f = fallback!;
        final Records l = Records(run, f);
        final String nskey =
            'public:__nskey.${l.status.namespace}${run.atsign}';
        await run.asManager((m) async {
          final before = await raw(m, 'manager', 'llookup:$nskey');
          expect(before.threw, isTrue, reason: 'a key is published: $before');
        });
        expect(run.settingsFor(f).allowLegacyEncryption, isTrue);
        await run.asDevice(f, (c, store) async {
          final prefs = c.getPreferences()!;
          live('no-key endpoint preference: posture writesPqByDefault'
              ' ${prefs.posture.writesPqByDefault}, disallowLegacyEncryption'
              ' ${prefs.disallowLegacyEncryption}, allowLegacyCryptoFallback'
              ' ${prefs.allowLegacyCryptoFallback}, seedNamespaceKeys'
              ' ${prefs.seedNamespaceKeys}');
          expect(CryptoRuntime.mayFallBackToLegacy(prefs), isFalse);
          final w = await attempt('no-key endpoint writeStatus',
              () => store.writeStatus(
                  run.settingsFor(f), '@vault', _statusValue('none')));
          expect(
              w.error,
              isA<StatusNotWritten>()
                  .having((e) => e.unreachable, 'unreachable', isFalse)
                  .having(
                      (e) => e.message,
                      'message',
                      'there is no key at ${l.status.namespace}, and Control'
                          ' Center publishes it when it approves the device'));
        }, seed: false);
        await run.asManager((m) async {
          final after = await raw(m, 'manager', 'llookup:$nskey');
          expect(after.threw, isTrue, reason: 'a key was published: $after');
          final status = await raw(m, 'manager', 'llookup:meta:${l.statusName}');
          expect(status.threw, isTrue, reason: 'a status was written: $status');
          expect('${status.error}', contains('does not exist'));
        });
      });
    });

    group('atsc services apply on an endpoint with no key at its status'
        ' namespace',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test('writes no status, mints no key and does not wait for one',
          () => expectApplyWritesNoStatus(fallback!));
    });

    group('the store as atsc services opens it',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test(
          'an endpoint whose enrollment does not hold its configuration\'s'
          ' key reads it as a missing key', () async {
        final Device u = unkeyed!;
        await run.asDevice(u, (c, store) async {
          final ConfigFetch f =
              await store.readConfig(run.settingsFor(u), '@vault');
          live('unkeyed endpoint readConfig: ${f.runtimeType}'
              '${f is RecordReadFailed ? ' missingKey ${f.missingKey}:'
                  ' ${_one(f.reason).clip(300)}' : ''}');
          expect(
              f,
              isA<RecordReadFailed>()
                  .having((r) => r.missingKey, 'missingKey', isTrue));
        });
      });

      test('A run lets its Atsign\'s key housekeeping finish before it stops',
          () async {
        final Device h = housekeeping!;
        final DaemonSettings settings = run.settingsFor(h);
        final LoggingHandler before = AtSignLogger.defaultLoggingHandler;
        final LogTee tee = LogTee(before);
        AtSignLogger.defaultLoggingHandler = tee;
        addTearDown(() => AtSignLogger.defaultLoggingHandler = before);
        final String stoppedLine = 'PQ startup for ${run.atsign} was stopped';

        Future<StoreClosed> openReadWriteClose(
            String arm, AtServerRecordStore store) async {
          final int from = tee.records.length;
          final ConfigFetch f = await store.readConfig(settings, '@vault');
          final w = await attempt('$arm writeStatus',
              () => store.writeStatus(settings, '@vault', _statusValue(arm)));
          final List<AtClientImpl> clients =
              AtClientImpl.liveClientsFor(run.atsign);
          expect(clients, hasLength(1), reason: '$arm: the store\'s client');
          final bootstrap = clients.single.pqBootstrap!;
          bool complete = false;
          unawaited(bootstrap.startupComplete.then((_) => complete = true));
          await Future<void>.microtask(() {});
          final bool pending = !complete;
          await store.close();
          final bool completeOnClose = complete;
          final PqStartupReport report = await bootstrap.startupReport
              .timeout(const Duration(seconds: 90));
          final List<String> stopped = [
            for (final LogRecord r in tee.records.skip(from))
              if (r.message.contains(stoppedLine))
                '${r.loggerName}: ${_one(r.message).clip(160)}',
          ];
          live('$arm: read ${f.runtimeType}; start-up pending when'
              ' close was called $pending, complete when close returned'
              ' $completeOnClose, ended ${report.end.name}; stopped lines'
              ' ${stopped.length}${stopped.isEmpty ? '' : ': ${stopped.first}'}');
          expect(f, isA<ConfigText>(), reason: '$arm read');
          expect(w.threw, isFalse, reason: '$arm write: $w');
          return (
            pending: pending,
            completeOnClose: completeOnClose,
            end: report.end,
            stopped: stopped,
          );
        }

        const int opens = 3;
        final List<StoreClosed> production = [];
        final List<StoreClosed> control = [];
        for (int i = 1; i <= opens; i++) {
          production.add(await openReadWriteClose('production close $i',
              AtServerRecordStore(storagePath: run.storageOf(h))));
          control.add(await openReadWriteClose(
              'control close $i, no wait',
              AtServerRecordStore(
                  storagePath: run.storageOf(h), startUpOf: (_) => null)));
        }

        for (final p in production) {
          expect(p.completeOnClose, isTrue,
              reason: 'close returned before the start-up had completed');
          expect(p.end, isNot(PqStartupEnd.stopped));
          expect(p.stopped, isEmpty);
        }
        expect(production.where((p) => p.pending), isNotEmpty,
            reason: 'every start-up had completed before close was called,'
                ' so no wait was tested');
        expect(control.where((c) => c.stopped.isNotEmpty), isNotEmpty,
            reason: 'control: no close without the wait logged the stop');
      });
    });

    test('controls: the enrollments allowed each refused operation succeed',
        () async {
      requireStatusTest();
      await run.asDevice(endpoint, (c, store) async {
        final w = await attempt(
            'control: endpoint writeStatus again',
            () => store.writeStatus(
                run.settingsFor(endpoint), '@vault', _statusValue('again')));
        final get = await attempt('control: endpoint get its status',
            () => c.get(e.status, getRequestOptions: _remoteGet));
        if (run.pq) {
          expect(w.threw, isFalse);
          expect(get.threw, isFalse);
        } else {
          expect(
              w.error,
              isA<StatusNotWritten>()
                  .having((x) => x.unreachable, 'unreachable', isFalse));
          expect(get.threw, isTrue,
              reason: 'a status the legacy endpoint never wrote was read:'
                  ' $get');
        }
        for (final cmd in [
          if (run.pq) 'llookup:${e.statusName}',
          'update:${e.statusName} control-by-endpoint',
          if (!run.pq) 'llookup:${e.statusName}',
          'delete:${e.statusName}',
        ]) {
          final o = await raw(c, 'control: endpoint', cmd);
          expect(o.threw, isFalse, reason: cmd);
        }
      });
      await run.asManager((m) async {
        final put = await attempt(
            'control: manager put ${e.configName}',
            () => m.put(e.config, _configValue,
                putRequestOptions: _remotePut
                  ..sealToNamespace = run.pq ? e.config.namespace : null));
        expect(put.result, isTrue);
        final del = await attempt('control: manager delete ${e.configName}',
            () => m.delete(e.config, deleteRequestOptions: _remoteDelete));
        expect(del.threw, isFalse);
        for (final cmd in [
          'update:${e.configName} control-by-manager',
          'llookup:${e.configName}',
          'delete:${e.configName}',
        ]) {
          final o = await raw(m, 'control: manager', cmd);
          expect(o.threw, isFalse, reason: cmd);
        }
      });
    });
  });
}

void main() {
  group('atsc services records on a live atServer', skip: _skip, () {
    runSuite(Posture.pqActive, 'NOPORTS_VE_PQ_ATSIGN');
    runSuite(Posture.legacy, 'NOPORTS_VE_LEGACY_ATSIGN');
  });
}
