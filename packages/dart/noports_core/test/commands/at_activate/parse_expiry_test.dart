import 'package:noports_core/src/commands/at_activate/at_activate.dart'
    show parseExpiry;
import 'package:test/test.dart';

void main() {
  group('at_activate enroll --expiry', () {
    test('reads every unit its help names', () {
      expect(
        parseExpiry('2d,1h,10m,20s,999ms'),
        const Duration(
          days: 2,
          hours: 1,
          minutes: 10,
          seconds: 20,
          milliseconds: 999,
        ),
      );
      expect(parseExpiry('1w'), const Duration(days: 7));
      expect(parseExpiry('1w, 1d'), const Duration(days: 8));
      expect(parseExpiry('5min'), const Duration(minutes: 5));
      expect(parseExpiry('3us'), const Duration(microseconds: 3));
      expect(parseExpiry('0ms'), Duration.zero);
      expect(parseExpiry('+1h'), const Duration(hours: 1));
      expect(parseExpiry('-1h'), const Duration(hours: -1));
    });

    test('refuses what it cannot read', () {
      for (final value in ['', '5', '5x', '1h,', 'h', '1.5h']) {
        expect(
          () => parseExpiry(value),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'Invalid duration format',
            ),
          ),
          reason: '"$value"',
        );
      }
    });

    test('refuses a unit given twice', () {
      for (final value in ['1h,2h', '1m,1min', '1ms,2ms']) {
        expect(
          () => parseExpiry(value),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'A unit is given more than once',
            ),
          ),
          reason: '"$value"',
        );
      }
    });
  });
}
