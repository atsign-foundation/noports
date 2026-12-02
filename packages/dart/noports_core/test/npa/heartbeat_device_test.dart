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
      'when another device\'s heartbeat key is spelt inside it, then only the'
      ' final one names the device',
      () {
        expect(
          heartbeatDeviceName(
            '@p:valve.devices.policy.sshnp.pump.devices.policy.sshnp@d',
          ),
          'pump',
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
  });

  group('Given HeartbeatDeviceMismatches', () {
    test('when payloads name other devices, then each sender Atsign and device'
        ' is reported once', () {
      final mismatches = HeartbeatDeviceMismatches();

      final reports = [
        mismatches.report('@d', 'pump', 'valve'),
        mismatches.report('@D', 'pump', 'gate'),
        mismatches.report('@d', 'valve', 'pump'),
        mismatches.report('@e', 'pump', 'valve'),
        mismatches.report('@e', 'pump', 'valve'),
      ];

      expect(reports.map((r) => r != null), [true, false, true, true, false]);
      expect(
        reports.first,
        'A heartbeat from @d for device "pump" names device "valve" in its'
        ' payload; showing "pump", as its key names',
      );
    });

    test('when a payload names the same device in another case, or none, or the'
        ' key names none, then nothing is reported', () {
      final mismatches = HeartbeatDeviceMismatches();

      expect(mismatches.report('@d', 'pump', 'Pump'), isNull);
      expect(mismatches.report('@d', 'pump', null), isNull);
      expect(mismatches.report('@d', 'pump', ''), isNull);
      expect(mismatches.report('@d', null, 'valve'), isNull);
      expect(
        mismatches.report('@d', 'pump', 'valve'),
        isNotNull,
        reason: 'control: none of those was remembered',
      );
    });

    test('when a payload\'s name holds control or invisible characters or is'
        ' long, then the line quotes it on one line and clips it', () {
      final mismatches = HeartbeatDeviceMismatches();

      final String line = mismatches.report(
        '@d',
        'pump',
        'x"\n2026-12-02 WARNING \u001b[31m\u202e${'y' * 60}',
      )!;

      expect(line, isNot(contains('\n')));
      expect(line, isNot(contains('\u001b')));
      expect(line, isNot(contains('\u202e')));
      expect(
        line,
        contains(
          r'names device "x\"\n2026-12-02 WARNING \u001b[31m\u202eyyyyyy',
        ),
      );
      expect(line, contains('yyy..." in its payload'));
    });

    test('when its limit of pairs is reported, then it reports once that it has'
        ' stopped, and nothing after', () {
      final mismatches = HeartbeatDeviceMismatches(limit: 2);

      final reports = [
        for (final device in ['a1', 'a2', 'a3', 'a4'])
          mismatches.report('@d', device, 'valve'),
        mismatches.report('@d', 'a1', 'valve'),
      ];

      expect(reports.take(2), everyElement(startsWith('A heartbeat from')));
      expect(
        reports[2],
        'Not reporting further heartbeats whose payload names another'
        ' device: 2 Atsign and device pairs are reported already',
      );
      expect(reports.skip(3), everyElement(isNull));
    });

    test('when no limit is given, then it remembers 1,000 pairs', () {
      expect(HeartbeatDeviceMismatches().limit, 1000);
    });
  });
}
