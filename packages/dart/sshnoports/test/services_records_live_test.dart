@Timeout(Duration(minutes: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:at_client/src/client/pq_startup_gates.dart'
    show PqStartupGates;
import 'package:at_client/src/service/notification_service_impl.dart'
    show NotificationServiceImpl;
import 'package:at_client_cli/at_client_cli.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart' show LogRecord;
import 'package:noports_core/utils.dart';
import 'package:noports_services/noports_services.dart'
    show
        ServicesConfig,
        configRecordKey,
        deviceNamespace,
        deviceRecordsGrant,
        fleetNamespace,
        heartbeatDevice,
        heartbeatName,
        isStatusId,
        statusRecordKey;
import 'package:sshnoports/src/commands/services.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';
import 'package:sshnoports/src/services/accepted_status.dart';
import 'package:sshnoports/src/services/daemon_settings.dart';
import 'package:sshnoports/src/services/reconciler.dart'
    show configReadGap, statusRefresh;
import 'package:sshnoports/src/services/record_store.dart';
import 'package:sshnoports/src/services/saved_config.dart';
import 'package:sshnoports/src/services/service_manager.dart';
import 'package:sshnoports/src/services/state_dir.dart';
import 'package:test/test.dart';

import 'services_support.dart' show shownUnits;

/// Runs only against a virtual environment named by `NOPORTS_VE_ROOT`, which
/// `tests/tools/ve/run_services_records_live.sh` starts and names, with the
/// config Atsign, another Atsign and the VE's container it also names.
final Map<String, String> _env = Platform.environment;
final String? _root = _env['NOPORTS_VE_ROOT'];
final String? _configAtsign = _env['NOPORTS_VE_CONFIG_ATSIGN'];
final String? _otherAtsign = _env['NOPORTS_VE_OTHER_ATSIGN'];
final String? _container = _env['NOPORTS_VE_CONTAINER'];
final String? _skip =
    [_root, _configAtsign, _otherAtsign, _container].contains(null)
        ? 'needs a virtual environment: run'
            ' tests/tools/ve/run_services_records_live.sh'
        : null;

/// An Atsign the settings files name as the daemon's manager; nothing here
/// runs as it.
final String _managerName = _env['NOPORTS_VE_LEGACY_ATSIGN'] ?? '@jeremy';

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

/// Shares [text] as the status through [store], and throws why when it is not
/// shared.
Future<void> shareStatus(
    RecordStore store, DaemonSettings settings, String text) async {
  final String? notShared = await store.writeStatus(settings, text);
  if (notShared != null) throw StateError(notShared);
}

/// Sends [command] on [client]'s own authenticated connection.
Future<Outcome> raw(AtClient client, String who, String command) => attempt(
      '$who raw "$command"',
      () =>
          client.getRemoteSecondary()!.executeCommand('$command\n', auth: true),
    );

/// Expects [o] to be the atServer refusing [verb] on [key] for the grant,
/// and prints the atServer's text.
void expectAtServerRefused(Outcome o, String verb, String key) =>
    expectAtServerRefusedWith(o, 'not authorized to $verb key: $key');

/// Expects [o] to be a refusal whose text holds [text], and prints it.
void expectAtServerRefusedWith(Outcome o, String text) {
  expect(o.threw, isTrue, reason: 'accepted: $o');
  expect('${o.error}', contains(text),
      reason: 'refused for another reason: ${o.errorText}');
  live('REFUSED-BY-ATSERVER: ${o.errorText}');
}

/// Expects [o] to have thrown, without the value, and prints what threw.
void expectClientCallRefused(Outcome o, String what) {
  expect(o.threw, isTrue, reason: '$what was not refused: $o');
  live('REFUSED $what: ${o.errorText}');
}

/// Expects [o] to be a lookup of a record that does not exist.
void expectNotFound(Outcome o, String what) {
  expect(o.threw, isTrue, reason: '$what exists: $o');
  expect('${o.error}', contains('does not exist'),
      reason: '$what failed for another reason: ${o.errorText}');
}

List<String> scanned(Outcome o) {
  expect(o.threw, isFalse, reason: 'scan failed: $o');
  final String r = '${o.result}'.trim();
  final String json = r.startsWith('data:') ? r.substring(5) : r;
  return (jsonDecode(json) as List).cast<String>();
}

/// Every key [c]'s scan lists, hidden ones included.
Future<List<String>> scanAll(AtClient c, String who) async =>
    scanned(await raw(c, who, 'scan:showHidden:true'));

Map<String, dynamic> _decodeData(Outcome o) {
  final String r = '${o.result}'.trim();
  final Object? decoded =
      jsonDecode(r.startsWith('data:') ? r.substring(5) : r);
  return decoded is Map ? decoded.cast<String, dynamic>() : {};
}

Map<String, dynamic> appMetadataOf(Outcome meta) {
  Object? app = _decodeData(meta)['appMetadata'];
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

  /// The messages that hold [text].
  List<String> saying(String text) => [
        for (final LogRecord r in records)
          if (r.message.contains(text)) r.message,
      ];
}

/// Makes a [LogTee] the default handler until the test ends.
LogTee teeLogs() {
  final LoggingHandler before = AtSignLogger.defaultLoggingHandler;
  final LogTee tee = LogTee(before);
  AtSignLogger.defaultLoggingHandler = tee;
  addTearDown(() => AtSignLogger.defaultLoggingHandler = before);
  return tee;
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

/// The start-up with the two asks for namespace privates a client lacks
/// off, every other step as it is.
const PqStartupGates withoutAsks = PqStartupGates(
  requestMissingPrivates: false,
  askOnReadMiss: false,
);

/// [p] with its start-up steps set to [gates], every other option as it is.
AtClientPreference withGates(AtClientPreference p, PqStartupGates gates) {
  final AtClientPreference g = AtClientPreference(
    posture: p.posture,
    pqStartupGates: gates,
    authenticationKeyAlgorithm: p.authenticationKeyAlgorithm,
    dataSigningKeyAlgorithms: p.dataSigningKeyAlgorithms,
    sealsToKeyAlgorithms: p.sealsToKeyAlgorithms,
    keyEstablishmentAlgorithms: p.keyEstablishmentAlgorithms,
  )
    ..namespace = p.namespace
    ..rootDomain = p.rootDomain
    ..rootPort = p.rootPort
    ..notificationReplay = p.notificationReplay
    ..atClientParticulars = p.atClientParticulars
    ..allowLegacyCryptoFallback = p.allowLegacyCryptoFallback
    ..seedNamespaceKeys = p.seedNamespaceKeys;
  expect(g.rolloutDifferencesFrom(p), hasLength(1),
      reason: 'only the start-up steps differ');
  return g;
}

/// The posture a run's Atsign, enrollments and clients use.
enum Posture { pqActive, legacy }

/// One device enrolled on a run's Atsign.
final class Device {
  final String name;
  final String keysFile;
  final Map<String, String> grants;
  Device(this.name, this.keysFile, this.grants);
}

/// The namespaces of the daemon's records.
Map<String, String> daemonGrants() =>
    {'sshnp': 'rw', 'noports': 'rw', 'sshrvd': 'rw'};

/// The grant of an endpoint's enrollment: the daemon's namespaces and its
/// own device namespace.
Map<String, String> endpointGrants(String device) =>
    {...daemonGrants(), ...deviceRecordsGrant(device)};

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

  /// The manager's preference; with [legacyShares] it may share with an
  /// Atsign that has no post-quantum key.
  AtClientPreference managerPreference({bool legacyShares = false}) {
    final AtClientPreference p = pq
        ? (AtClientPreference(
            posture: legacyShares
                ? PqPosture.pqActive.copyWith(disallowLegacyEncryption: false)
                : PqPosture.pqActive,
            keyEstablishmentAlgorithms: _kems,
            sealsToKeyAlgorithms: _kems,
          )..allowLegacyCryptoFallback = legacyShares)
        : AtClientPreference();
    return p
      ..rootDomain = root.rootDomain
      ..rootPort = root.rootPort
      ..namespace = 'cc_management';
  }

  /// The daemon settings a device's `atsc services` reads: the default
  /// configuration, which allows legacy encryption, with the config Atsign of
  /// the run.
  DaemonSettings settingsFor(Device d) => DaemonSettings(
        atsign: atsign,
        device: d.name,
        configAtsign: _configAtsign!,
        keysFile: d.keysFile,
        passPhrase: null,
        rootServer: rootServer,
        allowLegacyEncryption: PostQuantumOptions.defaultAllowLegacyEncryption,
        kems: _kems,
        stay: false,
      );

  /// The preference a device opens with: the daemon's at pqActive, or the
  /// legacy posture's. [services] gives the preference `atsc services` opens
  /// with, which cannot fall back to legacy encryption. [gates] sets the
  /// post-quantum start-up's steps when given.
  AtClientPreference devicePreference(Device d,
      {bool seed = true, bool services = false, PqStartupGates? gates}) {
    if (pq) {
      final AtClientPreference p = cliPreference(
        namespace: DefaultArgs.namespace,
        rootDomain: rootServer,
        appName: 'atsc.services',
        postQuantum: services
            ? recordStorePostQuantum(settingsFor(d))
            : PostQuantumOptions(
                allowLegacyEncryption: settingsFor(d).allowLegacyEncryption,
                kems: settingsFor(d).kems,
              ),
      )..seedNamespaceKeys = seed;
      return gates == null ? p : withGates(p, gates);
    }
    return AtClientPreference()
      ..rootDomain = root.rootDomain
      ..rootPort = root.rootPort
      ..namespace = DefaultArgs.namespace
      ..atClientParticulars = cliParticulars('atsc.services');
  }

  Future<AtClient> openManager({bool legacyShares = false}) async {
    final AtClient c = await Atsign(atsign).open(
      keys: FileAtKeysIo(filePath: (_) => managerKeys),
      preference: managerPreference(legacyShares: legacyShares),
      storage: InMemoryAtClientStorage(atSign: atsign, closedByClient: true),
      lookUps: lookUps,
      secondaryAddressFinder: finder,
      serviceFactory: ServiceFactoryWithNoOpSyncService(),
    );
    await awaitStartUp('manager of $atsign', c);
    return c;
  }

  /// Opens [d] as `atsc services` opens its client, through [clientOpener],
  /// whose options are [recordStorePostQuantum]'s with namespace-key seeding
  /// on. [seed] false opens it with the same options but seeding off, and
  /// [gates] with the same options but those start-up steps, which
  /// [clientOpener] does not give; [storagePath] is where it keeps its files
  /// when it is not [storageOf] [d].
  Future<AtClient> openDevice(Device d,
      {bool seed = true, PqStartupGates? gates, String? storagePath}) async {
    final String storage = storagePath ?? storageOf(d);
    if (seed && gates == null) return clientOpener(storage)(settingsFor(d));
    for (final live in AtClientImpl.liveClientsFor(atsign)) {
      await live.stop();
    }
    final AtClient c = await Atsign(atsign).open(
      keys: CliKeys.fileFor(atsign, path: d.keysFile, passPhrase: ''),
      preference:
          devicePreference(d, seed: seed, services: true, gates: gates),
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

  Future<T> asManager<T>(Future<T> Function(AtClient c) body,
      {bool legacyShares = false}) async {
    for (final live in AtClientImpl.liveClientsFor(atsign)) {
      await live.stop();
    }
    final AtClient c = await openManager(legacyShares: legacyShares);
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
      await awaitStartUp('manager of $atsign (activation)', m);
      final grants = await m.ownGrants();
      live('manager enrollment of $atsign ${m.enrollmentId}: $grants');
      expect(grants.namespaces, {'*': 'rw', '__manage': 'rw'});
      await raw(m, 'manager', 'info');
    } finally {
      await m.stop();
    }
  }

  /// Enrolls [d] with the manager's passcode, approves it as the manager,
  /// and completes its keys, minting first each namespace in [mintFirst] as
  /// the manager, as Control Center does; answers the device's enrollment
  /// id. [seed] says whether the device's first client seeds namespace keys,
  /// and [gates] sets its start-up steps when given.
  Future<String> enroll(Device d,
      {List<String> mintFirst = const [],
      bool seed = true,
      PqStartupGates? gates,
      EnrollmentKeyExchangeMode? keyExchange}) async {
    final AtClientPreference pref =
        devicePreference(d, seed: seed, gates: gates);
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

  /// The device [name] on this Atsign, its keys file in [dir].
  Device deviceNamed(
          String name, Map<String, String> Function(String name) grants) =>
      Device(name, '$dir/$name.atKeys', grants(name));

  /// A device on this Atsign with a new name, its keys file in [dir].
  Device newDevice(Map<String, String> Function(String name) grants) {
    final String name = uuidV4();
    expect(
        name,
        matches(RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    expect(invalidDeviceName(name), isFalse, reason: name);
    return deviceNamed(name, grants);
  }
}

/// The two records of [d] on [run], with the config Atsign [configAtsign],
/// or the run's config Atsign when it is not given.
final class Records {
  final Run run;
  final Device d;
  final String configAtsign;
  Records(this.run, this.d, {String? configAtsign})
      : configAtsign = configAtsign ?? _configAtsign!;

  AtKey get config => configRecordKey(
      device: d.name, atsign: run.atsign, configAtsign: configAtsign);
  AtKey get status => statusRecordKey(
      device: d.name, atsign: run.atsign, configAtsign: configAtsign);
  String get configName => '$config';
  String get statusName => '$status';
}

/// A configuration of [version] that runs the daemon and no tunnel.
String configText(int version) => jsonEncode({
      'schema': 1,
      'version': version,
      'sshnpd': true,
      'tunnels': <Object>[],
    });

final String _configValue = configText(4);

String _statusValue(String who) => jsonEncode({
      'schema': 1,
      'writtenBy': who,
      'at': DateTime.now().toUtc().toIso8601String(),
    });

/// The status record's [text] as a run's local status gives it, without the id
/// that text must hold.
Map<String, Object?> readPart(String text) {
  final Map<String, Object?> status =
      (jsonDecode(text) as Map).cast<String, Object?>();
  expect(isStatusId('${status.remove('id')}'), isTrue, reason: text);
  return status;
}

/// The status a run shared, as the run's local status gives it.
Map<String, Object?> sharedPart(Map<String, Object?> local) =>
    Map.of(local)..remove('problems');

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

/// The [field] of each key in the namespace key advertisement in
/// [response].
List<String> _keyFields(String response, String field) {
  final Match? m =
      RegExp(r'payload\\*"\s*:\s*\\*"([A-Za-z0-9_-]+)').firstMatch(response);
  if (m == null) return const [];
  final Object? payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(m.group(1)!))));
  return [
    if (payload is Map && payload['keys'] is List)
      for (final Object? k in payload['keys'] as List)
        if (k is Map && k[field] is String) k[field] as String,
  ];
}

/// The key algorithms of the namespace key advertisement in [response].
List<String> algorithmsOf(String response) => _keyFields(response, 'alg');

/// The key ids of the namespace key advertisement in [response].
List<String> kidsOf(String response) => _keyFields(response, 'kid');

/// One endpoint's settings file and state directory on this machine, for
/// runs of `atsc services apply` and sshnpd.
final class Host {
  final Run run;
  final Device d;
  final String dir;

  /// Writes the settings file naming [configAtsign], and [policy] and [kems]
  /// when given; with [stay] it says that a run stays.
  Host(this.run, this.d, String label,
      {required String configAtsign,
      String? policy,
      String? kems,
      bool stay = false})
      : dir = '${run.dir}/hosts/$label-${d.name}' {
    Directory(state).createSync(recursive: true);
    File(settings).writeAsStringSync('atsign:\n  atsign: "${run.atsign}"\n'
        '  keys: ${d.keysFile}\n  root: ${run.rootServer}\n'
        'device:\n  name: ${d.name}\n'
        'access:\n  managers:\n    - "$_managerName"\n'
        '${policy == null ? '' : '  policy: "$policy"\n'}'
        '${kems == null ? '' : 'runtime:\n  kems: $kems\n'}'
        'services:\n  config-atsign: "$configAtsign"\n'
        '  stay: $stay\n');
  }

  String get settings => '$dir/sshnpd.yaml';
  String get state => '$dir/state';

  /// The version of the configuration the host has applied, or null when it
  /// keeps none.
  int? get appliedVersion {
    final File applied = File('$state/$appliedFile');
    if (!applied.existsSync()) return null;
    return decodeSavedConfig(
            applied.readAsStringSync(), readDaemonSettings(settings))
        ?.version;
  }

  /// The version of the configuration the host's local status says is
  /// running, or null when it says none is.
  int? get reportedVersion => runningVersion(
      (jsonDecode(File('$state/$statusFile').readAsStringSync()) as Map)
          .cast<String, Object?>());

  /// The accepted status the host keeps, or null when it keeps none.
  AcceptedStatus? get accepted {
    final File file = File('$state/$acceptedFile');
    if (!file.existsSync()) return null;
    return decodeAcceptedStatus(
        file.readAsStringSync(), readDaemonSettings(settings));
  }

  /// Makes the accepted status the host keeps [age] old.
  void ageAccepted(Duration age) => File('$state/$acceptedFile')
      .writeAsStringSync(encodeAcceptedStatus(
          accepted!.status, readDaemonSettings(settings),
          acceptedAt: DateTime.now().subtract(age)));
}

/// What one run of `atsc services apply` gave: its exit code, its output,
/// the systemctl calls that start, stop or restart a unit, and the local
/// status it left.
typedef Applied = ({
  int code,
  String out,
  String err,
  List<List<String>> changes,
  Map<String, Object?> local,
});

/// Runs `atsc services apply` once on [h], on the real record store, with
/// systemd replaced by a stub that reports every unit active when [active]
/// and inactive otherwise. [gates] sets the post-quantum start-up steps of
/// the client the store opens, when given; [wrap] stands between the run and
/// its store, and [stopAsked] gives the future that asks a run that stays to
/// stop.
Future<Applied> runApply(Host h,
    {bool active = false,
    PqStartupGates? gates,
    RecordStore Function(RecordStore store)? wrap,
    Future<void> Function() stopAsked = askedToStop}) async {
  final StringBuffer out = StringBuffer();
  final StringBuffer err = StringBuffer();
  final List<List<String>> calls = [];
  final int code = await runServices(
    ['apply'],
    ServicesHost(
      settingsPath: h.settings,
      stateDir: h.state,
      records: (String path) {
        final RecordStore store = AtServerRecordStore(
          storagePath: path,
          opener: gates == null
              ? null
              : (_) => h.run.openDevice(h.d, gates: gates, storagePath: path),
        );
        return wrap == null ? store : wrap(store);
      },
      services: SystemctlServiceManager(run: (exe, args) async {
        calls.add(args);
        return ProcessResult(
            0,
            0,
            args.first == 'show'
                ? shownUnits(args, activeState: active ? 'active' : 'inactive')
                : '',
            '');
      }),
      npt: (args) async {},
      root: () => false,
      installedAt: () => null,
      stopAsked: stopAsked,
      out: out,
      err: err,
    ),
  );
  final Map<String, Object?> local =
      (jsonDecode(File('${h.state}/$statusFile').readAsStringSync()) as Map)
          .cast<String, Object?>();
  final List<List<String>> changes = [
    for (final List<String> call in calls)
      if (const {'start', 'stop', 'restart'}.contains(call.first)) call,
  ];
  live('atsc services apply for ${h.d.name} exited $code; changes $changes;'
      ' out: ${_one(out)}; err: ${_one(err)}');
  live('local status: ${_one(jsonEncode(local)).clip(900)}');
  return (
    code: code,
    out: '$out',
    err: '$err',
    changes: changes,
    local: local,
  );
}

/// A [RecordStore] that passes each call to another, and keeps what a run
/// asked of it.
final class ObservedStore implements RecordStore {
  final RecordStore _store;

  /// Whether each read of the configuration record asked for a fresh one, in
  /// the order they were asked for.
  final List<bool> reads = [];

  /// What [watchConfig] answered.
  final Completer<String?> watching = Completer<String?>();

  ObservedStore(this._store);

  @override
  Future<ConfigFetch> readConfig(DaemonSettings settings,
      {bool fresh = false}) {
    reads.add(fresh);
    return _store.readConfig(settings, fresh: fresh);
  }

  @override
  Future<String?> watchConfig(
      DaemonSettings settings, void Function() onChange) async {
    final String? notWatched = await _store.watchConfig(settings, onChange);
    watching.complete(notWatched);
    return notWatched;
  }

  @override
  Future<String?> writeStatus(DaemonSettings settings, String text) =>
      _store.writeStatus(settings, text);

  @override
  Future<String?> sendHeartbeat(DaemonSettings settings, String? statusId) =>
      _store.sendHeartbeat(settings, statusId);

  @override
  Future<void> close() => _store.close();
}

/// A run of `atsc services apply` that stays, in this process, with every
/// unit active.
final class Stay {
  final ObservedStore store;
  final Future<Applied> _ended;
  final Completer<void> _stopAsked;

  Stay._(this.store, this._ended, this._stopAsked);

  /// Starts a run on [h], whose settings say that a run stays, and answers it
  /// once it watches the configuration record and has written the local status
  /// of its first look. The test's end stops it.
  static Future<Stay> start(Host h) async {
    final File local = File('${h.state}/$statusFile');
    String? kept() => local.existsSync() ? local.readAsStringSync() : null;
    final String? before = kept();
    final Completer<ObservedStore> made = Completer<ObservedStore>();
    final Completer<void> stopAsked = Completer<void>();
    final Future<Applied> ended = runApply(
      h,
      active: true,
      wrap: (RecordStore s) {
        final ObservedStore store = ObservedStore(s);
        made.complete(store);
        return store;
      },
      stopAsked: () => stopAsked.future,
    );
    final Future<Never> early = ended
        .then((a) => throw StateError('the run ended before it stayed: $a'));
    final Stay stay =
        Stay._(await Future.any([made.future, early]), ended, stopAsked);
    addTearDown(stay.stop);
    expect(await Future.any([stay.store.watching.future, early]), isNull);
    await Future.any([
      waitUntil('the first look is over', () => kept() != before,
          const Duration(minutes: 1)),
      early,
    ]);
    return stay;
  }

  /// Asks the run to stop as systemd's stop does, and answers what it gave.
  Future<Applied> stop() {
    if (!_stopAsked.isCompleted) _stopAsked.complete();
    return _ended;
  }
}

/// Waits until [done] answers true, at most [within], and answers how long
/// that took.
Future<Duration> waitUntil(
    String what, bool Function() done, Duration within) async {
  final Stopwatch waited = Stopwatch()..start();
  while (!done()) {
    if (waited.elapsed > within) fail('not within $within: $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return waited.elapsed;
}

/// The notifications [c] receives whose key holds [text], undecrypted, from
/// when its monitor is listening until the test ends.
Future<List<AtNotification>> received(AtClient c, String text) async {
  final List<AtNotification> all = [];
  final StreamSubscription<AtNotification> sub = c.notificationService
      .subscribe(regex: RegExp.escape(text), shouldDecrypt: false)
      .listen((AtNotification n) {
    live('${c.getCurrentAtSign()} received ${n.key} from ${n.from}: id ${n.id},'
        ' operation ${n.operation}, encrypted ${n.isEncrypted}, value'
        ' ${'${n.value}'.clip(80)}');
    all.add(n);
  });
  addTearDown(sub.cancel);
  final monitor = (c.notificationService as NotificationServiceImpl).monitor;
  await waitUntil(
      'the monitor is listening',
      () => monitor.currentState == NotificationListenerState.listening,
      const Duration(seconds: 20));
  return all;
}

/// The version of the configuration the local status says is running, or
/// null when it says none is.
int? runningVersion(Map<String, Object?> status) =>
    (status['running'] as Map?)?['version'] as int?;

/// Runs sshnpd from [h]'s settings file until it logs that its start-up is
/// complete, then stops it with SIGTERM; answers the lines it logged.
Future<List<String>> runDaemonStartUp(Host h) async {
  const String startUpComplete = 'Starting heartbeat';
  expect(File('bin/atsc.dart').existsSync(), isTrue,
      reason: 'run from packages/dart/sshnoports');
  final Process daemon = await Process.start(Platform.resolvedExecutable,
      ['bin/atsc.dart', 'sshnpd', '--config', h.settings, '-v']);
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
    live('sshnpd for ${h.d.name} exited'
        ' ${await exited.timeout(const Duration(minutes: 1))}'
        ' after "$startUpComplete"');
  } finally {
    daemon.kill(ProcessSignal.sigkill);
  }
  return lines;
}

/// Runs `supervisorctl` with [args] in the VE's container; answers its
/// output.
Future<String> supervisor(List<String> args) async {
  final Process p = await Process.start(
      'docker', ['exec', _container!, 'supervisorctl', ...args]);
  final StringBuffer out = StringBuffer();
  final List<Future<void>> read = [
    p.stdout.transform(utf8.decoder).forEach(out.write),
    p.stderr.transform(utf8.decoder).forEach(out.write),
  ];
  final int code = await p.exitCode.timeout(const Duration(seconds: 60),
      onTimeout: () {
    p.kill(ProcessSignal.sigkill);
    return -1;
  });
  await Future.wait(read).timeout(const Duration(seconds: 5),
      onTimeout: () => const []);
  live('supervisorctl ${args.join(' ')} exited $code: ${_one(out).clip(600)}');
  return '$out';
}

/// The VE's supervisor program that runs [atsign]'s atServer.
Future<String> atServerProgram(String atsign) async {
  final String status = await supervisor(['status']);
  final Match? m =
      RegExp('^(\\S+_${RegExp.escape(atsign)})\\s', multiLine: true)
          .firstMatch(status);
  expect(m, isNotNull, reason: 'no program for $atsign in: $status');
  return m!.group(1)!;
}

/// Whether [atsign]'s atServer, at the address the atDirectory gives,
/// completes a TLS handshake; the container's published port accepts a TCP
/// connection whether or not the atServer behind it runs.
Future<bool> acceptsConnections(AtRootDomain root, String atsign) async {
  final SecondaryAddress a =
      await CacheableSecondaryAddressFinder(root.rootDomain, root.rootPort)
          .findSecondary(atsign);
  try {
    final SecureSocket s = await SecureSocket.connect(a.host, a.port,
            onBadCertificate: (_) => true,
            timeout: const Duration(seconds: 5))
        .timeout(const Duration(seconds: 10));
    s.destroy();
    live('$atsign at ${a.host}:${a.port} completes a TLS handshake');
    return true;
  } catch (e) {
    live('$atsign at ${a.host}:${a.port} completes no TLS handshake: $e');
    return false;
  }
}

/// Starts [program] if it is stopped and waits until [atsign]'s atServer
/// accepts connections.
Future<void> startAtServer(
    AtRootDomain root, String program, String atsign) async {
  await supervisor(['start', program]);
  for (int i = 0; i < 60; i++) {
    if (await acceptsConnections(root, atsign)) return;
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  fail('$atsign\'s atServer did not accept connections within 60 s');
}

/// The command that has the Atsign [key] is shared with keep [value] as its
/// copy of [key].
String notifyUpdate(String key, String value) =>
    'notify:update:ttr:-1:ccd:true:$key:$value';

/// The command that has the Atsign [key] is shared with remove its copy of
/// [key].
String notifyDelete(String key) => 'notify:delete:$key';

/// Waits until [m]'s atServer holds a copy of the record [name] whose stored
/// value is [data], and expects the copy's ttr to be -1 and its ccd true.
Future<void> awaitCopy(AtClient m, String name, String data) async {
  final Stopwatch waited = Stopwatch()..start();
  Outcome copy;
  do {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    copy = await raw(m, 'config Atsign', 'llookup:all:cached:$name');
    if (!copy.threw && _decodeData(copy)['data'] == data) {
      live('the copy holds the value after ${waited.elapsedMilliseconds} ms');
      final Map<String, dynamic> meta =
          (_decodeData(copy)['metaData'] as Map).cast<String, dynamic>();
      expect(meta['ttr'], -1);
      expect(meta['ccd'], isTrue);
      return;
    }
  } while (waited.elapsed < const Duration(seconds: 20));
  fail('no copy of the value last written within 20 s: $copy');
}

/// Waits until [m]'s atServer holds no copy of the record [name].
Future<void> awaitNoCopy(AtClient m, String name) async {
  final Stopwatch waited = Stopwatch()..start();
  Outcome copy;
  do {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    copy = await raw(m, 'config Atsign', 'llookup:all:cached:$name');
  } while (!copy.threw && waited.elapsed < const Duration(seconds: 20));
  expectNotFound(copy, 'the copy of $name');
  live('the copy is gone after ${waited.elapsedMilliseconds} ms');
}

/// Expects [who], on client [c], to be refused read, update and delete of
/// [key], an own record of [c]'s Atsign, by the atServer and through its
/// own client, using [write] for the client's update.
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
      await raw(c, who, 'update:$name written-by-$who'), 'update', name);
  expectAtServerRefused(await raw(c, who, 'delete:$name'), 'delete', name);
}

/// The `update:json` command that writes [value] at [atKey].
String jsonUpdate(String atKey, String value, {String? sharedWith}) =>
    'update:json:${jsonEncode({
          'atKey': atKey,
          'value': value,
          'sharedWith': sharedWith,
          'metadata': Metadata(),
        })}';

/// Expects a client write of [r]'s configuration, which the config Atsign
/// shares, to be refused for [who] on [c], and the same write, and one of the
/// atServer's copy of the record, sent to its atServer directly; answers what
/// a client delete, and deletes of the record and of its copy sent to the
/// atServer directly, gave.
Future<({Outcome client, Outcome atServer, Outcome copy})>
    attemptConfigChanges(AtClient c, String who, Records r) async {
  final put = await attempt(
      '$who client write ${r.configName}',
      () => c.put(r.config, '{"other":true}',
          putRequestOptions: _remotePut));
  expect(put.threw || put.result == false, isTrue,
      reason: '$who client write was accepted: $put');
  live('REFUSED $who client write: $put');
  final String notOurs = 'sharedBy atsign ${r.configAtsign} should be same as'
      ' current atsign ${r.run.atsign}';
  expectAtServerRefusedWith(
      await raw(c, who, 'update:${r.configName} written-by-$who'), notOurs);
  expectAtServerRefusedWith(
      await raw(
          c, who, jsonUpdate('cached:${r.configName}', 'written-by-$who')),
      notOurs);
  final del = await attempt('$who client delete ${r.configName}',
      () => c.delete(r.config, deleteRequestOptions: _remoteDelete));
  final rm = await raw(c, who, 'delete:${r.configName}');
  final copy = await raw(c, who, 'delete:cached:${r.configName}');
  return (client: del, atServer: rm, copy: copy);
}

/// Activates [atsign] at [posture] on [root], with its files under the
/// run's work directory.
Future<Run> activatedRun(
    Posture posture, String atsign, AtRootDomain root) async {
  final String name = atsign.replaceFirst('@', '');
  final String cram = File('${_env['NOPORTS_VE_CRAM_DIR']}/$name.cram')
      .readAsStringSync()
      .trim();
  final Directory dir = Directory(
      '${_env['NOPORTS_VE_WORK_DIR'] ?? Directory.systemTemp.path}/$name')
    ..createSync(recursive: true);
  final Run run = Run(posture, atsign, cram, dir.path, root);
  await run.activate();
  return run;
}

/// The VE's atDirectory, refused unless it is the VE's host on loopback.
Future<AtRootDomain> veRoot() async {
  final AtRootDomain root = AtRootDomain.parse(_root!);
  final List<InternetAddress> at =
      await InternetAddress.lookup(root.rootDomain);
  if (root.rootDomain != _veHost || at.any((a) => !a.isLoopback)) {
    fail('refusing atDirectory $_root: only $_veHost on loopback');
  }
  return root;
}

/// The config Atsign, playing Control Center's: it publishes one key, at
/// [fleetNamespace], and shares each endpoint's configuration with it.
late Run vault;

/// Another Atsign: it shares records with the endpoints and publishes no key
/// at [fleetNamespace], and no program has used it as an endpoint's Atsign
/// before the test that does.
late Run other;

late AtRootDomain veRootDomain;

/// Runs the suite on the endpoint Atsign `envAtsign` names, of [posture].
/// With [Posture.legacy] nothing publishes a key for a device before it is
/// approved, so the config Atsign shares each configuration under legacy
/// encryption.
void runSuite(Posture posture, String envAtsign) {
  final String? atsign = _env[envAtsign];
  group(posture.name, skip: atsign == null ? '$envAtsign not set' : null, () {
    late Run run;
    late Device endpoint;
    late Device ownPair;
    late Device wide;
    late Device pump;
    late Device bigpump;
    Device? unshared;
    Device? housekeeping;
    Device? unreached;
    late Records e;
    Map<String, Object?>? firstStatus;
    bool statusApplied = false;

    /// The namespaces Control Center publishes the keys of before it approves
    /// a device: the device's own.
    List<String> controlCenter(String name) =>
        run.pq ? [deviceNamespace(name)] : [];

    Future<String> stored(AtClient m, String name) async {
      final o = await raw(m, 'manager', 'llookup:all:$name');
      expect(o.threw, isFalse, reason: 'the manager cannot read $name: $o');
      return '${o.result}';
    }

    /// Waits until the config Atsign's atServer holds a copy of [r]'s status
    /// as the endpoint's atServer stores it.
    Future<void> awaitCopyOfStored(Records r) async {
      final String original = await run.asManager((m) async => _decodeData(
              await raw(m, 'manager', 'llookup:all:${r.statusName}'))['data']
          as String);
      await vault.asManager((m) => awaitCopy(m, r.statusName, original));
    }

    /// Shares [version] with [d] as its configuration from the config
    /// Atsign.
    Future<void> shareConfig(Device d, int version) =>
        vault.asManager((m) async {
          final Records r = Records(run, d);
          final put = await attempt('config Atsign put ${r.configName}',
              () => m.put(r.config, configText(version),
                  putRequestOptions: _remotePut
                    ..sealToNamespace = run.pq ? r.config.namespace : null));
          expect(put.result, isTrue);
        }, legacyShares: !run.pq);

    /// The status the endpoint's atServer holds, read as the config Atsign
    /// past any copy its own atServer keeps.
    Future<String> readStatusAsVault(Records r) =>
        vault.asManager((m) async {
          final v = await attempt(
              'config Atsign get ${r.statusName}',
              () => m.get(r.status,
                  getRequestOptions: _remoteGet..bypassCache = true));
          expect(v.threw, isFalse, reason: 'the config Atsign cannot read it');
          return (v.result as AtValue).value as String;
        });

    /// How often [r]'s status was written, and when it last was, by the
    /// endpoint's atServer.
    Future<({int version, String updatedAt})> statusWritten(Records r) =>
        run.asManager((m) async {
          final meta = await raw(m, 'manager', 'llookup:meta:${r.statusName}');
          expect(meta.threw, isFalse, reason: 'no status: $meta');
          final Map<String, dynamic> data = _decodeData(meta);
          return (
            version: data['version'] as int,
            updatedAt: data['updatedAt'] as String,
          );
        });

    /// Shares [version] on [m], a client of the config Atsign, as [r]'s
    /// configuration, with the metadata that has the endpoint's atServer keep
    /// a copy of it.
    Future<void> putKeptConfig(AtClient m, Records r, int version) async {
      final AtKey key = r.config;
      key.metadata
        ..ttr = -1
        ..ccd = true;
      expect(
          await m.put(key, configText(version),
              putRequestOptions: _remotePut
                ..sealToNamespace = r.config.namespace),
          isTrue);
    }

    void requireStatusTest() {
      if (!statusApplied) {
        fail('no status outcome was recorded by the test before');
      }
    }

    setUpAll(() async {
      run = await activatedRun(posture, atsign!, veRootDomain);
      live('posture ${posture.name}, Atsign $atsign, config Atsign'
          ' ${vault.atsign}, atDirectory $_root');
      endpoint = run.newDevice(endpointGrants);
      ownPair = run.newDevice(endpointGrants);
      wide = run.newDevice((_) => daemonGrants());
      pump = run.deviceNamed('pump', endpointGrants);
      bigpump = run.deviceNamed('bigpump', endpointGrants);
      live('endpoint ${endpoint.name}; sibling with its own namespace'
          ' ${ownPair.name}; sibling with the daemon\'s namespaces only'
          ' ${wide.name}');
      await run.enroll(endpoint, mintFirst: controlCenter(endpoint.name));
      await run.enroll(ownPair, mintFirst: controlCenter(ownPair.name));
      await run.enroll(wide);
      await run.enroll(pump, mintFirst: controlCenter(pump.name));
      await run.enroll(bigpump, mintFirst: controlCenter(bigpump.name));
      if (run.pq) {
        unshared = run.newDevice(endpointGrants);
        live('endpoint the config Atsign shares nothing with:'
            ' ${unshared!.name}');
        await run.enroll(unshared!, mintFirst: controlCenter(unshared!.name));
        housekeeping = run.newDevice(endpointGrants);
        live('endpoint whose store is opened and closed as atsc services'
            ' does: ${housekeeping!.name}');
        await run.enroll(housekeeping!,
            mintFirst: controlCenter(housekeeping!.name));
        unreached = run.newDevice(endpointGrants);
        live('endpoint that runs while the config Atsign\'s atServer is'
            ' down: ${unreached!.name}');
        await run.enroll(unreached!, mintFirst: controlCenter(unreached!.name));
      }
      e = Records(run, endpoint);
      for (final Device d in [
        endpoint,
        ownPair,
        pump,
        bigpump,
        ...[housekeeping, unreached].nonNulls,
      ]) {
        await shareConfig(d, 4);
      }
      for (final Device d in [pump, bigpump]) {
        final Applied a = await runApply(
            Host(run, d, 'suffix', configAtsign: vault.atsign));
        expect(a.code, 0);
        expect(a.local['problems'], isEmpty);
      }
    });

    test(
        'The endpoint reads the configuration its config Atsign shares with'
        ' it', () async {
      final before = await vault.asManager((m) => attempt(
          'config Atsign get ${e.statusName} before the first run',
          () => m.get(e.status, getRequestOptions: _remoteGet)));
      expectNotFound(before, 'a status before the first run');
      final Map<String, dynamic> app = appMetadataOf(await vault.asManager(
          (m) => raw(m, 'config Atsign', 'llookup:meta:${e.configName}')));
      live('configuration appMetadata: $app');
      if (run.pq) {
        expect(app['providerId'], 'at/symmetric/AES/GCM');
        expect(app['ckNs'], e.config.namespace);
      } else {
        expect(app['providerId'], 'legacy');
      }

      final Host h = Host(run, endpoint, 'first', configAtsign: vault.atsign);
      final Applied a = await runApply(h);
      expect(a.code, 0);
      expect(runningVersion(a.local), 4);
      expect(a.changes, [
        ['start', sshnpdUnit]
      ]);
      final ServicesConfig? saved = decodeSavedConfig(
          File('${h.state}/$appliedFile').readAsStringSync(),
          run.settingsFor(endpoint));
      expect(saved?.version, 4);
      firstStatus = sharedPart(a.local);
    });

    test(
        'The config Atsign can read the first status a new endpoint shares,'
        ' without the endpoint online', () async {
      final Map<String, Object?>? first = firstStatus;
      if (first == null) fail('the first run did not record its status');
      expect(AtClientImpl.liveClientsFor(run.atsign), isEmpty);
      final String text = await readStatusAsVault(e);
      live('config Atsign read the first status: $text');
      expect(readPart(text), first);
    });

    test('The status is shared with the config Atsign', () async {
      final Host h = Host(run, endpoint, 'status', configAtsign: vault.atsign);
      final Applied a = await runApply(h);
      expect(a.code, 0);
      await run.asManager((m) async {
        final meta = await raw(m, 'manager', 'llookup:meta:${e.statusName}');
        expect(meta.threw, isFalse, reason: 'no status at ${e.statusName}');
        final app = appMetadataOf(meta);
        live('status appMetadata: $app');
        expect(app['providerId'], 'at/symmetric/AES/GCM');
        expect(app['ns'], e.status.namespace);
      });
      expect(readPart(await readStatusAsVault(e)), sharedPart(a.local));
      statusApplied = true;
    });

    test(
        'An endpoint cannot change or delete the configuration its config'
        ' Atsign shares', () async {
      final String before =
          await vault.asManager((m) => stored(m, e.configName));
      await run.asDevice(endpoint, (c, store) async {
        final deletes = await attemptConfigChanges(c, 'endpoint', e);
        expect(deletes.copy.threw, isFalse,
            reason: 'control: the endpoint may delete its atServer\'s copy');
        final ConfigFetch f =
            await store.readConfig(run.settingsFor(endpoint));
        live('endpoint readConfig after: ${f.runtimeType}'
            '${f is ConfigText ? ' ${f.text}' : ''}');
        expect(f, isA<ConfigText>());
        expect((f as ConfigText).text, _configValue);
      });
      await vault.asManager((m) async {
        expect(await stored(m, e.configName), before);
        final v = await attempt('config Atsign get ${e.configName}',
            () => m.get(e.config, getRequestOptions: _remoteGet));
        expect((v.result as AtValue).value, _configValue);
      });
    });

    for (final (String form, Device Function() sibling, Records Function() of)
        in [
      ('with its own device namespace', () => ownPair, () => e),
      ('wide', () => wide, () => e),
      ('bigpump, beside pump', () => bigpump, () => Records(run, pump)),
      ('pump, beside bigpump', () => pump, () => Records(run, bigpump)),
    ]) {
      group('sibling $form', () {
        late Records e;
        setUp(() => e = of());

        test(
            'Another device on the same Atsign can neither read nor change'
            ' this endpoint\'s configuration', () async {
          final String before =
              await vault.asManager((m) => stored(m, e.configName));
          await run.asDevice(sibling(), (c, _) async {
            final get = await attempt('sibling get ${e.configName}',
                () => c.get(e.config, getRequestOptions: _remoteGet));
            expectClientCallRefused(get, 'sibling get of the configuration');
            expectAtServerRefused(
                await raw(
                    c,
                    'sibling',
                    'lookup:${e.config.key}.${e.config.namespace}'
                        '${vault.atsign}'),
                'lookup',
                e.configName);
            final deletes = await attemptConfigChanges(c, 'sibling', e);
            expectAtServerRefused(deletes.client, 'delete', e.configName);
            expectAtServerRefused(deletes.atServer, 'delete', e.configName);
            expectAtServerRefused(
                deletes.copy, 'delete', 'cached:${e.configName}');
            if (sibling() != wide) {
              final own = Records(run, sibling());
              final v = await attempt(
                  'control: sibling get its own ${own.configName}',
                  () => c.get(own.config, getRequestOptions: _remoteGet));
              expect((v.result as AtValue?)?.value, _configValue);
            }
          });
          await vault.asManager((m) async {
            expect(await stored(m, e.configName), before);
          });
          await run.asDevice(e.d, (_, store) async {
            final ConfigFetch f =
                await store.readConfig(run.settingsFor(e.d));
            expect(f, isA<ConfigText>());
            expect((f as ConfigText).text, _configValue);
          });
        });

        test(
            'Another device on the same Atsign cannot change this endpoint\'s'
            ' status', () async {
          requireStatusTest();
          final String before =
              await run.asManager((m) => stored(m, e.statusName));
          await run.asDevice(sibling(), (c, store) async {
            await expectRefusedAll(
                c,
                'sibling',
                e.status,
                () => shareStatus(
                    store, run.settingsFor(e.d), '{"other":true}'));
          });
          await run.asManager((m) async {
            expect(await stored(m, e.statusName), before);
          });
        });

        test(
            'Another device on the same Atsign cannot replace or remove the'
            ' config Atsign\'s copy of this endpoint\'s status', () async {
          requireStatusTest();
          final String byEndpoint = 'by-endpoint-beside-${sibling().name}';
          final String siblings =
              '${vault.atsign}:after.${sibling().name}.sshnp${run.atsign}';
          final String real = await readStatusAsVault(e);

          await run.asDevice(e.d, (c, _) async {
            final o = await raw(c, 'control: endpoint',
                notifyUpdate(e.statusName, byEndpoint));
            expect(o.threw, isFalse, reason: 'control: $o');
          });
          final String before = await vault.asManager((m) async {
            await awaitCopy(m, e.statusName, byEndpoint);
            return stored(m, 'cached:${e.statusName}');
          });
          await run.asDevice(sibling(), (c, _) async {
            expectAtServerRefused(
                await raw(c, 'sibling',
                    notifyUpdate(e.statusName, 'notified-by-sibling')),
                'notify',
                e.statusName);
            expectAtServerRefused(
                await raw(c, 'sibling', notifyDelete(e.statusName)),
                'notify',
                e.statusName);
            final o = await raw(c, 'control: sibling',
                notifyUpdate(siblings, 'notified-by-sibling'));
            expect(o.threw, isFalse, reason: 'control: $o');
          });
          await vault.asManager((m) async {
            // NOTE notifications to one Atsign arrive in the order they were
            // sent, so the sibling's last one shows the ones before have had
            // their effect, if any.
            await awaitCopy(m, siblings, 'notified-by-sibling');
            expect(await stored(m, 'cached:${e.statusName}'), before);
          });
          await run.asDevice(e.d,
              (_, store) => shareStatus(store, run.settingsFor(e.d), real));
          await awaitCopyOfStored(e);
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
            final listing = await scanAll(c, 'sibling');
            live('sibling scan: ${listing.length} keys,'
                ' e.g. ${listing.take(4).toList()}');
            expect(listing, isNotEmpty, reason: 'denominator');
            expect(listing, isNot(contains(e.statusName)));
          });
        });

        test('a sibling\'s listing shows no record of the endpoint\'s but'
            ' its public key',
            () async {
          requireStatusTest();
          await run.asDevice(sibling(), (c, _) async {
            final listing = await scanAll(c, 'sibling');
            final RegExp name = RegExp('(?<![a-z0-9_-])${e.d.name}');
            final naming = [
              for (final k in listing)
                if (k.toLowerCase().contains(name)) k,
            ];
            final hits = [
              for (final k in naming)
                if (!k.startsWith('public:')) k,
            ];
            live('sibling scan: ${listing.length} keys; naming the endpoint:'
                ' $naming; of those not public: $hits');
            expect(listing, isNotEmpty, reason: 'denominator');
            expect(hits, isEmpty);
          });
          await run.asManager((m) async {
            final hits = (await scanAll(m, 'manager'))
                .where((k) => k.contains(e.d.name))
                .toList();
            live('control: the manager\'s scan names the endpoint in $hits');
            expect(hits, contains(e.statusName));
          });
        });
      });
    }

    group('where the configuration comes from',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      Future<Applied> applyAsUnshared(String label) async {
        final Records r = Records(run, unshared!);
        final shared = await vault.asManager((m) => raw(
            m, 'config Atsign', 'llookup:${r.configName}'));
        expectNotFound(shared, 'a configuration the config Atsign shares');
        final Applied a = await runApply(
            Host(run, unshared!, label, configAtsign: vault.atsign));
        expect(a.code, 0);
        expect(a.local['running'], isNull,
            reason: 'a configuration is running');
        expect(a.changes, [
          ['start', sshnpdUnit]
        ]);
        expect(a.out, contains('Configuration: none yet'));
        return a;
      }

      test('A configuration another Atsign shares is not read', () async {
        final Records hub = Records(run, unshared!, configAtsign: other.atsign);
        await other.asManager((m) async {
          final put = await attempt(
              'another Atsign put ${hub.configName}',
              () => m.put(hub.config, configText(8),
                  putRequestOptions: _remotePut
                    ..sealToNamespace = hub.config.namespace));
          expect(put.result, isTrue);
        });
        await run.asDevice(unshared!, (c, _) async {
          final v = await attempt('control: endpoint get ${hub.configName}',
              () => c.get(hub.config, getRequestOptions: _remoteGet));
          expect((v.result as AtValue?)?.value, configText(8),
              reason: 'control: the endpoint cannot read the record');
        });
        await applyAsUnshared('another-sharer');
      });

      test(
          'The configuration comes from the config Atsign, whatever the'
          ' policy Atsign is', () async {
        final Records policy =
            Records(run, endpoint, configAtsign: other.atsign);
        await other.asManager((m) async {
          final put = await attempt(
              'policy Atsign put ${policy.configName}',
              () => m.put(policy.config, configText(7),
                  putRequestOptions: _remotePut
                    ..sealToNamespace = policy.config.namespace));
          expect(put.result, isTrue);
        });
        await run.asDevice(endpoint, (c, _) async {
          final v = await attempt('control: endpoint get ${policy.configName}',
              () => c.get(policy.config, getRequestOptions: _remoteGet));
          expect((v.result as AtValue?)?.value, configText(7),
              reason: 'control: the endpoint cannot read the record');
        });
        final Host h = Host(run, endpoint, 'policy',
            configAtsign: vault.atsign, policy: other.atsign);
        expect(File(h.settings).readAsStringSync(),
            contains('policy: "${other.atsign}"'));
        final Applied a = await runApply(h);
        expect(a.code, 0);
        expect(runningVersion(a.local), 4);
      });
    });

    group('keys', skip: posture == Posture.pqActive ? null : 'pqActive only',
        () {
      test(
          'The endpoint\'s status is sealed to the key its config Atsign'
          ' published, and the next run cuts no new key', () async {
        final Device d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        final Records r = Records(run, d);
        final String ns = deviceNamespace(d.name);
        final List<String> fleetKids = await vault.asManager((m) async {
          expectNotFound(
              await raw(m, 'config Atsign',
                  'llookup:public:__nskey.$ns${vault.atsign}'),
              'a key of the config Atsign for the device');
          final fleet = await raw(m, 'config Atsign',
              'llookup:public:__nskey.$fleetNamespace${vault.atsign}');
          expect(fleet.threw, isFalse, reason: 'no key at $fleetNamespace');
          return kidsOf('${fleet.result}');
        });
        live('the config Atsign\'s key at $fleetNamespace has kids $fleetKids');
        expect(fleetKids, isNotEmpty);
        Future<List<String>> contentKeys() => run.asManager((m) async => [
              for (final String k in await scanAll(m, 'manager'))
                if (k.contains('.__ck.$ns')) k,
            ]..sort());
        Future<Map<String, dynamic>> statusMeta() => run.asManager(
            (m) async => appMetadataOf(
                await raw(m, 'manager', 'llookup:meta:${r.statusName}')));

        expect(await contentKeys(), isEmpty);
        final Host h = Host(run, d, 'sealed', configAtsign: vault.atsign);
        final Applied first = await runApply(h);
        expect(first.code, 0);
        final List<String> afterFirst = await contentKeys();
        final Map<String, dynamic> metaFirst = await statusMeta();
        live('content keys after the first run: $afterFirst;'
            ' status appMetadata: $metaFirst');
        final String kid = metaFirst['ckKid'] as String;
        expect(afterFirst, [
          '${vault.atsign}:$kid.__ck.$ns${run.atsign}',
          '$kid.__ck.$ns${run.atsign}',
        ]..sort());
        expect(metaFirst['ckNs'], ns);
        final Map<String, Map<String, dynamic>> conveyances =
            await run.asManager((m) async => {
                  for (final String k in afterFirst)
                    k: appMetadataOf(
                        await raw(m, 'manager', 'llookup:meta:$k')),
                });
        conveyances.forEach((k, app) => live('$k appMetadata: $app'));
        final Map<String, dynamic> toVault =
            conveyances['${vault.atsign}:$kid.__ck.$ns${run.atsign}']!;
        final Map<String, dynamic> own =
            conveyances['$kid.__ck.$ns${run.atsign}']!;
        expect(toVault['ns'], fleetNamespace);
        expect(fleetKids, contains(toVault['nskeyKid']));
        expect(own['ns'], ns);
        expect(readPart(await readStatusAsVault(r)), sharedPart(first.local));

        // NOTE an unchanged run shares no status while a recent one is kept.
        File('${h.state}/$acceptedFile').deleteSync();
        final Applied second = await runApply(h);
        expect(second.code, 0);
        final List<String> afterSecond = await contentKeys();
        final Map<String, dynamic> metaSecond = await statusMeta();
        live('content keys after the second run: $afterSecond;'
            ' status appMetadata: $metaSecond');
        expect(afterSecond, afterFirst);
        expect(metaSecond['ckKid'], kid);
        final Map<String, Object?> read = readPart(await readStatusAsVault(r));
        expect(read, sharedPart(second.local));
        expect(read, isNot(sharedPart(first.local)));
      });

      test('The endpoint\'s own key is still the one Control Center published',
          () async {
        final Device d = run.newDevice(endpointGrants);
        final String deviceEnid =
            await run.enroll(d, mintFirst: controlCenter(d.name));
        final String key =
            'public:__nskey.${deviceNamespace(d.name)}${run.atsign}';
        late String approverEnid;
        Future<String> published() => run.asManager((m) async {
              approverEnid = m.enrollmentId!;
              final Outcome o = await raw(m, 'manager', 'llookup:$key');
              expect(o.threw, isFalse, reason: 'nothing at $key');
              return '${o.result}';
            });

        final String before = await published();
        expect(signersOf(before).toSet(), {approverEnid},
            reason: 'signed by ${signersOf(before)}, not by the approver'
                ' $approverEnid; the device is $deviceEnid');
        await shareConfig(d, 4);

        final Host h = Host(run, d, 'own-key', configAtsign: vault.atsign);
        final LogTee tee = teeLogs();
        expect((await runApply(h)).code, 0);
        final List<String> daemon = await runDaemonStartUp(h);
        expect((await runApply(h)).code, 0);

        bool mints(String l) =>
            l.contains('before minting') || l.contains('Conveyed the');
        final List<String> daemonMints = daemon.where(mints).toList();
        final List<String> fleetMints = [
          for (final l in daemonMints)
            if (l.contains(fleetNamespace)) l,
        ];
        live('sshnpd mint lines: ${daemonMints.length}, naming'
            ' $fleetNamespace: ${fleetMints.length}'
            '${daemonMints.isEmpty ? '' : ' e.g. ${daemonMints.first}'}');
        expect(daemon, contains(contains('Starting heartbeat')),
            reason: 'control: sshnpd started');
        expect(fleetMints, isEmpty);
        expect(tee.saying('was not shared'), isEmpty);

        final String after = await published();
        live('advertisement byte for byte the same: ${after == before}');
        expect(after, before,
            reason: 'a program on the device changed the published key');
      });

      test('atsc services and sshnpd make the endpoint\'s keys alike',
          () async {
        final Device d = other.newDevice(endpointGrants);
        final String deviceEnid =
            await other.enroll(d,
                mintFirst: [deviceNamespace(d.name)], seed: false);
        const String kems = 'ml-kem-1024';
        final List<String> daemonNamespaces = daemonGrants().keys.toList();
        Future<Map<String, String>> published() => other.asManager((m) async {
              final Map<String, String> found = {};
              for (final String k in await scanAll(m, 'manager')) {
                for (final String ns in daemonNamespaces) {
                  if (k == 'public:__nskey.$ns${other.atsign}') {
                    final o = await raw(m, 'manager', 'llookup:$k');
                    found[ns] = '${o.result}';
                  }
                }
              }
              return found;
            });
        expect(await published(), isEmpty,
            reason: 'a program has made keys for the daemon already');
        final String deviceKey = await other.asManager((m) async =>
            '${(await raw(m, 'manager', 'llookup:public:__nskey.'
                '${deviceNamespace(d.name)}${other.atsign}')).result}');
        expect(algorithmsOf(deviceKey), _kems,
            reason: 'control: the key the manager made uses other algorithms'
                ' than the settings name');

        final Host h =
            Host(other, d, 'alike', configAtsign: vault.atsign, kems: kems);
        expect(readDaemonSettings(h.settings).kems,
            PostQuantumOptions.parseKems(kems));
        expect((await runApply(h)).code, 0);
        final Map<String, String> made = await published();
        for (final MapEntry(key: ns, value: ad) in made.entries) {
          live('atsc services published $ns: algorithms ${algorithmsOf(ad)},'
              ' signed by ${signersOf(ad)}');
        }
        expect(made.keys.toSet(), daemonNamespaces.toSet());
        for (final String ad in made.values) {
          expect(signersOf(ad).toSet(), {deviceEnid});
          expect(algorithmsOf(ad), PostQuantumOptions.parseKems(kems));
        }

        final List<String> daemon = await runDaemonStartUp(h);
        final List<String> remade = [
          for (final String l in daemon)
            for (final String ns in daemonNamespaces)
              if (l.contains('The roster for $ns before minting') ||
                  l.contains('Conveyed the $ns private'))
                l,
        ];
        live('sshnpd lines making a key for the daemon\'s namespaces:'
            ' $remade');
        expect(daemon, contains(contains('Starting heartbeat')),
            reason: 'control: sshnpd started');
        expect(remade, isEmpty);
        expect(await published(), made);
      });
    });

    group('status that cannot be shared',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test('The endpoint never writes its status under legacy encryption',
          () async {
        final Device d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        final Records r = Records(run, d, configAtsign: other.atsign);
        final List<String> covering = [
          deviceNamespace(d.name),
          fleetNamespace,
          'atsc',
        ];
        Future<List<String>> keysOfOther() => other.asManager((m) async => [
              for (final String k in await scanAll(m, 'another Atsign'))
                if (k.startsWith('public:__nskey.')) k,
            ]..sort());
        final List<String> before = await keysOfOther();
        live('keys the other Atsign publishes: $before');
        for (final String ns in covering) {
          expect(before, isNot(contains('public:__nskey.$ns${other.atsign}')));
        }
        expect(before, isNotEmpty, reason: 'denominator');

        final Host h = Host(run, d, 'no-key', configAtsign: other.atsign);
        expect(readDaemonSettings(h.settings).allowLegacyEncryption, isTrue);
        final LogTee tee = teeLogs();
        final Stopwatch took = Stopwatch()..start();
        final Applied a = await runApply(h);
        took.stop();
        live('apply took ${took.elapsedMilliseconds} ms');
        final String said =
            'The status was not shared in this run: Exception: ${other.atsign}'
            ' has no published nskey for "${deviceNamespace(d.name)}"';
        expect(a.code, 0);
        expect(took.elapsed, lessThan(const Duration(seconds: 20)),
            reason: 'apply waited for a key: ${took.elapsed}');
        expect(a.local['problems'], contains(startsWith(said)));
        expect(a.out, contains('Problem: $said'));
        expect(tee.saying(said), isNotEmpty);
        await run.asManager((m) async => expectNotFound(
            await raw(m, 'manager', 'llookup:meta:${r.statusName}'),
            'a status'));
        expect(await keysOfOther(), before);
      });

      test(
          'A new endpoint that does not hold its configuration\'s key starts'
          ' nothing, and says why', () async {
        final Device u = run.newDevice(endpointGrants);
        live('endpoint enrolled with legacy key exchange, so its enrollment'
            ' is given no namespace key: ${u.name}');
        // NOTE the asks are off so no holder of the namespace's key answers
        await run.enroll(u,
            mintFirst: controlCenter(u.name),
            seed: false,
            gates: withoutAsks,
            keyExchange: EnrollmentKeyExchangeMode.legacy);
        final Records r = Records(run, u);
        await shareConfig(u, 5);
        final Host h = Host(run, u, 'unkeyed', configAtsign: vault.atsign);
        final Applied a = await runApply(h, gates: withoutAsks);
        expect(a.code, 0);
        expect(a.changes, isEmpty);
        expect(a.local['running'], isNull);
        expect(a.local['configUnreadable'], 'missingKey');
        final Map<String, Object?> shared = readPart(await readStatusAsVault(r));
        expect(shared, sharedPart(a.local));
      });
    });

    group('the store as atsc services opens it',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test('A run lets its Atsign\'s key housekeeping finish before it stops',
          () async {
        final Device h = housekeeping!;
        final DaemonSettings settings = run.settingsFor(h);
        final LogTee tee = teeLogs();
        final String stoppedLine = 'PQ startup for ${run.atsign} was stopped';

        Future<StoreClosed> openReadWriteClose(String arm,
            {required bool waits}) async {
          final AtServerRecordStore store =
              AtServerRecordStore(storagePath: run.storageOf(h));
          final int from = tee.records.length;
          final ConfigFetch f = await store.readConfig(settings);
          final w = await attempt(
              '$arm writeStatus',
              () => shareStatus(store, settings, _statusValue(arm)));
          final List<AtClientImpl> clients =
              AtClientImpl.liveClientsFor(run.atsign);
          expect(clients, hasLength(1), reason: '$arm: the store\'s client');
          final bootstrap = clients.single.pqBootstrap!;
          bool complete = false;
          unawaited(bootstrap.startupComplete.then((_) => complete = true));
          await Future<void>.microtask(() {});
          final bool pending = !complete;
          await (waits ? store.close() : clients.single.stop());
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
          production.add(
              await openReadWriteClose('production close $i', waits: true));
          control.add(await openReadWriteClose('control close $i, no wait',
              waits: false));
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

    group('the heartbeat, and a status that has not changed',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      late Device d;
      late Records r;

      /// The key of the heartbeat [d] sends [to].
      String heartbeatKey(String to) =>
          '$to:${heartbeatName(d.name)}${run.atsign}';

      setUpAll(() async {
        d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        await shareConfig(d, 4);
        r = Records(run, d);
      });

      test(
          'The heartbeat reaches the config Atsign unencrypted, from the'
          ' endpoint, with the id of the status it then reads', () async {
        final Host h = Host(run, d, 'heartbeat', configAtsign: vault.atsign);
        await vault.asManager((m) async {
          final List<AtNotification> beats =
              await received(m, heartbeatName(d.name));
          final Applied a = await runApply(h, active: true);
          expect(a.code, 0);
          expect(a.local['problems'], isEmpty);
          await waitUntil('the heartbeat', () => beats.isNotEmpty,
              const Duration(seconds: 20));

          final AtNotification beat = beats.single;
          expect(beat.key, heartbeatKey(vault.atsign));
          expect(heartbeatDevice(beat.key), d.name);
          expect(beat.from, run.atsign);
          expect(beat.to, vault.atsign);
          expect(beat.isEncrypted, isFalse);
          final AtValue status = await m.get(r.status,
              getRequestOptions: _remoteGet..bypassCache = true);
          expect(readPart(status.value as String), sharedPart(a.local));
          expect(beat.value, (jsonDecode(status.value as String) as Map)['id']);
        });
      });

      test(
          'A second run that finds nothing changed writes no status, and sends'
          ' a heartbeat with the same id', () async {
        final Host h = Host(run, d, 'unchanged', configAtsign: vault.atsign);
        await vault.asManager((m) async {
          final List<AtNotification> beats =
              await received(m, heartbeatName(d.name));
          final Applied first = await runApply(h, active: true);
          final written = await statusWritten(r);
          final Applied second = await runApply(h, active: true);
          expect(second.code, 0);
          expect(second.local['problems'], isEmpty);
          expect(second.local['at'], isNot(first.local['at']),
              reason: 'control: the second run made a status of its own');
          expect(await statusWritten(r), written);

          await waitUntil('both heartbeats', () => beats.length > 1,
              const Duration(seconds: 20));
          expect(beats, hasLength(2));
          expect(beats.last.id, isNot(beats.first.id));
          expect(beats.first.value, h.accepted!.id);
          expect(beats.last.value, beats.first.value);
        });
      });

      test('A run that has no accepted status sends a heartbeat with no value',
          () async {
        final Host h = Host(run, d, 'no-value', configAtsign: other.atsign);
        await other.asManager((m) async {
          final List<AtNotification> beats =
              await received(m, heartbeatName(d.name));
          final Applied a = await runApply(h, active: true);
          expect(a.code, 0);
          expect(a.local['problems'], [
            startsWith('The status was not shared in this run: '),
          ]);
          expect(h.accepted, isNull);
          await waitUntil('the heartbeat', () => beats.isNotEmpty,
              const Duration(seconds: 20));
          expect(beats.single.key, heartbeatKey(other.atsign));
          expect(beats.single.from, run.atsign);
          expect(beats.single.value, anyOf(isNull, isEmpty));
        });
      });

      test(
          'atServers that list notify.eph hold no heartbeat after a restart,'
          ' and hold the same notification sent without eph', () async {
        final Host h = Host(run, d, 'not-stored', configAtsign: vault.atsign);
        late final String beat;
        late final String stored;
        await vault.asManager((m) async {
          final List<AtNotification> got =
              await received(m, heartbeatName(d.name));
          expect((await runApply(h, active: true)).code, 0);
          await waitUntil('the heartbeat', () => got.isNotEmpty,
              const Duration(seconds: 20));
          beat = got.single.id;
          stored = await run.asDevice(
              d,
              (c, _) => c.notificationService.send(
                    to: vault.atsign.toAtsign(),
                    idAndNamespace: heartbeatName(d.name),
                    body: 'not-ephemeral',
                    shouldEncrypt: false,
                    expiration: const Duration(minutes: 2),
                  ));
          await waitUntil('the control notification', () => got.length > 1,
              const Duration(seconds: 20));
          expect(got.last.id, stored);
        });

        for (final Run holder in [run, vault]) {
          Future<AtNotification> fetch(String id) =>
              holder.asManager((m) async {
                final o = await attempt('${holder.atsign} fetch $id',
                    () async => m.notificationService.fetch(id));
                return o.result as AtNotification;
              });
          await holder.asManager((m) async {
            final info = await raw(m, holder.atsign, 'info');
            expect('${info.result}', contains('"name":"notify.eph"'));
          });
          // NOTE an atServer holds an ephemeral notification in memory until
          // it expires, so only a restart shows that it was not stored.
          expect((await fetch(beat)).value, isNotNull,
              reason: 'control: the atServer had the heartbeat');
          final String program = await atServerProgram(holder.atsign);
          addTearDown(
              () => startAtServer(veRootDomain, program, holder.atsign));
          expect(await supervisor(['stop', program]), contains('stopped'));
          await startAtServer(veRootDomain, program, holder.atsign);
          expect((await fetch(stored)).value, 'not-ephemeral');
          expect((await fetch(beat)).status, 'NotificationStatus.expired');
        }
      });

      test('An accepted status older than four hours is written again',
          () async {
        final Host h = Host(run, d, 'aged', configAtsign: vault.atsign);
        final Applied first = await runApply(h, active: true);
        final written = await statusWritten(r);
        h.ageAccepted(statusRefresh + const Duration(hours: 1));
        final Applied second = await runApply(h, active: true);
        expect(second.code, 0);
        expect(second.local['problems'], isEmpty);
        final again = await statusWritten(r);
        live('status written $written, then $again');
        expect(again.version, written.version + 1);
        expect(again.updatedAt, isNot(written.updatedAt));
        expect(sameStatusButForTime(jsonEncode(first.local),
            jsonEncode(second.local)), isTrue);
        expect(
            readPart(await readStatusAsVault(r)), sharedPart(second.local));
      });

      test(
          'Once the config Atsign has replaced its key, a status written again'
          ' is sealed to the new one, and the config Atsign reads it',
          () async {
        final Host h = Host(run, d, 'new-key', configAtsign: vault.atsign);
        Future<Object?> sealedTo() => run.asManager((m) async {
              final Object? kid = appMetadataOf(await raw(
                  m, 'manager', 'llookup:meta:${r.statusName}'))['ckKid'];
              return appMetadataOf(await raw(
                  m,
                  'manager',
                  'llookup:meta:${vault.atsign}:$kid.__ck'
                      '.${deviceNamespace(d.name)}${run.atsign}'))['nskeyKid'];
            });
        Future<List<String>> kids(AtClient m) async =>
            kidsOf('${(await raw(m, 'config Atsign', 'llookup:public:__nskey'
                '.$fleetNamespace${vault.atsign}')).result}');
        expect((await runApply(h, active: true)).code, 0);
        final Object? first = await sealedTo();
        late final List<String> before;
        late final List<String> after;
        await vault.asManager((m) async {
          before = await kids(m);
          await NskeyRotation.forClient(m).rotateNamespaceKey(fleetNamespace);
          after = await kids(m);
        });
        live('the config Atsign\'s key at $fleetNamespace had kids $before,'
            ' and has $after; the status was sealed to $first');
        expect(before, contains(first));
        expect(after.toSet().intersection(before.toSet()), isEmpty);

        h.ageAccepted(statusRefresh + const Duration(hours: 1));
        final Applied second = await runApply(h, active: true);
        expect(second.local['problems'], isEmpty);
        expect(after, contains(await sealedTo()));
        expect(
            readPart(await readStatusAsVault(r)), sharedPart(second.local));
      });
    });

    group('a run that stays',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      late Device d;
      late Records r;

      setUpAll(() async {
        d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        r = Records(run, d);
        await vault.asManager((m) => putKeptConfig(m, r, 1));
      });

      test(
          'A configuration the config Atsign writes while a run stays is'
          ' applied in seconds', () async {
        const int writes = 5;
        final Host h =
            Host(run, d, 'stay', configAtsign: vault.atsign, stay: true);
        final Stay stay = await Stay.start(h);
        expect(h.appliedVersion, 1);
        final List<int> tookMs = [];
        await vault.asManager((m) async {
          for (int version = 2; version < 2 + writes; version++) {
            // NOTE a write sooner than the gap after the last read waits for
            // the rest of it, which would be measured too. The part of a second
            // differs so that not every write meets the run just as it wakes.
            await Future<void>.delayed(
                configReadGap + Duration(milliseconds: 170 * version));
            final Stopwatch took = Stopwatch()..start();
            await putKeptConfig(m, r, version);
            final int putMs = took.elapsedMilliseconds;
            await waitUntil('version $version is applied',
                () => h.appliedVersion == version, const Duration(seconds: 10));
            tookMs.add(took.elapsedMilliseconds);
            live('version $version: put took $putMs ms, applied'
                ' ${tookMs.last} ms after the put began');
          }
        });
        live('put to applied, in ms: $tookMs');
        expect(stay.store.reads, [false, for (final _ in tookMs) true]);
        await waitUntil('the last version is reported',
            () => h.reportedVersion == 1 + writes, const Duration(seconds: 30));
        final Applied ended = await stay.stop();
        expect(ended.code, 0);
        expect(ended.changes, isEmpty);
        expect(runningVersion(ended.local), 1 + writes);
        expect(ended.local['problems'], isEmpty);
        expect(readPart(await readStatusAsVault(r)), sharedPart(ended.local));
      });

      test(
          'Neither another Atsign\'s record of the same name nor another'
          ' record of the config Atsign\'s makes a staying run read', () async {
        final Host h =
            Host(run, d, 'strays', configAtsign: vault.atsign, stay: true);
        final Stay stay = await Stay.start(h);
        final List<AtNotification> got = await received(
            AtClientImpl.liveClientsFor(run.atsign).single,
            deviceNamespace(d.name));
        // NOTE a read asked for sooner than this after the last one waits, and
        // could not be told from the one the control asks for.
        await Future<void>.delayed(configReadGap);
        final Records hub = Records(run, d, configAtsign: other.atsign);
        final AtKey note = r.config..key = 'note';
        await other.asManager((m) => putKeptConfig(m, hub, 9));
        await vault.asManager((m) async {
          expect(
              await m.put(note, 'a note',
                  putRequestOptions: _remotePut
                    ..sealToNamespace = note.namespace),
              isTrue);
          await waitUntil(
              'the run\'s client has received both',
              () => {for (final n in got) n.key}
                  .containsAll([hub.configName, '$note']),
              const Duration(seconds: 20));
          await Future<void>.delayed(const Duration(seconds: 3));
          expect(stay.store.reads, [false]);

          final int next = h.appliedVersion! + 1;
          await putKeptConfig(m, r, next);
          await waitUntil('control: the configuration record\'s own does',
              () => h.appliedVersion == next, const Duration(seconds: 10));
          expect(stay.store.reads, [false, true]);
        });
        expect((await stay.stop()).code, 0);
      });

      test(
          'A staying run asked to stop ends within seconds, and the next opens'
          ' the same storage', () async {
        final Host h =
            Host(run, d, 'stopped', configAtsign: vault.atsign, stay: true);
        final Stay stay = await Stay.start(h);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        final Stopwatch took = Stopwatch()..start();
        final Applied ended = await stay.stop();
        live('the run ended ${took.elapsedMilliseconds} ms after it was asked'
            ' to stop');
        expect(ended.code, 0);
        expect(took.elapsed, lessThan(const Duration(seconds: 10)));
        expect(AtClientImpl.liveClientsFor(run.atsign), isEmpty);

        final Stay next = await Stay.start(h);
        final Applied after = await next.stop();
        expect(after.code, 0);
        expect(after.local['problems'], isEmpty);
        expect(runningVersion(after.local), runningVersion(ended.local));
      });
    });

    test('controls: the enrollments allowed each refused operation succeed',
        () async {
      requireStatusTest();
      await run.asDevice(endpoint, (c, store) async {
        final w = await attempt(
            'control: endpoint writeStatus again',
            () => shareStatus(
                store, run.settingsFor(endpoint), _statusValue('again')));
        expect(w.threw, isFalse);
        final get = await attempt('control: endpoint get its status',
            () => c.get(e.status, getRequestOptions: _remoteGet));
        expect(get.threw, isFalse);
        for (final cmd in [
          'llookup:${e.statusName}',
          'update:${e.statusName} control-by-endpoint',
          jsonUpdate('${e.status.key}.${e.status.namespace}${run.atsign}',
              'control-by-endpoint',
              sharedWith: vault.atsign),
        ]) {
          final o = await raw(c, 'control: endpoint', cmd);
          expect(o.threw, isFalse, reason: cmd);
        }
        await vault.asManager((m) async {
          await awaitCopy(m, e.statusName, 'control-by-endpoint');
          final o =
              await raw(c, 'control: endpoint', 'delete:${e.statusName}');
          expect(o.threw, isFalse, reason: 'delete:${e.statusName}');
          await awaitNoCopy(m, e.statusName);

          final kept = await raw(c, 'control: endpoint',
              notifyUpdate(e.statusName, 'notified-by-endpoint'));
          expect(kept.threw, isFalse, reason: 'control: $kept');
          await awaitCopy(m, e.statusName, 'notified-by-endpoint');
          final removed =
              await raw(c, 'control: endpoint', notifyDelete(e.statusName));
          expect(removed.threw, isFalse, reason: 'control: $removed');
          await awaitNoCopy(m, e.statusName);
        });
      });
      await vault.asManager((m) async {
        final put = await attempt(
            'control: config Atsign put ${e.configName}',
            () => m.put(e.config, _configValue,
                putRequestOptions: _remotePut
                  ..sealToNamespace = run.pq ? e.config.namespace : null));
        expect(put.result, isTrue);
        final del = await attempt(
            'control: config Atsign delete ${e.configName}',
            () => m.delete(e.config, deleteRequestOptions: _remoteDelete));
        expect(del.threw, isFalse);
        for (final cmd in [
          'update:${e.configName} control-by-config-atsign',
          'llookup:${e.configName}',
          'delete:${e.configName}',
        ]) {
          final o = await raw(m, 'control: config Atsign', cmd);
          expect(o.threw, isFalse, reason: cmd);
        }
      }, legacyShares: !run.pq);
    });

    group('the config Atsign cannot be reached',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test(
          'When the configuration cannot be read, the endpoint carries on and'
          ' the next run tries again', () async {
        final Device v = unreached!;
        final Records r = Records(run, v);
        final Host h = Host(run, v, 'unreached', configAtsign: vault.atsign);
        final Applied first = await runApply(h);
        expect(first.code, 0);
        expect(runningVersion(first.local), 4);

        await run.asManager((m) async => expectNotFound(
            await raw(m, 'manager', 'llookup:cached:${r.configName}'),
            'a copy of the configuration on the endpoint\'s atServer'));
        final written = await statusWritten(r);

        final String program = await atServerProgram(vault.atsign);
        expect(await acceptsConnections(veRootDomain, vault.atsign), isTrue,
            reason: 'control: the config Atsign\'s atServer is up');
        addTearDown(() => startAtServer(veRootDomain, program, vault.atsign));
        expect(await supervisor(['stop', program]), contains('stopped'));
        expect(await acceptsConnections(veRootDomain, vault.atsign), isFalse);

        final LogTee tee = teeLogs();
        final Applied a = await runApply(h, active: true);
        final List<String> problems = tee.saying(' in this run: ');
        live('journal: $problems');
        final after = await statusWritten(r);
        await startAtServer(veRootDomain, program, vault.atsign);

        expect(a.code, 0);
        expect(a.changes, isEmpty);
        expect(runningVersion(a.local), 4);
        expect(a.local['configUnreadable'], 'other');
        expect(problems, [
          allOf(startsWith('The configuration could not be read in this run: '),
              contains('Connection refused')),
          startsWith('The status was not shared in this run: '),
        ]);
        expect(a.out, contains('Problem: The configuration could not be read'
            ' in this run: '));
        expect(a.out,
            contains('Problem: The status was not shared in this run: '));
        expect(after, written, reason: 'a status was shared');

        final Applied next = await runApply(h, active: true);
        expect(next.code, 0);
        expect(next.local['problems'], isEmpty);
        expect(next.local, isNot(contains('configUnreadable')));
        expect(readPart(await readStatusAsVault(r)), sharedPart(next.local));
      });

      test(
          'A fresh read of the configuration is not answered from the copy the'
          ' endpoint\'s atServer keeps, and any other read is', () async {
        final Device d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        await vault.asManager((m) => putKeptConfig(m, Records(run, d), 4));
        final DaemonSettings settings = run.settingsFor(d);

        await run.asDevice(d, (_, store) async {
          Future<ConfigFetch> read({required bool fresh}) async {
            final ConfigFetch f =
                await store.readConfig(settings, fresh: fresh);
            live('read, fresh $fresh: ${switch (f) {
              ConfigText(:final text) => text,
              RecordReadFailed(:final reason) => _one(reason),
              NoConfigRecord() => 'no record',
            }}');
            return f;
          }

          final Matcher version4 =
              isA<ConfigText>().having((f) => f.text, 'text', configText(4));
          expect(await read(fresh: true), version4);

          final String program = await atServerProgram(vault.atsign);
          addTearDown(() => startAtServer(veRootDomain, program, vault.atsign));
          expect(await supervisor(['stop', program]), contains('stopped'));
          expect(await acceptsConnections(veRootDomain, vault.atsign), isFalse);
          expect(await read(fresh: false), version4);
          expect(await read(fresh: true), isA<RecordReadFailed>());

          await startAtServer(veRootDomain, program, vault.atsign);
          expect(await read(fresh: true), version4,
              reason: 'control: only the config Atsign\'s atServer was'
                  ' missing');
        });
      });

      test(
          'When the configuration cannot be read, the endpoint carries on: the'
          ' atDirectory does not list the config Atsign', () async {
        const String unlisted = '@not_in_this_atdirectory';
        await expectLater(run.finder.findSecondary(unlisted),
            throwsA(isA<SecondaryNotFoundException>()),
            reason: 'control: the atDirectory lists it');
        final Host h = Host(run, ownPair, 'unlisted', configAtsign: unlisted);
        final String saved =
            '{"atsign":"${run.atsign}","device":"${ownPair.name}",'
            '"configAtsign":"$unlisted","config":${configText(4)}}';
        final File applied = File('${h.state}/$appliedFile')
          ..writeAsStringSync(saved);

        final Applied kept = await runApply(h, active: true);
        expect(kept.code, 0);
        expect(kept.changes, isEmpty);
        expect(runningVersion(kept.local), 4);
        expect(kept.local['configUnreadable'], 'other');
        expect(kept.local['problems'], [
          allOf(startsWith('The configuration could not be read in this run: '),
              contains('No entry in atDirectory')),
          startsWith('The status was not shared in this run: '),
        ]);
        expect(applied.readAsStringSync(), saved);

        applied.deleteSync();
        final Applied none = await runApply(h);
        expect(none.code, 0);
        expect(none.changes, isEmpty, reason: 'sshnpd was started');
        expect(none.local['running'], isNull);
        expect(none.local['configUnreadable'], 'other');
      });
    });

    group('the endpoint\'s atServer cannot be reached',
        skip: posture == Posture.pqActive ? null : 'pqActive only', () {
      test(
          'The config Atsign reads the last status while the endpoint\'s'
          ' atServer cannot be reached', () async {
        final Device d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        final Records r = Records(run, d);
        final Host h = Host(run, d, 'copied', configAtsign: vault.atsign);

        // NOTE the config Atsign looks nothing up before the atServer stops,
        // so only a notification can have made a copy.
        Future<Map<String, Object?>> applyAndAwaitCopy() async {
          // NOTE an unchanged run shares no status while a recent one is kept.
          final File accepted = File('${h.state}/$acceptedFile');
          if (accepted.existsSync()) accepted.deleteSync();
          final Applied a = await runApply(h);
          expect(a.code, 0);
          expect(a.local['problems'], isEmpty);
          await awaitCopyOfStored(r);
          return sharedPart(a.local);
        }

        final Map<String, Object?> first = await applyAndAwaitCopy();
        final Map<String, Object?> second = await applyAndAwaitCopy();
        expect(second, isNot(first), reason: 'the two runs share one status');

        final String program = await atServerProgram(run.atsign);
        expect(await acceptsConnections(veRootDomain, run.atsign), isTrue,
            reason: 'control: the endpoint\'s atServer is up');
        addTearDown(() => startAtServer(veRootDomain, program, run.atsign));
        expect(await supervisor(['stop', program]), contains('stopped'));
        expect(await acceptsConnections(veRootDomain, run.atsign), isFalse);

        await vault.asManager((m) async {
          final listing = [
            for (final String k in await scanAll(m, 'config Atsign'))
              if (k.contains(d.name)) k,
          ]..sort();
          live('the config Atsign\'s atServer holds, for ${d.name}: $listing');
          expect(listing, contains('cached:${r.statusName}'));
        });

        Future<Outcome> timedRead(
                String form, AtKey key, GetRequestOptions options) =>
            vault.asManager((m) async {
              final Stopwatch took = Stopwatch()..start();
              final o = await attempt(
                  'new client of the config Atsign, $form: get $key',
                  () => m
                      .get(key, getRequestOptions: options)
                      .timeout(const Duration(seconds: 10)));
              live('$form took ${took.elapsedMilliseconds} ms');
              return o;
            });

        for (final (String form, AtKey key) in [
          ('key marked cached', r.status..metadata.isCached = true),
          ('key not marked cached', r.status),
        ]) {
          final v = await timedRead(form, key, _remoteGet);
          expect(v.threw, isFalse, reason: '$form: $v');
          expect(readPart((v.result as AtValue).value as String), second,
              reason: form);
        }
        final past = await timedRead(
            'control: past the copy', r.status, _remoteGet..bypassCache = true);
        expect(past.threw, isTrue,
            reason: 'control: the endpoint\'s atServer answered');
        expect('${past.error}', contains('Connection failed to ${run.atsign}'));

        final Records never = Records(run, run.newDevice(endpointGrants));
        final none = await timedRead('no copy, key marked cached',
            never.status..metadata.isCached = true, _remoteGet);
        expect(none.error, isA<AtKeyNotFoundException>(),
            reason: 'a status never written: $none');
      });

      test(
          'A run that cannot reach the endpoint\'s atServer does not stay, and'
          ' the next one works', () async {
        final Device d = run.newDevice(endpointGrants);
        await run.enroll(d, mintFirst: controlCenter(d.name));
        await vault.asManager((m) => putKeptConfig(m, Records(run, d), 4));
        final Host h =
            Host(run, d, 'cut-off', configAtsign: vault.atsign, stay: true);
        expect((await (await Stay.start(h)).stop()).code, 0);

        final String program = await atServerProgram(run.atsign);
        addTearDown(() => startAtServer(veRootDomain, program, run.atsign));
        expect(await supervisor(['stop', program]), contains('stopped'));
        expect(await acceptsConnections(veRootDomain, run.atsign), isFalse);

        final LogTee tee = teeLogs();
        final Stopwatch took = Stopwatch()..start();
        final Applied a = await runApply(h,
            active: true, stopAsked: () => Completer<void>().future);
        live('the run ended by itself after ${took.elapsedMilliseconds} ms');
        expect(a.code, 0);
        expect(took.elapsed, lessThan(const Duration(minutes: 1)));
        expect(tee.saying('The run does not stay, because the configuration'
            ' cannot be watched: '), hasLength(1));
        expect(runningVersion(a.local), 4);
        expect(a.local['configUnreadable'], 'other');
        expect(a.local['problems'], [
          startsWith('The configuration could not be read in this run: '),
          startsWith('The status was not shared in this run: '),
          startsWith('The heartbeat was not sent to ${vault.atsign} in this'
              ' run: '),
        ]);

        await startAtServer(veRootDomain, program, run.atsign);
        final Applied next = await (await Stay.start(h)).stop();
        expect(next.code, 0);
        expect(next.local['problems'], isEmpty);
        expect(next.local, isNot(contains('configUnreadable')));
      });
    });
  });
}

void main() {
  group('atsc services records on a live atServer', skip: _skip, () {
    setUpAll(() async {
      veRootDomain = await veRoot();
      AtSignLogger.root_level = 'warning';
      vault =
          await activatedRun(Posture.pqActive, _configAtsign!, veRootDomain);
      other = await activatedRun(Posture.pqActive, _otherAtsign!, veRootDomain);
      await vault.asManager((m) async {
        final r = await m.ensureReachable(fleetNamespace);
        live('config Atsign ensureReachable($fleetNamespace):'
            ' ${r.outcome.name}, holdsPrivate ${r.holdsPrivate}');
        expect(r.isReachable, isTrue);
      });
    });
    runSuite(Posture.pqActive, 'NOPORTS_VE_PQ_ATSIGN');
    runSuite(Posture.legacy, 'NOPORTS_VE_LEGACY_ATSIGN');
  });
}
