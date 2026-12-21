import 'dart:async';

import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';

import 'noports_harness.dart';

void main() {
  test(
    'a harness tears down every daemon it started, not only the last',
    () async {
      final periodic = <({Duration period, Timer timer})>[];
      final spec = ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, period, callback) {
          final timer = parent.createPeriodicTimer(zone, period, callback);
          periodic.add((period: period, timer: timer));
          return timer;
        },
      );

      // NOTE: tear-downs run last-added first, so this one runs once the
      // harness has torn down
      addTearDown(() {
        final active = [
          for (final t in periodic)
            if (t.timer.isActive) t.period,
        ];
        expect(
          periodic.where(
            (t) => t.period == DefaultSshnpdArgs.policyHeartbeatFrequency,
          ),
          hasLength(2),
          reason: 'each of the two policy daemons starts a heartbeat timer',
        );
        expect(
          active,
          isEmpty,
          reason: 'no periodic timer is left running once the harness is down',
        );
      });

      await runZoned(() async {
        final harness = NoPortsHarness.create(
          atSigns: {'@alice', '@bob', '@carol', '@policy'},
        );
        for (final atSign in ['@bob', '@carol']) {
          await harness.startDaemon(
            atSign: atSign,
            permitOpen: ['127.0.0.1:22'],
            managerAtsigns: const [],
            policyAtSign: '@policy',
          );
        }
      }, zoneSpecification: spec);
    },
  );
}
