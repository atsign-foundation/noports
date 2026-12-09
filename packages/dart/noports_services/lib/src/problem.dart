import 'package:meta/meta.dart';

/// Why a field or a whole record was refused.
enum ConfigProblemCode {
  /// The encoded value is over the size limit.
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

  /// Two fields contradict each other.
  inconsistent,
}

/// One reason a record was refused, with the field it concerns.
@immutable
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

/// The outcome of parsing a record: the value, or the problems that refused it.
sealed class ParseResult<T> {
  const ParseResult();

  /// The parsed value, or null when it was refused.
  T? get value;

  /// The problems found; empty when the value parsed.
  List<ConfigProblem> get problems;

  /// Whether the value parsed.
  bool get isValid => value != null;
}

/// A record that parsed with no problems.
final class Parsed<T> extends ParseResult<T> {
  @override
  final T value;

  /// Wraps a parsed [value].
  const Parsed(this.value);

  @override
  List<ConfigProblem> get problems => const [];
}

/// A record that was refused; [problems] is never empty.
final class Refused<T> extends ParseResult<T> {
  @override
  final List<ConfigProblem> problems;

  /// Wraps the [problems] that refused the record.
  Refused(List<ConfigProblem> problems)
    : assert(problems.isNotEmpty),
      problems = List.unmodifiable(problems);

  @override
  T? get value => null;
}
