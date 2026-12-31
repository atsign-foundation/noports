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

    test('when labels other than report come before the device, then it names'
        ' none', () {
      expect(heartbeatDeviceName('@p:a.b.pump.devices.policy.sshnp@d'), isNull);
      expect(
        heartbeatDeviceName('@p:x.report.pump.devices.policy.sshnp@d'),
        isNull,
      );
    });

    test(
      'when another device\'s heartbeat key is spelt inside it, then it names'
      ' none',
      () {
        expect(
          heartbeatDeviceName(
            '@p:valve.devices.policy.sshnp.pump.devices.policy.sshnp@d',
          ),
          isNull,
        );
      },
    );

    test('when it carries no label before a final devices.policy.sshnp, then it'
        ' names none', () {
      expect(heartbeatDeviceName('@p:devices.policy.sshnp@d'), isNull);
      expect(heartbeatDeviceName('@p:.devices.policy.sshnp@d'), isNull);
      expect(heartbeatDeviceName('@p:pump.logs.policy.sshnp@d'), isNull);
      expect(heartbeatDeviceName('@p:pump.devices.policy.sshnpx@d'), isNull);
      expect(
        heartbeatDeviceName('@p:pump.devices.policy.sshnp.valve.sshnp@d'),
        isNull,
      );
    });

    test('when a dot in its shape is another character, then the shape does'
        ' not match there', () {
      expect(
        heartbeatDeviceName('@p:reportxpump.devices.policy.sshnp@d'),
        'reportxpump',
      );
      expect(heartbeatDeviceName('@p:pumpxdevices.policy.sshnp@d'), isNull);
      expect(heartbeatDeviceName('@p:pump.devicesxpolicy.sshnp@d'), isNull);
      expect(heartbeatDeviceName('@p:pump.devices.policyxsshnp@d'), isNull);
    });

    test('when an owner follows another owner, then it names none', () {
      expect(heartbeatDeviceName('@p:pump.devices.policy.sshnp@d@e'), isNull);
    });

    test('when its label is not a valid device name, then it names none', () {
      expect(heartbeatDeviceName('@p:p.devices.policy.sshnp@d'), isNull);
      expect(
        heartbeatDeviceName('@p:${'p' * 37}.devices.policy.sshnp@d'),
        isNull,
      );
      expect(heartbeatDeviceName('@p:pu mp.devices.policy.sshnp@d'), isNull);
      expect(
        heartbeatDeviceName('@p:${'p' * 36}.devices.policy.sshnp@d'),
        'p' * 36,
        reason: 'control: 36 characters is a valid device name',
      );
    });
  });
}
