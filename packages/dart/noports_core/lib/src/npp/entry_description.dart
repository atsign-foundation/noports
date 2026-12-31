const int _maxLabelLength = 500;
const int _maxTags = 10;
const int _maxRefLength = 200;

final RegExp _tag = RegExp(r'^[a-z0-9_-]{1,20}$');

/// Controls, format characters other than the zero-width joiner and
/// non-joiner, separators and unpaired surrogates.
final RegExp _notInRef = RegExp(
  r'(?![\u200C\u200D])[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}\p{Zs}]',
  unicode: true,
);

/// [_notInRef], but for a plain space.
final RegExp _notInLabel = RegExp(
  r'(?![ \u200C\u200D])[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}\p{Zs}]',
  unicode: true,
);

/// Why [label] can't be an entry's label, or null when it can.
String? labelProblem(String? label) {
  if (label == null) {
    return null;
  }
  if (label.isEmpty || label.runes.length > _maxLabelLength) {
    return 'Invalid label: it must be 1 to $_maxLabelLength characters.';
  }
  if (label.startsWith(' ') || label.endsWith(' ')) {
    return 'Invalid label: it must not start or end with a space.';
  }
  if (_notInLabel.hasMatch(label)) {
    return 'Invalid label: it must not hold a line break, a tab, a control or '
        'formatting character, or any space other than a plain one.';
  }
  return null;
}

/// Why [tags] can't be an entry's tags, or null when they can.
String? tagsProblem(List<String>? tags) {
  if (tags == null) {
    return null;
  }
  if (tags.length > _maxTags) {
    return 'Invalid tags: there must be at most $_maxTags.';
  }
  if (!tags.every(_tag.hasMatch)) {
    return 'Invalid tags: each tag must be 1 to 20 characters of a-z, 0-9, - '
        'and _.';
  }
  if (tags.toSet().length != tags.length) {
    return 'Invalid tags: a tag must not be repeated.';
  }
  return null;
}

/// Why [ref] can't be an entry's ref, or null when it can.
String? refProblem(String? ref) {
  if (ref == null) {
    return null;
  }
  if (ref.isEmpty || ref.runes.length > _maxRefLength) {
    return 'Invalid ref: it must be 1 to $_maxRefLength characters.';
  }
  if (_notInRef.hasMatch(ref)) {
    return 'Invalid ref: it must not hold whitespace or a control or '
        'formatting character.';
  }
  return null;
}
