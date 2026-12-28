/// Why a field or a whole record was refused.
enum ConfigProblemCode {
  /// The JSON text is over the size limit.
  tooLarge,

  /// The text is not JSON.
  invalidJson,

  /// A value has the wrong JSON type.
  wrongType,

  /// A required field is absent.
  missingField,

  /// A field the schema does not define is present.
  unknownField,

  /// A number that must be an integer has a fraction or an exponent.
  notAnInteger,

  /// An integer is outside its allowed range.
  outOfRange,

  /// A list has too many or too few entries.
  wrongCount,

  /// A string is too long or empty.
  wrongLength,

  /// A name does not follow the name rule.
  invalidName,

  /// A value is not a canonical Atsign.
  invalidAtsign,

  /// A value is not an IP address or a DNS name.
  invalidHost,

  /// A value is not an RFC 3339 UTC timestamp.
  invalidTimestamp,

  /// A package version holds a character outside `0-9 A-Z a-z . + -`.
  invalidPackageVersion,

  /// A status id is not 32 lower-case hex digits.
  invalidStatusId,

  /// The schema number is not one this package reads.
  unsupportedSchema,

  /// A string is not one of the values allowed.
  unknownValue,

  /// Two tunnels share a name.
  duplicateName,

  /// Two tunnels share a local port.
  duplicateLocalPort,

  /// A tunnel names the same relay twice.
  duplicateRelay,
}

/// One reason a record was refused, with the field it concerns.
final class ConfigProblem {
  /// What kind of problem this is; stable across releases.
  final ConfigProblemCode code;

  /// The offending field, such as `tunnels[0].remotePort`; empty for the
  /// whole value.
  final String path;

  /// A plain-English sentence saying what to change.
  final String message;

  /// Creates a problem.
  const ConfigProblem(this.code, this.path, this.message);

  @override
  bool operator ==(Object other) =>
      other is ConfigProblem &&
      other.code == code &&
      other.path == path &&
      other.message == message;

  @override
  int get hashCode => Object.hash(code, path, message);

  @override
  String toString() => path.isEmpty ? message : '$path: $message';
}

/// The outcome of parsing a record; read it by matching [Parsed] and
/// [Refused].
sealed class ParseResult<T> {
  const ParseResult();
}

/// A record that parsed with no problems.
final class Parsed<T> extends ParseResult<T> {
  /// The parsed record.
  final T value;

  /// Wraps a parsed [value].
  const Parsed(this.value);
}

/// A record that was refused.
final class Refused<T> extends ParseResult<T> {
  /// Every problem found; never empty.
  final List<ConfigProblem> problems;

  /// The version of a refused configuration, when its value was an object
  /// whose `version` was an integer in range, whatever else was wrong; null
  /// otherwise, and always null for a status.
  final int? version;

  /// Wraps the [problems] that refused the record.
  Refused(List<ConfigProblem> problems, {this.version})
    : assert(problems.isNotEmpty),
      problems = List.unmodifiable(problems);
}
