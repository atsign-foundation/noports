import 'dart:convert';

import 'package:noports_services/noports_services.dart';
import 'package:test/test.dart';

Map<String, Object?> tunnelMap({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
}) {
  final m = <String, Object?>{
    'name': 'mqtt',
    'on': true,
    'to': '@hub',
    'device': 'hub',
    'remoteHost': 'localhost',
    'remotePort': 1883,
    'localPort': 11883,
    'relays': ['@relay'],
  };
  m.addAll(set);
  remove.forEach(m.remove);
  return m;
}

Map<String, Object?> configMap({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
  List<Object?>? tunnels,
}) {
  final m = <String, Object?>{
    'schema': 1,
    'version': 5,
    'sshnpd': true,
    'tunnels': tunnels ?? [tunnelMap()],
  };
  m.addAll(set);
  remove.forEach(m.remove);
  return m;
}

String configWithTunnel({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
}) => jsonEncode(
  configMap(
    tunnels: [tunnelMap(set: set, remove: remove)],
  ),
);

Map<String, Object?> statusMap({
  Map<String, Object?> set = const {},
  List<String> remove = const [],
  Map<String, Object?> setRunning = const {},
  List<String> removeRunning = const [],
}) {
  final running = <String, Object?>{
    'version': 5,
    'from': 'atserver',
    'sshnpd': {'state': 'running', 'restarts': 0},
    'tunnels': [
      {
        'name': 'mqtt',
        'state': 'failing',
        'restarts': 12,
      },
    ],
  };
  running.addAll(setRunning);
  removeRunning.forEach(running.remove);
  final m = <String, Object?>{
    'schema': 1,
    'at': '2026-12-09T12:00:00Z',
    'readsSchemas': [1],
    'packageVersion': '6.0.1',
    'packageInstalledAt': '2026-12-09T11:30:00Z',
    'running': running,
    'turnedDown': null,
  };
  m.addAll(set);
  remove.forEach(m.remove);
  return m;
}

/// Reads a [ParseResult] by matching, for tests.
extension ParseResultReading<T> on ParseResult<T> {
  /// The parsed record; fails the test when the result was refused.
  T get parsed => switch (this) {
    Parsed(:final value) => value,
    Refused(:final problems) => throw TestFailure('refused: $problems'),
  };

  /// Every problem found; empty when the record parsed.
  List<ConfigProblem> get problems => switch (this) {
    Parsed() => const [],
    Refused(:final problems) => problems,
  };

  /// Whether the record parsed.
  bool get isValid => this is Parsed<T>;

  /// The version a refused configuration reported; null otherwise.
  int? get refusedVersion => switch (this) {
    Refused(:final version) => version,
    Parsed() => null,
  };
}

/// Expects [result] to be refused with a problem of [code] on [path].
void expectRefused(
  ParseResult<Object?> result,
  String path,
  ConfigProblemCode code,
) {
  expect(
    result.isValid,
    isFalse,
    reason: 'expected a problem on "$path" but the value was accepted',
  );
  expect(
    result.problems,
    contains(
      isA<ConfigProblem>()
          .having((p) => p.path, 'path', path)
          .having((p) => p.code, 'code', code)
          .having((p) => p.message, 'message', isNotEmpty),
    ),
    reason: 'problems were: ${result.problems}',
  );
}

void expectAccepted(ParseResult<Object?> result) {
  expect(result.problems, isEmpty, reason: 'expected the value to be accepted');
  expect(result.isValid, isTrue);
}
