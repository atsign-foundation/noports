import 'dart:convert';

import 'checker.dart';
import 'equality.dart';
import 'limits.dart';
import 'problem.dart';

const Set<String> _configKeys = {'schema', 'version', 'sshnpd', 'tunnels'};
const Set<String> _tunnelKeys = {
  'name',
  'on',
  'to',
  'device',
  'remoteHost',
  'remotePort',
  'localPort',
  'relays',
};

/// One tunnel an endpoint keeps open.
///
/// No accepted [name], [device], [remoteHost], [to] or relay starts with `-`
/// or holds a space, a comma or a line break, so each can be passed as one
/// `--option=value` argument. [to] and relays are judged by `toAtsign()`,
/// which accepts some characters a caller may not expect (quotes, `%`, `\`,
/// invisible and bidirectional-control characters, an unpaired surrogate), so
/// a caller must pass each value as its own argument, never through a shell or
/// a unit file.
final class TunnelConfig {
  /// The tunnel's name, unique within the configuration.
  final String name;

  /// Whether the tunnel is turned on.
  final bool on;

  /// The Atsign of the device the tunnel goes to.
  final String to;

  /// The name of the device the tunnel goes to.
  final String device;

  /// The host, as the device sees it, that the tunnel reaches: an IP address
  /// or a DNS name.
  final String remoteHost;

  /// The port on [remoteHost].
  final int remotePort;

  /// The port the endpoint listens on, unique within the configuration.
  final int localPort;

  /// The Atsigns of the relays the tunnel may use.
  final List<String> relays;

  /// Creates a tunnel; [relays] is copied.
  TunnelConfig({
    required this.name,
    required this.on,
    required this.to,
    required this.device,
    required this.remoteHost,
    required this.remotePort,
    required this.localPort,
    required List<String> relays,
  }) : relays = List.unmodifiable(relays);

  /// The tunnel as a JSON map in canonical key order.
  Map<String, Object?> toJson() => {
    'name': name,
    'on': on,
    'to': to,
    'device': device,
    'remoteHost': remoteHost,
    'remotePort': remotePort,
    'localPort': localPort,
    'relays': relays,
  };

  @override
  bool operator ==(Object other) =>
      other is TunnelConfig &&
      other.name == name &&
      other.on == on &&
      other.to == to &&
      other.device == device &&
      other.remoteHost == remoteHost &&
      other.remotePort == remotePort &&
      other.localPort == localPort &&
      listsEqual(other.relays, relays);

  @override
  int get hashCode => Object.hash(
    name,
    on,
    to,
    device,
    remoteHost,
    remotePort,
    localPort,
    Object.hashAll(relays),
  );

  @override
  String toString() => 'TunnelConfig(${jsonEncode(toJson())})';
}

/// The configuration an endpoint's management service publishes.
final class ServicesConfig {
  /// The schema this configuration is written in.
  final int schema;

  /// A label for this configuration; not a floor.
  final int version;

  /// Whether the endpoint's own daemon runs.
  final bool sshnpd;

  /// The tunnels the endpoint keeps open.
  final List<TunnelConfig> tunnels;

  /// Creates a configuration; [tunnels] is copied. The value is not checked:
  /// call [check] before publishing it.
  ServicesConfig({
    required this.schema,
    required this.version,
    required this.sshnpd,
    required List<TunnelConfig> tunnels,
  }) : tunnels = List.unmodifiable(tunnels);

  /// Reads a configuration from JSON text, or returns every problem found.
  /// It never throws on bad input. The size limit of [maxRecordBytes] applies
  /// to the bytes of [json] as given, whitespace included. A JSON key given
  /// twice takes its last value.
  static ParseResult<ServicesConfig> parse(String json) {
    final checker = Checker();
    final tree = checker.decode(json);
    if (checker.problems.isNotEmpty) return Refused(checker.problems);
    return _result(checker, tree);
  }

  /// Reads a configuration from an already decoded JSON value, or returns
  /// every problem found, as [parse] does for the same tree. [tree] must be
  /// shaped as `jsonDecode` returns it: a `String` or a `Map` not keyed by
  /// `String` is refused. There is no size limit. In a field the schema
  /// defines, anything but null, a bool, a number, a `String`, a `List` or a
  /// `Map` keyed by `String`, such as a `DateTime`, is refused. It never
  /// throws on bad input.
  static ParseResult<ServicesConfig> read(Object? tree) =>
      _result(Checker(), tree);

  static ParseResult<ServicesConfig> _result(Checker checker, Object? tree) {
    final config = _readConfig(checker, tree);
    if (config == null) {
      return Refused(checker.problems, version: _readableVersion(tree));
    }
    return Parsed(config);
  }

  /// Every problem with this value; empty when it is valid. It answers as
  /// [read] does for the map [toJson] returns.
  List<ConfigProblem> check() {
    final checker = Checker();
    _readConfig(checker, toJson());
    return checker.problems;
  }

  /// The compact canonical JSON text of this configuration: the text to
  /// publish.
  String encode() => jsonEncode(toJson());

  /// The configuration as a JSON map in canonical key order.
  Map<String, Object?> toJson() => {
    'schema': schema,
    'version': version,
    'sshnpd': sshnpd,
    'tunnels': [for (final t in tunnels) t.toJson()],
  };

  @override
  bool operator ==(Object other) =>
      other is ServicesConfig &&
      other.schema == schema &&
      other.version == version &&
      other.sshnpd == sshnpd &&
      listsEqual(other.tunnels, tunnels);

  @override
  int get hashCode =>
      Object.hash(schema, version, sshnpd, Object.hashAll(tunnels));

  @override
  String toString() => 'ServicesConfig(${jsonEncode(toJson())})';
}

int? _readableVersion(Object? tree) => tree is Map<String, Object?>
    ? Checker().version(tree['version'], '')
    : null;

ServicesConfig? _readConfig(Checker c, Object? tree) {
  final root = c.object(tree, '');
  if (root == null) return null;
  final start = c.problems.length;
  final schema = c.read(
    root,
    '',
    'schema',
    (v, p) => c.schema(v, p, supportedSchemas),
  );
  if (schema == null && root['schema'] is int) {
    return null;
  }
  c.rejectUnknown(root, '', _configKeys);
  final version = c.read(root, '', 'version', c.version);
  final sshnpd = c.read(root, '', 'sshnpd', c.boolean);
  final tunnels = c.read(root, '', 'tunnels', (v, p) => _readTunnels(c, v, p));
  if (c.problems.length != start) return null;
  return ServicesConfig(
    schema: schema!,
    version: version!,
    sshnpd: sshnpd!,
    tunnels: tunnels!,
  );
}

List<TunnelConfig>? _readTunnels(Checker c, Object? v, String path) {
  final list = c.list(v, path);
  if (list == null) return null;
  if (list.length > maxTunnels) {
    c.add(
      ConfigProblemCode.wrongCount,
      path,
      'at most $maxTunnels tunnels are allowed, found ${list.length}',
    );
    return null;
  }
  final names = <String>{};
  final localPorts = <int>{};
  final tunnels = <TunnelConfig>[];
  for (var i = 0; i < list.length; i++) {
    final tunnel = _readTunnel(c, list[i], '$path[$i]', names, localPorts);
    if (tunnel != null) tunnels.add(tunnel);
  }
  return tunnels;
}

TunnelConfig? _readTunnel(
  Checker c,
  Object? v,
  String path,
  Set<String> names,
  Set<int> localPorts,
) {
  final map = c.object(v, path);
  if (map == null) return null;
  final start = c.problems.length;
  c.rejectUnknown(map, path, _tunnelKeys);
  final name = c.read(map, path, 'name', c.name);
  if (name != null && !names.add(name)) {
    c.add(
      ConfigProblemCode.duplicateName,
      Checker.join(path, 'name'),
      'name "$name" is used by another tunnel; names must be unique',
    );
  }
  final on = c.read(map, path, 'on', c.boolean);
  final to = c.read(map, path, 'to', c.atsign);
  final device = c.read(map, path, 'device', c.name);
  final remoteHost = c.read(map, path, 'remoteHost', c.host);
  final remotePort = c.read(
    map,
    path,
    'remotePort',
    (v, p) => c.integer(v, p, min: 1, max: 65535),
  );
  final localPort = c.read(
    map,
    path,
    'localPort',
    (v, p) => c.integer(v, p, min: 1, max: 65535),
  );
  if (localPort != null && !localPorts.add(localPort)) {
    c.add(
      ConfigProblemCode.duplicateLocalPort,
      Checker.join(path, 'localPort'),
      'localPort $localPort is used by another tunnel; local ports must be unique',
    );
  }
  final relays = c.read(map, path, 'relays', (v, p) => _readRelays(c, v, p));
  if (c.problems.length != start) return null;
  return TunnelConfig(
    name: name!,
    on: on!,
    to: to!,
    device: device!,
    remoteHost: remoteHost!,
    remotePort: remotePort!,
    localPort: localPort!,
    relays: relays!,
  );
}

List<String>? _readRelays(Checker c, Object? v, String path) {
  final list = c.list(v, path);
  if (list == null) return null;
  if (list.isEmpty || list.length > maxRelays) {
    c.add(
      ConfigProblemCode.wrongCount,
      path,
      'relays must hold 1 to $maxRelays Atsigns, found ${list.length}',
    );
    if (list.length > maxRelays) return null;
  }
  final seen = <String>{};
  final relays = <String>[];
  for (var i = 0; i < list.length; i++) {
    final relay = c.atsign(list[i], '$path[$i]');
    if (relay == null) continue;
    if (!seen.add(relay)) {
      c.add(
        ConfigProblemCode.duplicateRelay,
        '$path[$i]',
        'relay $relay is listed twice',
      );
    } else {
      relays.add(relay);
    }
  }
  return relays;
}
