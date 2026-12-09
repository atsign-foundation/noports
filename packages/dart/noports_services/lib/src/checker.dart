import 'dart:convert';

import 'package:at_commons/at_commons.dart';

import 'limits.dart';
import 'problem.dart';

final RegExp _namePattern = RegExp(r'^[a-z0-9_][a-z0-9_-]{1,35}$');
final RegExp _dnsLabel = RegExp(
  r'^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$',
);
final RegExp _digitsAndDots = RegExp(r'^[0-9.]+$');
final RegExp _timestamp = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,6}))?Z$',
);

/// Collects the problems found while reading a decoded JSON value into a
/// typed record. Every reader returns null after adding a problem.
final class Checker {
  /// Every problem found so far, in the order found.
  final List<ConfigProblem> problems = [];

  /// Records a problem.
  void add(ConfigProblemCode code, String path, String message) =>
      problems.add(ConfigProblem(code, path, message));

  /// Joins a parent path and a field name.
  static String join(String parent, String key) =>
      parent.isEmpty ? key : '$parent.$key';

  static String _label(String path) {
    if (path.isEmpty) return 'the value';
    final dot = path.lastIndexOf('.');
    return dot < 0 ? path : path.substring(dot + 1);
  }

  /// Reads the required field [key] of [map] with [reader].
  T? read<T>(
    Map<String, Object?> map,
    String path,
    String key,
    T? Function(Object?, String) reader,
  ) {
    final at = join(path, key);
    if (!map.containsKey(key)) {
      add(ConfigProblemCode.missingField, at, '$key is required');
      return null;
    }
    return reader(map[key], at);
  }

  /// Like [read], but a JSON null reads as null with no problem.
  T? readOrNull<T>(
    Map<String, Object?> map,
    String path,
    String key,
    T? Function(Object?, String) reader,
  ) {
    final at = join(path, key);
    if (!map.containsKey(key)) {
      add(ConfigProblemCode.missingField, at, '$key is required, or null');
      return null;
    }
    return map[key] == null ? null : reader(map[key], at);
  }

  /// Reads a JSON object.
  Map<String, Object?>? object(Object? v, String path) {
    if (v is Map<String, Object?>) return v;
    add(ConfigProblemCode.wrongType, path, '${_label(path)} must be an object');
    return null;
  }

  /// Reads a JSON array.
  List<Object?>? list(Object? v, String path) {
    if (v is List<Object?>) return v;
    add(ConfigProblemCode.wrongType, path, '${_label(path)} must be a list');
    return null;
  }

  /// Reports every key of [map] not in [known].
  void rejectUnknown(Map<String, Object?> map, String path, Set<String> known) {
    for (final key in map.keys) {
      if (!known.contains(key)) {
        add(
          ConfigProblemCode.unknownField,
          join(path, key),
          '$key is not a field this schema defines',
        );
      }
    }
  }

  /// Reads a boolean.
  bool? boolean(Object? v, String path) {
    if (v is bool) return v;
    add(
      ConfigProblemCode.wrongType,
      path,
      '${_label(path)} must be true or false',
    );
    return null;
  }

  /// Reads an integer, within [min] and [max] when given. A number with a
  /// fraction is refused; a runtime that cannot tell `1.0` from `1` accepts
  /// both.
  int? integer(Object? v, String path, {int? min, int? max}) {
    final label = _label(path);
    if (v is! int) {
      if (v is double) {
        add(
          ConfigProblemCode.notAnInteger,
          path,
          '$label must be a whole number, with no fraction or exponent',
        );
      } else {
        add(ConfigProblemCode.wrongType, path, '$label must be an integer');
      }
      return null;
    }
    if ((min != null && v < min) || (max != null && v > max)) {
      final range = switch ((min, max)) {
        (final lo?, final hi?) => 'from $lo to $hi',
        (final lo?, null) => 'of $lo or more',
        (null, final hi?) => 'of $hi or less',
        _ => '',
      };
      add(
        ConfigProblemCode.outOfRange,
        path,
        '$label must be an integer $range',
      );
      return null;
    }
    return v;
  }

  /// Reads a string.
  String? string(Object? v, String path) {
    if (v is String) return v;
    add(ConfigProblemCode.wrongType, path, '${_label(path)} must be a string');
    return null;
  }

  /// Reads a schema number that must be one of [supported]; a schema that is
  /// not supported is reported alone, since its other rules are unknown.
  int? schema(Object? v, String path, Set<int> supported) {
    final n = integer(v, path);
    if (n != null && !supported.contains(n)) {
      add(
        ConfigProblemCode.unsupportedSchema,
        path,
        'schema $n is not one this reader supports; supported: '
        '${(supported.toList()..sort()).join(', ')}',
      );
      return null;
    }
    return n;
  }

  /// Reads a configuration version.
  int? version(Object? v, String path) =>
      integer(v, path, min: 1, max: maxVersion);

  /// Reads a device or tunnel name.
  String? name(Object? v, String path) {
    final s = string(v, path);
    if (s == null) return null;
    if (!_namePattern.hasMatch(s)) {
      add(
        ConfigProblemCode.invalidName,
        path,
        '${_label(path)} must be 2 to 36 characters of a-z, 0-9, _ and -, '
        'starting with a letter, digit or _',
      );
      return null;
    }
    return s;
  }

  /// Reads an Atsign that is already in canonical form.
  String? atsign(Object? v, String path) {
    final s = string(v, path);
    if (s == null) return null;
    if (!isCanonicalAtsign(s)) {
      add(
        ConfigProblemCode.invalidAtsign,
        path,
        '${_label(path)} must be an Atsign in canonical form: lower case, '
        'starting with @, no dots, 1 to 55 characters after the @',
      );
      return null;
    }
    return s;
  }

  /// Reads an IP address or a DNS name.
  String? host(Object? v, String path) {
    final s = string(v, path);
    if (s == null) return null;
    if (!isValidHost(s)) {
      add(
        ConfigProblemCode.invalidHost,
        path,
        '${_label(path)} must be an IP address or a DNS name: no spaces, '
        'brackets, ports or other text',
      );
      return null;
    }
    return s;
  }

  /// Reads an RFC 3339 timestamp in UTC, such as `2026-12-09T12:00:00Z`.
  DateTime? timestamp(Object? v, String path) {
    final s = string(v, path);
    if (s == null) return null;
    final at = parseTimestamp(s);
    if (at == null) {
      add(
        ConfigProblemCode.invalidTimestamp,
        path,
        '${_label(path)} must be a UTC time such as 2026-12-09T12:00:00Z',
      );
    }
    return at;
  }

  /// Reads a string that must be one of the [values] names.
  E? enumValue<E extends Enum>(Object? v, String path, List<E> values) {
    final s = string(v, path);
    if (s == null) return null;
    for (final value in values) {
      if (value.name == s) return value;
    }
    add(
      ConfigProblemCode.unknownValue,
      path,
      '${_label(path)} must be one of ${values.map((e) => e.name).join(', ')}',
    );
    return null;
  }
}

/// Whether [s] starts with `@` and is unchanged by canonicalisation.
bool isCanonicalAtsign(String s) {
  try {
    final String canonical = s.toAtsign();
    return canonical == s;
  } on InvalidAtSignException {
    return false;
  }
}

/// Whether [s] is an IPv4 or IPv6 literal without brackets, or a DNS name.
bool isValidHost(String s) {
  if (s.contains(':')) {
    try {
      Uri.parseIPv6Address(s);
      return true;
    } on FormatException {
      return false;
    }
  }
  if (_digitsAndDots.hasMatch(s)) {
    try {
      Uri.parseIPv4Address(s);
      return true;
    } on FormatException {
      return false;
    }
  }
  if (s.isEmpty || s.length > 253) return false;
  return s.split('.').every(_dnsLabel.hasMatch);
}

/// Parses an RFC 3339 UTC timestamp, or returns null.
DateTime? parseTimestamp(String s) {
  final m = _timestamp.firstMatch(s);
  if (m == null) return null;
  final year = int.parse(m[1]!);
  final month = int.parse(m[2]!);
  final day = int.parse(m[3]!);
  final hour = int.parse(m[4]!);
  final minute = int.parse(m[5]!);
  final second = int.parse(m[6]!);
  if (month < 1 || month > 12) return null;
  if (hour > 23 || minute > 59 || second > 59) return null;
  if (day < 1 || day > DateTime.utc(year, month + 1, 0).day) return null;
  final fraction = (m[7] ?? '').padRight(6, '0');
  return DateTime.utc(
    year,
    month,
    day,
    hour,
    minute,
    second,
    int.parse(fraction.substring(0, 3)),
    int.parse(fraction.substring(3)),
  );
}

/// Formats [at] as an RFC 3339 UTC timestamp, with a fraction only when the
/// time has one.
String formatTimestamp(DateTime at) {
  final u = at.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  final micros = u.millisecond * 1000 + u.microsecond;
  final fraction = micros == 0
      ? ''
      : '.${micros.toString().padLeft(6, '0').replaceFirst(RegExp(r'0+$'), '')}';
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
      'T${two(u.hour)}:${two(u.minute)}:${two(u.second)}${fraction}Z';
}

/// Whether [text] takes more than [maxRecordBytes] bytes as UTF-8.
bool isTooLarge(String text) =>
    text.length > maxRecordBytes || utf8.encode(text).length > maxRecordBytes;

/// The problem reported for a value over [maxRecordBytes].
ConfigProblem tooLargeProblem() => const ConfigProblem(
  ConfigProblemCode.tooLarge,
  '',
  'the value is over $maxRecordBytes bytes',
);

/// Decodes [text] to a JSON value, or adds a problem to [checker] and returns
/// null; the decoded value itself may be null.
({bool ok, Object? tree}) decodeJson(String text, Checker checker) {
  if (isTooLarge(text)) {
    checker.problems.add(tooLargeProblem());
    return (ok: false, tree: null);
  }
  try {
    return (ok: true, tree: jsonDecode(text));
  } on FormatException {
    checker.add(
      ConfigProblemCode.invalidJson,
      '',
      'the value is not valid JSON',
    );
    return (ok: false, tree: null);
  }
}
