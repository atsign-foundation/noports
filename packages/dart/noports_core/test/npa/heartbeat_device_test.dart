import 'package:noports_core/npa.dart';
import 'package:test/test.dart';

void main() {
  group('Given a heartbeat key', () {
    test(
      'when it is today\'s shape or a report, then the device is its label',
      () {
        expect(heartbeatDeviceName('@p:pump.devices.policy.sshnp@d'), 'pump');
        expect(
          heartbeatDeviceName('@p:report.pump.devices.policy.sshnp@d'),
          'pump',
        );
        expect(heartbeatDeviceName('report.pump.devices.policy.sshnp'), 'pump');
      },
    );

    test('when its label is in another case, then the device is folded', () {
      expect(heartbeatDeviceName('@p:Pump.devices.policy.SSHNP@d'), 'pump');
    });

    test(
      'when labels come before the device, then only the last one names it',
      () {
        expect(
          heartbeatDeviceName('@p:a.b.pump.devices.policy.sshnp@d'),
          'pump',
        );
      },
    );

    test(
      'when it carries no label before devices.policy, then it names none',
      () {
        expect(heartbeatDeviceName('@p:devices.policy.sshnp@d'), isNull);
        expect(heartbeatDeviceName('@p:pump.logs.policy.sshnp@d'), isNull);
        expect(heartbeatDeviceName('@p:pump.devices.policy.sshnpx@d'), isNull);
      },
    );
  });
}
