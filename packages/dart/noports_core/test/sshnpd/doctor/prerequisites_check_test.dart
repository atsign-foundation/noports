import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/sshnpd/doctor/checks/prerequisites_check.dart';
import 'package:noports_core/src/sshnpd/doctor/diagnostic_check.dart';
import 'package:noports_core/src/sshnpd/doctor/utils/platform_utils.dart';
import 'package:test/test.dart';

class MockPlatformUtils extends Mock implements PlatformUtils {}

/// Runs the prerequisites check on a platform holding only [present].
Future<CheckResult> runCheck(Set<String> present) {
  final platform = MockPlatformUtils();
  when(
    () => platform.isCommandAvailable(any()),
  ).thenAnswer((i) async => present.contains(i.positionalArguments.first));
  return PrerequisitesCheck(platform: platform).run({});
}

void main() {
  test(
    'passes on a device with curl and ssh-keygen but no ssh client',
    () async {
      final result = await runCheck({'curl', 'ssh-keygen'});

      expect(result.status, CheckStatus.pass, reason: result.message);
    },
  );

  test('fails on a device without ssh-keygen, naming it', () async {
    final result = await runCheck({'curl', 'ssh'});

    expect(result.status, CheckStatus.fail);
    expect(result.message, 'Missing required tools: ssh-keygen');
  });
}
