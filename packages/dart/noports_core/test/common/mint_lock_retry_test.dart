import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show ensureReachableWithin;
import 'package:test/test.dart';

class _Client extends Mock implements AtClient {}

void main() {
  setUpAll(() => registerFallbackValue(Duration.zero));

  /// How many times a client whose every ensureReachable fails with [error]
  /// is asked within three seconds.
  Future<int> asksFailingWith(Object error) async {
    final client = _Client();
    when(
      () => client.ensureReachable(any(), timeout: any(named: 'timeout')),
    ).thenAnswer(
      (_) async => AtReachabilityResult(AtReachability.failed, error: error),
    );
    final result = await ensureReachableWithin(
      client,
      'sshnp',
      const Duration(seconds: 3),
    );
    expect(result.error, same(error));
    return verify(
      () => client.ensureReachable('sshnp', timeout: any(named: 'timeout')),
    ).callCount;
  }

  group('A program asks again for a key only while another client holds its'
      ' mint lock', () {
    test('at_client\'s mint-lock refusal is asked again', () async {
      expect(
        await asksFailingWith(
          StateError(
            'another client of this atSign holds the mint lock for'
            ' @alice:sshnp and has published no advertisement yet, so this'
            ' client has no namespace key to seal to and must not mint a'
            ' second one; retry after the lock\'s ttl elapses',
          ),
        ),
        greaterThan(1),
      );
    });

    test('another refusal of the same type is not asked again', () async {
      expect(
        await asksFailingWith(
          StateError(
            'this client has no secret-sharing substrate or no key source to'
            ' file a namespace key in, so it mints none for sshnp',
          ),
        ),
        1,
      );
    });

    test('another type carrying the mint lock\'s words is not asked'
        ' again', () async {
      expect(
        await asksFailingWith(
          Exception('the atServer says another client holds the mint lock'),
        ),
        1,
      );
    });
  });
}
