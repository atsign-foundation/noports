import 'dart:convert';

import 'checker.dart';
import 'limits.dart';
import 'problem.dart';

/// How a service is doing.
enum ServiceState {
  /// Running.
  running,

  /// Refused a start, stop or restart, or configured on and either not running
  /// or recently restarted.
  failing,

  /// Configured off.
  off,
}

/// Why an endpoint could not read the configuration stored for it.
enum ConfigUnreadable {
  /// The endpoint's enrollment does not hold the key the configuration is
  /// sealed with. Some endpoints are never given it, so waiting may not help.
  missingKey,

  /// The read failed for another reason, which the endpoint keeps to itself.
  other,
}

/// The configuration an endpoint is running, and the state of what it runs.
final class RunningConfig {
  /// The version of the configuration in force.
  final int version;

  /// The endpoint's own daemon.
  final ServiceStatus sshnpd;

  /// The tunnels of the configuration in force.
  final List<TunnelStatus> tunnels;

  /// Creates a running-configuration record; [tunnels] is copied.
  RunningConfig({
    required this.version,
    required this.sshnpd,
    List<TunnelStatus> tunnels = const [],
  }) : tunnels = List.unmodifiable(tunnels);

  /// The record as a JSON map.
  Map<String, Object?> _toJson() => {
    'version': version,
    'sshnpd': sshnpd._toJson(),
    'tunnels': [for (final t in tunnels) t._toJson()],
  };
}

/// A configuration the endpoint read and refused.
final class TurnedDown {
  /// The version of the refused configuration, or null when none could be read.
  final int? version;

  /// Why it was refused, as plain text of at most [maxReasonCharacters].
  final String reason;

  /// Creates a record; a [reason] over [maxReasonCharacters] is cut there, on
  /// a code point boundary.
  TurnedDown({this.version, required String reason}) : reason = _cut(reason);

  static String _cut(String reason) {
    final runes = reason.runes;
    return runes.length <= maxReasonCharacters
        ? reason
        : String.fromCharCodes(runes.take(maxReasonCharacters));
  }

  /// The record as a JSON map.
  Map<String, Object?> _toJson() => {'version': version, 'reason': reason};
}

/// The state of the endpoint's own daemon.
final class ServiceStatus {
  /// How the service is doing.
  final ServiceState state;

  /// How many restarts have been seen in total.
  final int restarts;

  /// Creates a service status.
  const ServiceStatus({required this.state, required this.restarts});

  /// The status as a JSON map.
  Map<String, Object?> _toJson() => {'state': state.name, 'restarts': restarts};
}

/// The state of one tunnel.
final class TunnelStatus {
  /// The name of a tunnel in the running configuration.
  final String name;

  /// How the tunnel is doing.
  final ServiceState state;

  /// How many restarts have been seen in total.
  final int restarts;

  /// Creates a tunnel status.
  const TunnelStatus({
    required this.name,
    required this.state,
    required this.restarts,
  });

  /// The status as a JSON map.
  Map<String, Object?> _toJson() => {
    'name': name,
    'state': state.name,
    'restarts': restarts,
  };
}

/// What an endpoint reports about itself after a run.
final class ServicesStatus {
  /// The schema this status is written in.
  final int schema;

  /// When the run made the status, in UTC.
  final DateTime at;

  /// What names this writing of the status, as [isStatusId] has it; null when
  /// it has not been written, or its writer gives it none.
  final String? id;

  /// The configuration schemas the endpoint reads, lowest first.
  final List<int> readsSchemas;

  /// The version of the NoPorts package installed on the endpoint, as the
  /// endpoint reports it.
  final String packageVersion;

  /// When the NoPorts package was last installed, upgraded or reinstalled, in
  /// UTC; null when the endpoint does not know.
  final DateTime? packageInstalledAt;

  /// The configuration in force with the state of its daemon and tunnels;
  /// null when none has been accepted yet.
  final RunningConfig? running;

  /// The configuration read this run and refused; null once one is accepted.
  final TurnedDown? turnedDown;

  /// Why this run could not read the stored configuration; null when it read
  /// it, when none is stored, and when the key is absent from the text.
  final ConfigUnreadable? configUnreadable;

  /// Creates a status; [readsSchemas] is copied, and [at] and
  /// [packageInstalledAt] are converted to UTC.
  ServicesStatus({
    this.schema = 1,
    required DateTime at,
    this.id,
    required List<int> readsSchemas,
    required this.packageVersion,
    required DateTime? packageInstalledAt,
    this.running,
    this.turnedDown,
    required this.configUnreadable,
  }) : at = at.toUtc(),
       readsSchemas = List.unmodifiable(readsSchemas),
       packageInstalledAt = packageInstalledAt?.toUtc();

  /// Reads a status from JSON text. Unknown fields are ignored; a missing
  /// field (`packageInstalledAt` must be present, though it may be null; `id`
  /// and `configUnreadable` may be absent), a wrong type, a badly formed id, an
  /// unknown enum value, an over-long reason or more than [maxStatusTunnels]
  /// tunnels is a problem. It never throws on bad input. The size limit of [maxRecordBytes] applies to the bytes of [json]
  /// as given, whitespace included. A JSON key given twice takes its last
  /// value.
  static ParseResult<ServicesStatus> parse(String json) {
    final checker = Checker();
    final tree = checker.decode(json);
    if (checker.problems.isNotEmpty) return Refused(checker.problems);
    return _result(checker, tree);
  }

  /// Reads a status from an already decoded JSON value, or returns every
  /// problem found, as [parse] does for the same tree. [tree] must be shaped
  /// as `jsonDecode` returns it: a `String` or a `Map` not keyed by `String`
  /// is refused. There is no size limit. In a field that is read, anything
  /// but null, a bool, a number, a `String`, a `List` or a `Map` keyed by
  /// `String`, such as a `DateTime`, is refused; an unknown field is ignored
  /// whatever it holds. It never throws on bad input.
  static ParseResult<ServicesStatus> read(Object? tree) =>
      _result(Checker(), tree);

  static ParseResult<ServicesStatus> _result(Checker checker, Object? tree) {
    final status = _readStatus(checker, tree);
    return status == null ? Refused(checker.problems) : Parsed(status);
  }

  /// This status, named [id].
  ServicesStatus withId(String id) => ServicesStatus(
    schema: schema,
    at: at,
    id: id,
    readsSchemas: readsSchemas,
    packageVersion: packageVersion,
    packageInstalledAt: packageInstalledAt,
    running: running,
    turnedDown: turnedDown,
    configUnreadable: configUnreadable,
  );

  /// Every problem with this value; empty when it is valid. It answers as
  /// [read] does for the map [toJson] returns.
  List<ConfigProblem> check() {
    final checker = Checker();
    _readStatus(checker, toJson());
    return checker.problems;
  }

  /// The compact canonical JSON text of this status: the text to publish.
  String encode() => jsonEncode(toJson());

  /// The status as a JSON map in canonical key order.
  Map<String, Object?> toJson() => {
    'schema': schema,
    'at': at.toIso8601String(),
    if (id != null) 'id': id,
    'readsSchemas': readsSchemas,
    'packageVersion': packageVersion,
    'packageInstalledAt': packageInstalledAt?.toIso8601String(),
    'running': running?._toJson(),
    'turnedDown': turnedDown?._toJson(),
    if (configUnreadable != null) 'configUnreadable': configUnreadable!.name,
  };
}

ServicesStatus? _readStatus(Checker c, Object? tree) {
  final root = c.object(tree, '');
  if (root == null) return null;
  final start = c.problems.length;
  final schema = c.read(
    root,
    '',
    'schema',
    (v, p) => c.schema(v, p, supportedStatusSchemas),
  );
  if (schema == null && root['schema'] is int) return null;
  final at = c.read(root, '', 'at', c.timestamp);
  final id = c.readOptional(root, '', 'id', c.statusId);
  final readsSchemas = c.read(
    root,
    '',
    'readsSchemas',
    (v, p) => _readSchemas(c, v, p),
  );
  final packageVersion = c.read(root, '', 'packageVersion', c.packageVersion);
  final packageInstalledAt = c.readOrNull(
    root,
    '',
    'packageInstalledAt',
    c.timestamp,
  );
  final running = c.readOrNull(
    root,
    '',
    'running',
    (v, p) => _readRunning(c, v, p),
  );
  final turnedDown = c.readOrNull(
    root,
    '',
    'turnedDown',
    (v, p) => _readTurnedDown(c, v, p),
  );
  final configUnreadable = c.readOptional(
    root,
    '',
    'configUnreadable',
    (v, p) => c.enumValue(v, p, ConfigUnreadable.values),
  );
  if (c.problems.length != start) return null;
  return ServicesStatus(
    schema: schema!,
    at: at!,
    id: id,
    readsSchemas: readsSchemas!,
    packageVersion: packageVersion!,
    packageInstalledAt: packageInstalledAt,
    running: running,
    turnedDown: turnedDown,
    configUnreadable: configUnreadable,
  );
}

RunningConfig? _readRunning(Checker c, Object? v, String path) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  final version = c.read(map, path, 'version', c.version);
  final sshnpd = c.read(map, path, 'sshnpd', (v, p) => _readService(c, v, p));
  final tunnels = c.read(map, path, 'tunnels', (v, p) => _readTunnels(c, v, p));
  if (c.problems.length != start) return null;
  return RunningConfig(
    version: version!,
    sshnpd: sshnpd!,
    tunnels: tunnels!,
  );
}

List<int>? _readSchemas(Checker c, Object? v, String path) {
  final list = c.list(v, path);
  if (list == null) return null;
  final start = c.problems.length;
  if (list.isEmpty || list.length > maxReadsSchemas) {
    c.add(
      ConfigProblemCode.wrongCount,
      path,
      'readsSchemas must hold 1 to $maxReadsSchemas schemas, '
      'found ${list.length}',
    );
    if (list.length > maxReadsSchemas) return null;
  }
  final schemas = <int>[];
  for (var i = 0; i < list.length; i++) {
    final n = c.integer(list[i], '$path[$i]', min: 1, max: maxVersion);
    if (n == null) continue;
    if (schemas.isNotEmpty && n <= schemas.last) {
      c.add(
        ConfigProblemCode.outOfRange,
        '$path[$i]',
        'schema $n must be greater than the one before it: '
        'list each schema once, lowest first',
      );
      continue;
    }
    schemas.add(n);
  }
  return c.problems.length == start ? schemas : null;
}

TurnedDown? _readTurnedDown(Checker c, Object? v, String path) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  final version = c.readOrNull(map, path, 'version', c.version);
  final reason = c.read(map, path, 'reason', (v, p) => _readReason(c, v, p));
  if (c.problems.length != start) return null;
  return TurnedDown(version: version, reason: reason!);
}

String? _readReason(Checker c, Object? v, String path) {
  final s = c.string(v, path);
  if (s == null) return null;
  final length = s.runes.length;
  if (length < 1 || length > maxReasonCharacters) {
    c.add(
      ConfigProblemCode.wrongLength,
      path,
      'reason must be 1 to $maxReasonCharacters characters, found $length',
    );
    return null;
  }
  return s;
}

ServiceStatus? _readService(Checker c, Object? v, String path) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  final state = c.read(
    map,
    path,
    'state',
    (v, p) => c.enumValue(v, p, ServiceState.values),
  );
  final restarts = c.read(
    map,
    path,
    'restarts',
    (v, p) => c.integer(v, p, min: 0, max: maxRestarts),
  );
  if (c.problems.length != start) return null;
  return ServiceStatus(state: state!, restarts: restarts!);
}

List<TunnelStatus>? _readTunnels(Checker c, Object? v, String path) {
  final list = c.list(v, path);
  if (list == null) return null;
  if (list.length > maxStatusTunnels) {
    c.add(
      ConfigProblemCode.wrongCount,
      path,
      'at most $maxStatusTunnels tunnels are allowed, found ${list.length}',
    );
    return null;
  }
  final names = <String>{};
  final tunnels = <TunnelStatus>[];
  for (var i = 0; i < list.length; i++) {
    final tunnel = _readTunnel(c, list[i], '$path[$i]');
    if (tunnel == null) continue;
    if (!names.add(tunnel.name)) {
      c.add(
        ConfigProblemCode.duplicateName,
        '$path[$i].name',
        'name "${tunnel.name}" is listed twice; names must be unique',
      );
    }
    tunnels.add(tunnel);
  }
  return tunnels;
}

TunnelStatus? _readTunnel(Checker c, Object? v, String path) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  final name = c.read(map, path, 'name', c.name);
  final state = c.read(
    map,
    path,
    'state',
    (v, p) => c.enumValue(v, p, ServiceState.values),
  );
  final restarts = c.read(
    map,
    path,
    'restarts',
    (v, p) => c.integer(v, p, min: 0, max: maxRestarts),
  );
  if (c.problems.length != start) return null;
  return TunnelStatus(
    name: name!,
    state: state!,
    restarts: restarts!,
  );
}
