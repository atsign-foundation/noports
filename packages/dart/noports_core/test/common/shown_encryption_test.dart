import 'package:at_client/at_client.dart';
import 'package:noports_core/src/common/post_quantum.dart' show shownEncryption;
import 'package:test/test.dart';

/// A request naming [providerId] as the encryption it was sent under.
AtNotification naming(String providerId) => AtNotification.fromJson({
  'id': 'shown',
  'key': '@bob:ping.pump.sshnp@alice',
  'from': '@alice',
  'to': '@bob',
  'epochMillis': 0,
  'messageType': 'key',
  'isEncrypted': false,
  'metadata': {
    'appMetadata': {'providerId': providerId},
  },
});

void main() {
  group('A log line shows the encryption a request names', () {
    test('without control characters', () {
      expect(
        shownEncryption(naming('a\u0000b\u0007c\u001b[1md\u0085e')),
        'abc[1mde',
      );
    });

    test('without line or paragraph separators', () {
      expect(
        shownEncryption(naming('a\u2028SHOUT|forged\u2029b')),
        'aSHOUT|forgedb',
      );
    });

    test('without bidirectional controls', () {
      expect(
        shownEncryption(
          naming(
            'a\u200Eb\u200Fc\u202Ad\u202Be\u202Cf\u202Dg\u202Eh'
            '\u2066i\u2067j\u2068k\u2069l',
          ),
        ),
        'abcdefghijkl',
      );
    });

    test('cut to 40 code points, never inside a surrogate pair', () {
      final String shown = shownEncryption(naming('${'y' * 39}\u{1F600}zz'));
      expect(shown, '${'y' * 39}\u{1F600}...');
      expect(shown.runes.length, 43);
    });

    test('whole when it is at most 40 code points', () {
      expect(shownEncryption(naming('\u{1F600}' * 40)), '\u{1F600}' * 40);
    });
  });
}
