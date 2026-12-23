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

  group('Given what a refusal prints', () {
    test('when the error is a message alone, then it is the message', () {
      expect(sshnpdRefusal(SshnpdConfigurationError('no Atsign')), 'no Atsign');
      expect(sshnpdRefusal(ArgumentError('no keys file')), 'no keys file');
    });

    test('when the error names what was wrong, then it is printed whole', () {
      for (final ArgumentError e in [
        ArgumentError.value(70000, 'port', 'out of range'),
        ArgumentError.notNull('port'),
        RangeError.range(70000, 1, 65535, 'port'),
        ArgumentError(),
      ]) {
        expect(sshnpdRefusal(e), '$e');
      }
      expect(
        sshnpdRefusal(ArgumentError.value(70000, 'port', 'out of range')),
        allOf(contains('port'), contains('70000')),
      );
    });
  });
}
