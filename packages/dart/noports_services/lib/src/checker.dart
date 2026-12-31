import 'dart:convert';

import 'package:at_commons/at_commons.dart';

import 'limits.dart';
import 'problem.dart';

final RegExp _statusId = RegExp(r'^[0-9a-f]{32}$');

/// Whether [text] is a status id: 32 lower-case hex digits.
bool isStatusId(String text) => _statusId.hasMatch(text);

/// What a device or tunnel name is, as the text of a regular expression.
const String nameRule = r'[a-z0-9_][a-z0-9_-]{1,35}';

final RegExp _namePattern = RegExp('^$nameRule\$');
final RegExp _dnsLabel = RegExp(
  r'^[A-Za-z0-9]([A-Za-z0-9_-]{0,61}[A-Za-z0-9])?$',
);
final RegExp _packageVersion = RegExp(r'^[0-9A-Za-z.+-]*$');
final RegExp _plainKey = RegExp(r'^[A-Za-z0-9_-]+$');
final RegExp _digitsAndDots = RegExp(r'^[0-9.]+$');
// NOTE no end anchor: the SDK parser refuses any text after the zone letter.
final RegExp _timestamp = RegExp(
  r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,6})?Z',
);

/// Collects the problems found while reading a decoded JSON value into a
/// typed record. Every reader returns null after adding a problem.
final class Checker {
  /// Every problem found so far, in the order found.
  final List<ConfigProblem> problems = [];

  /// Records a problem.
  void add(ConfigProblemCode code, String path, String message) =>
      problems.add(ConfigProblem(code, path, message));

  /// Records that the JSON text is over [maxRecordBytes].
  void tooLarge() => add(
    ConfigProblemCode.tooLarge,
    '',
    'the text is over $maxRecordBytes bytes',
  );

  /// Decodes JSON [text] to a value; a text that is too large or not JSON
  /// adds a problem and decodes to null.
  Object? decode(String text) {
    if (isTooLarge(text)) {
      tooLarge();
      return null;
    }
    try {
      return jsonDecode(text);
    } on FormatException {
      add(ConfigProblemCode.invalidJson, '', 'the value is not valid JSON');
      return null;
    }
  }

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

  /// Like [readOrNull], but a missing key reads as null too.
  T? readOptional<T>(
    Map<String, Object?> map,
    String path,
    String key,
    T? Function(Object?, String) reader,
  ) => map[key] == null ? null : reader(map[key], join(path, key));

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

  /// Reports every key of [map] not in [known]. A key is shown cut to 64
  /// characters, and JSON-escaped in quotes unless it is plain letters,
  /// digits, `_` and `-`.
  void rejectUnknown(Map<String, Object?> map, String path, Set<String> known) {
    for (final key in map.keys) {
      if (!known.contains(key)) {
        final cut = key.runes.length <= 64
            ? key
            : String.fromCharCodes(key.runes.take(64));
        final shown = _plainKey.hasMatch(cut) ? cut : jsonEncode(cut);
        add(
          ConfigProblemCode.unknownField,
          join(path, shown),
          '$shown is not a field this schema defines',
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
  /// fraction is refused, and so is one too large to be an integer; a runtime
  /// that cannot tell `1.0` from `1` accepts both.
  int? integer(Object? v, String path, {int? min, int? max}) {
    final label = _label(path);
    if (v is double && v.isNaN) {
      add(ConfigProblemCode.outOfRange, path, '$label must be an integer');
      return null;
    }
    if (v is double && v.isInfinite) {
      add(ConfigProblemCode.outOfRange, path, '$label is too large');
      return null;
    }
    if (v is! int) {
      if (v is double && v.abs() >= 9007199254740992) {
        add(ConfigProblemCode.outOfRange, path, '$label is too large');
      } else if (v is double) {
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
        'schema $n is not one this reader supports',
      );
      return null;
    }
    return n;
  }

  /// Reads a configuration version.
  int? version(Object? v, String path) =>
      integer(v, path, min: 1, max: maxVersion);

  /// Reads the version of a NoPorts package: 1 to
  /// [maxPackageVersionCharacters] characters of `0-9`, `A-Z`, `a-z`, `.`, `+`
  /// and `-`.
  String? packageVersion(Object? v, String path) {
    final s = string(v, path);
    if (s == null) return null;
    if (s.isEmpty || s.length > maxPackageVersionCharacters) {
      add(
        ConfigProblemCode.wrongLength,
        path,
        '${_label(path)} must be 1 to $maxPackageVersionCharacters '
        'characters, found ${s.length}',
      );
      return null;
    }
    if (!_packageVersion.hasMatch(s)) {
      add(
        ConfigProblemCode.invalidPackageVersion,
        path,
        '${_label(path)} must hold only 0-9, A-Z, a-z, ., + and -',
      );
      return null;
    }
    return s;
  }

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

  /// Reads a status id.
  String? statusId(Object? v, String path) {
    final s = string(v, path);
    if (s == null) return null;
    if (!isStatusId(s)) {
      add(
        ConfigProblemCode.invalidStatusId,
        path,
        '${_label(path)} must be 32 lower-case hex digits',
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
    final value = values.asNameMap()[s];
    if (value == null) {
      add(
        ConfigProblemCode.unknownValue,
        path,
        '${_label(path)} must be one of ${values.map((e) => e.name).join(', ')}',
      );
    }
    return value;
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
  if (s.length > 253) return false;
  return s.split('.').every(_dnsLabel.hasMatch);
}

/// Parses an RFC 3339 UTC timestamp, or returns null. A date or time the SDK
/// would shift to another one, such as month 00 or 30 February, is refused.
DateTime? parseTimestamp(String s) {
  if (!_timestamp.hasMatch(s)) return null;
  final at = DateTime.tryParse(s);
  if (at == null) return null;
  return at.toIso8601String().startsWith(s.substring(0, 19)) ? at : null;
}

/// Whether [text] takes more than [maxRecordBytes] bytes as UTF-8.
bool isTooLarge(String text) =>
    text.length > maxRecordBytes || utf8.encode(text).length > maxRecordBytes;
