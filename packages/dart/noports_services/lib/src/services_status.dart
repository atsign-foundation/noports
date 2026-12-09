import 'dart:convert';

import 'package:meta/meta.dart';

import 'checker.dart';
import 'equality.dart';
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

/// The configuration an endpoint is running.
@immutable
final class RunningConfig {
  /// The version of the configuration in force.
  final int version;

  /// Where that configuration was read from.
  final ConfigSource from;

  /// Creates a running-configuration record.
  const RunningConfig({required this.version, required this.from});

  /// The record as a JSON map.
  Map<String, Object?> toJson() => {'version': version, 'from': from.name};

  @override
  bool operator ==(Object other) =>
      other is RunningConfig && other.version == version && other.from == from;

  @override
  int get hashCode => Object.hash(version, from);

  @override
  String toString() => 'RunningConfig(${jsonEncode(toJson())})';
}

/// A configuration the endpoint read and refused.
@immutable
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
  Map<String, Object?> toJson() => {'version': version, 'reason': reason};

  @override
  bool operator ==(Object other) =>
      other is TurnedDown && other.version == version && other.reason == reason;

  @override
  int get hashCode => Object.hash(version, reason);

  @override
  String toString() => 'TurnedDown(${jsonEncode(toJson())})';
}

/// How a service last ended.
@immutable
final class LastExit {
  /// How it ended.
  final ExitHow how;

  /// The exit code, or the signal number.
  final int status;

  /// Creates a last-exit record.
  const LastExit({required this.how, required this.status});

  /// The record as a JSON map.
  Map<String, Object?> toJson() => {'how': how.name, 'status': status};

  @override
  bool operator ==(Object other) =>
      other is LastExit && other.how == how && other.status == status;

  @override
  int get hashCode => Object.hash(how, status);

  @override
  String toString() => 'LastExit(${jsonEncode(toJson())})';
}

/// The state of the endpoint's own daemon.
@immutable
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
  Map<String, Object?> toJson() => {
    'state': state.name,
    'restarts': restarts,
    'lastExit': lastExit?.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is ServiceStatus &&
      other.state == state &&
      other.restarts == restarts &&
      other.lastExit == lastExit;

  @override
  int get hashCode => Object.hash(state, restarts, lastExit);

  @override
  String toString() => 'ServiceStatus(${jsonEncode(toJson())})';
}

/// The state of one tunnel.
@immutable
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
  Map<String, Object?> toJson() => {
    'name': name,
    'state': state.name,
    'restarts': restarts,
    'lastExit': lastExit?.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is TunnelStatus &&
      other.name == name &&
      other.state == state &&
      other.restarts == restarts &&
      other.lastExit == lastExit;

  @override
  int get hashCode => Object.hash(name, state, restarts, lastExit);

  @override
  String toString() => 'TunnelStatus(${jsonEncode(toJson())})';
}

/// What an endpoint reports about itself after a run.
@immutable
final class ServicesStatus {
  /// The schema this status is written in.
  final int schema;

  /// When the run ended, in UTC.
  final DateTime at;

  /// The configuration in force; null when none has been accepted yet, in
  /// which case [sshnpd] is null and [tunnels] is empty.
  final RunningConfig? running;

  /// The configuration read this run and refused; null once one is accepted.
  final TurnedDown? turnedDown;

  /// The endpoint's own daemon.
  final ServiceStatus? sshnpd;

  /// The tunnels of the running configuration.
  final List<TunnelStatus> tunnels;

  /// Creates a status; [tunnels] is copied and [at] is converted to UTC.
  ServicesStatus({
    this.schema = 1,
    required DateTime at,
    this.running,
    this.turnedDown,
    this.sshnpd,
    List<TunnelStatus> tunnels = const [],
  }) : at = at.toUtc(),
       tunnels = List.unmodifiable(tunnels);

  /// Reads a status from JSON text. Unknown fields are ignored; a missing
  /// field, a wrong type, an unknown enum value or an over-long reason is a
  /// problem. It never throws on bad input. The size limit applies to the
  /// bytes of [json] as given, whitespace included.
  static ParseResult<ServicesStatus> parse(String json) {
    final checker = Checker();
    final decoded = decodeJson(json, checker);
    if (!decoded.ok) return Refused(checker.problems);
    final status = _readStatus(checker, decoded.tree);
    if (status == null || checker.problems.isNotEmpty) {
      return Refused(checker.problems);
    }
    return Parsed(status);
  }

  /// Every problem with this value; empty when it is valid. It answers as
  /// [parse] does for the text [encode] returns.
  List<ConfigProblem> check() {
    final checker = Checker();
    if (isTooLarge(encode())) {
      checker.problems.add(tooLargeProblem());
    } else {
      _readStatus(checker, toJson());
    }
    return checker.problems;
  }

  /// The compact canonical JSON text of this status: the text to publish, and
  /// the text the size limit is judged on.
  String encode() => jsonEncode(toJson());

  /// The status as a JSON map in canonical key order.
  Map<String, Object?> toJson() => {
    'schema': schema,
    'at': at.toIso8601String(),
    'running': running?.toJson(),
    'turnedDown': turnedDown?.toJson(),
    'sshnpd': sshnpd?.toJson(),
    'tunnels': [for (final t in tunnels) t.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is ServicesStatus &&
      other.schema == schema &&
      other.at == at &&
      other.running == running &&
      other.turnedDown == turnedDown &&
      other.sshnpd == sshnpd &&
      listsEqual(other.tunnels, tunnels);

  @override
  int get hashCode => Object.hash(
    schema,
    at,
    running,
    turnedDown,
    sshnpd,
    Object.hashAll(tunnels),
  );

  @override
  String toString() => 'ServicesStatus(${jsonEncode(toJson())})';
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
  final sshnpd = c.readOrNull(
    root,
    '',
    'sshnpd',
    (v, p) => _readService(c, v, p),
  );
  final tunnels = c.read(root, '', 'tunnels', (v, p) => _readTunnels(c, v, p));
  if (c.problems.length == start && running == null) {
    if (sshnpd != null) {
      c.add(
        ConfigProblemCode.inconsistent,
        'sshnpd',
        'sshnpd must be null while running is null',
      );
    }
    if (tunnels!.isNotEmpty) {
      c.add(
        ConfigProblemCode.inconsistent,
        'tunnels',
        'tunnels must be empty while running is null',
      );
    }
  }
  if (c.problems.length != start) return null;
  return ServicesStatus(
    schema: schema!,
    at: at!,
    running: running,
    turnedDown: turnedDown,
    sshnpd: sshnpd,
    tunnels: tunnels!,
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
  if (c.problems.length != start) return null;
  return RunningConfig(version: version!, from: from!);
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
  final status = c.read(map, path, 'status', c.integer);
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
    (v, p) => c.integer(v, p, min: 0),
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
  final start = c.problems.length;
  final tunnels = <TunnelStatus>[];
  for (var i = 0; i < list.length; i++) {
    final tunnel = _readTunnel(c, list[i], '$path[$i]');
    if (tunnel != null) tunnels.add(tunnel);
  }
  return c.problems.length == start ? tunnels : null;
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
    (v, p) => c.integer(v, p, min: 0),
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
