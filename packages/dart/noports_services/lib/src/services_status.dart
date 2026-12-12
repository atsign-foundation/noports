import 'dart:convert';

import 'checker.dart';
import 'limits.dart';
import 'problem.dart';

/// Where the configuration in force was read from.
enum ConfigSource {
  /// The endpoint's own atServer.
  atserver,

  /// A file on the endpoint.
  file,
}

/// How a service is doing.
enum ServiceState {
  /// Running.
  running,

  /// Starting.
  starting,

  /// Failing and being restarted.
  failing,

  /// Configured off.
  off,
}

/// How a service last ended.
enum ExitHow {
  /// It exited by itself.
  exited,

  /// A signal ended it.
  killed,

  /// A signal ended it and it dumped core.
  dumped,
}

/// The configuration an endpoint is running, and the state of what it runs.
final class RunningConfig {
  /// The version of the configuration in force.
  final int version;

  /// Where that configuration was read from.
  final ConfigSource from;

  /// The endpoint's own daemon.
  final ServiceStatus sshnpd;

  /// The tunnels of the configuration in force.
  final List<TunnelStatus> tunnels;

  /// Creates a running-configuration record; [tunnels] is copied.
  RunningConfig({
    required this.version,
    required this.from,
    required this.sshnpd,
    List<TunnelStatus> tunnels = const [],
  }) : tunnels = List.unmodifiable(tunnels);

  /// The record as a JSON map.
  Map<String, Object?> _toJson() => {
    'version': version,
    'from': from.name,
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

/// How a service last ended.
final class LastExit {
  /// How it ended.
  final ExitHow how;

  /// The exit code, or the signal number.
  final int status;

  /// Creates a last-exit record.
  const LastExit({required this.how, required this.status});

  /// The record as a JSON map.
  Map<String, Object?> _toJson() => {'how': how.name, 'status': status};
}

/// The state of the endpoint's own daemon.
final class ServiceStatus {
  /// How the service is doing.
  final ServiceState state;

  /// How many times it has restarted since the last run.
  final int restarts;

  /// How it last ended, if it has.
  final LastExit? lastExit;

  /// Creates a service status.
  const ServiceStatus({
    required this.state,
    required this.restarts,
    this.lastExit,
  });

  /// The status as a JSON map.
  Map<String, Object?> _toJson() => {
    'state': state.name,
    'restarts': restarts,
    'lastExit': lastExit?._toJson(),
  };
}

/// The state of one tunnel.
final class TunnelStatus {
  /// The name of a tunnel in the running configuration.
  final String name;

  /// How the tunnel is doing.
  final ServiceState state;

  /// How many times it has restarted since the last run.
  final int restarts;

  /// How it last ended, if it has.
  final LastExit? lastExit;

  /// Creates a tunnel status.
  const TunnelStatus({
    required this.name,
    required this.state,
    required this.restarts,
    this.lastExit,
  });

  /// The status as a JSON map.
  Map<String, Object?> _toJson() => {
    'name': name,
    'state': state.name,
    'restarts': restarts,
    'lastExit': lastExit?._toJson(),
  };
}

/// What an endpoint reports about itself after a run.
final class ServicesStatus {
  /// The schema this status is written in.
  final int schema;

  /// When the run ended, in UTC.
  final DateTime at;

  /// The configuration schemas the endpoint reads, lowest first.
  final List<int> readsSchemas;

  /// The configuration in force with the state of its daemon and tunnels;
  /// null when none has been accepted yet.
  final RunningConfig? running;

  /// The configuration read this run and refused; null once one is accepted.
  final TurnedDown? turnedDown;

  /// Creates a status; [readsSchemas] is copied and [at] is converted to UTC.
  ServicesStatus({
    this.schema = 1,
    required DateTime at,
    required List<int> readsSchemas,
    this.running,
    this.turnedDown,
  }) : at = at.toUtc(),
       readsSchemas = List.unmodifiable(readsSchemas);

  /// Reads a status from JSON text. Unknown fields are ignored; a missing
  /// field, a wrong type, an unknown enum value, an over-long reason or more
  /// than [maxStatusTunnels] tunnels is a problem. It never throws on bad
  /// input. The size limit of [maxRecordBytes] applies to the bytes of [json]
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
    'readsSchemas': readsSchemas,
    'running': running?._toJson(),
    'turnedDown': turnedDown?._toJson(),
  };
}

const int _maxRestarts = 2147483647;
const int _maxExitStatus = 255;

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
  final readsSchemas = c.read(
    root,
    '',
    'readsSchemas',
    (v, p) => _readSchemas(c, v, p),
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
  if (c.problems.length != start) return null;
  return ServicesStatus(
    schema: schema!,
    at: at!,
    readsSchemas: readsSchemas!,
    running: running,
    turnedDown: turnedDown,
  );
}

RunningConfig? _readRunning(Checker c, Object? v, String path) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  final version = c.read(map, path, 'version', c.version);
  final from = c.read(
    map,
    path,
    'from',
    (v, p) => c.enumValue(v, p, ConfigSource.values),
  );
  final sshnpd = c.read(map, path, 'sshnpd', (v, p) => _readService(c, v, p));
  final tunnels = c.read(map, path, 'tunnels', (v, p) => _readTunnels(c, v, p));
  if (c.problems.length != start) return null;
  return RunningConfig(
    version: version!,
    from: from!,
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

LastExit? _readLastExit(Checker c, Object? v, String path) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  final how = c.read(
    map,
    path,
    'how',
    (v, p) => c.enumValue(v, p, ExitHow.values),
  );
  final status = c.read(
    map,
    path,
    'status',
    (v, p) => c.integer(v, p, min: 0, max: _maxExitStatus),
  );
  if (c.problems.length != start) return null;
  return LastExit(how: how!, status: status!);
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
    (v, p) => c.integer(v, p, min: 0, max: _maxRestarts),
  );
  final lastExit = c.readOrNull(
    map,
    path,
    'lastExit',
    (v, p) => _readLastExit(c, v, p),
  );
  if (c.problems.length != start) return null;
  return ServiceStatus(state: state!, restarts: restarts!, lastExit: lastExit);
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
    (v, p) => c.integer(v, p, min: 0, max: _maxRestarts),
  );
  final lastExit = c.readOrNull(
    map,
    path,
    'lastExit',
    (v, p) => _readLastExit(c, v, p),
  );
  if (c.problems.length != start) return null;
  return TunnelStatus(
    name: name!,
    state: state!,
    restarts: restarts!,
    lastExit: lastExit,
  );
}
