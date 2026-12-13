/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'package:at_commons/at_commons.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show LegacyRequestWarnings;
import 'package:test/test.dart';

void main() {
  const title =
      '21. A v6 daemon with "--no-allow-legacy-encryption" does not answer a legacy request';

  late DateTime now;
  LegacyRequestWarnings warnings({int capacity = 2}) =>
      LegacyRequestWarnings(capacity: capacity)..now = () => now;

  setUp(() => now = DateTime.utc(2026, 12, 5, 12));

  test('$title: at most once a minute for each sender', () {
    final w = warnings();
    final alice = '@alice'.toAtsign();
    expect(w.shouldWarn(alice), isTrue);
    now = now.add(const Duration(seconds: 59));
    expect(w.shouldWarn(alice), isFalse);
    now = now.add(const Duration(seconds: 1));
    expect(w.shouldWarn(alice), isTrue);
    expect(
      w.shouldWarn('@bob'.toAtsign()),
      isTrue,
      reason: 'another sender is warned about on its own account',
    );
  });

  test('$title: remembering a bounded number of senders', () {
    expect(LegacyRequestWarnings.defaultCapacity, 256);
    final w = warnings();
    expect(w.shouldWarn('@a'.toAtsign()), isTrue);
    expect(w.shouldWarn('@b'.toAtsign()), isTrue);
    expect(
      w.shouldWarn('@c'.toAtsign()),
      isFalse,
      reason:
          'a new sender is not warned about while every sender'
          ' remembered was warned about within the minute',
    );
    expect(
      w.shouldWarn('@a'.toAtsign()),
      isFalse,
      reason: 'and the ones remembered are still held to once a minute',
    );

    now = now.add(const Duration(minutes: 1));
    expect(
      w.shouldWarn('@c'.toAtsign()),
      isTrue,
      reason: 'senders warned about a minute ago make room',
    );
  });
}
