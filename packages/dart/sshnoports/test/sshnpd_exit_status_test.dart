import 'package:noports_core/sshnpd.dart';
import 'package:sshnoports/src/commands/sshnpd.dart';
import 'package:test/test.dart';

void main() {
  group('Given a daemon that refused to start', () {
    test('when its configuration does not resolve, then it exits with 78', () {
      expect(sshnpdExitStatus(SshnpdConfigurationError('no Atsign')), 78);
      expect(configurationExitStatus, 78);
    });

    test('when it could not find its keys file, then it exits with 1', () {
      expect(
        sshnpdExitStatus(ArgumentError('Unable to find .atKeys file: /k')),
        1,
      );
    });
  });
}
