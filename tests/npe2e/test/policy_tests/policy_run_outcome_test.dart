import 'package:npe2e/policy_tests/policy_tests.dart';
import 'package:test/test.dart';

void main() {
  group('checkPolicyRunOutcome', () {
    test('when no policy test ran, then the run fails', () {
      expect(
        () => checkPolicyRunOutcome(totalTests: 0, failedCount: 0),
        throwsA(
          predicate(
            (e) => e.toString().contains('no policy tests ran'),
            'an exception saying no policy tests ran',
          ),
        ),
        reason: 'a run that tested nothing must not pass',
      );
    });

    test('when a policy test failed, then the run fails', () {
      expect(
        () => checkPolicyRunOutcome(totalTests: 2, failedCount: 1),
        throwsA(
          predicate(
            (e) => e.toString().contains('1 policy test(s) failed'),
            'an exception counting the failed tests',
          ),
        ),
        reason: 'a run with a failed test must not pass',
      );
    });

    test('when every policy test passed, then the run passes', () {
      expect(
        () => checkPolicyRunOutcome(totalTests: 2, failedCount: 0),
        returnsNormally,
        reason: 'a run whose tests all passed must pass',
      );
    });
  });
}
