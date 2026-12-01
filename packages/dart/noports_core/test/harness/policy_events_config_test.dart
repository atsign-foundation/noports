import 'dart:convert';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';

import 'noports_harness.dart';

/// Rules naming [daemons], answering every check with a grant.
class _Rules implements NPARequestHandler {
  _Rules(this.daemons);

  final Set<Atsign> daemons;

  @override
  bool hasRulesFor(Atsign daemonAtsign) => daemons.contains(daemonAtsign);

  @override
  Future<NPAAuthCheckResponse> doAuthCheck(NPAAuthCheckRequest request) async =>
      NPAAuthCheckResponse(
        authorized: true,
        message: 'allowed',
        permitOpen: ['localhost:22'],
      );
}

/// Records every log line, so a test can check what was logged.
class _CapturingLoggingHandler implements LoggingHandler {
  final List<LogRecord> records = <LogRecord>[];

  @override
  void call(LogRecord record) => records.add(record);
}

void main() {
  final logs = _CapturingLoggingHandler();
  late LoggingHandler previousHandler;

  setUpAll(() {
    previousHandler = AtSignLogger.defaultLoggingHandler;
    AtSignLogger.defaultLoggingHandler = logs;
  });

  tearDownAll(() => AtSignLogger.defaultLoggingHandler = previousHandler);

  setUp(logs.records.clear);

  group('Given a policy service with event logging', () {
    const policy = '@policy';
    const daemon = '@daemon';
    const other = '@other';
    const events = '@events';

    late NoPortsHarness harness;

    setUp(() async {
      harness = NoPortsHarness.create(atSigns: {policy, daemon, other, events});
      final listener = AtEventListenerService(
        atClient: await harness.openClient(
          events,
          namespace: DefaultArgs.namespace,
        ),
      );
      await listener.shareEventLoggingConfigWithAtsigns(
        config: await listener.getOrCreateConfig(
          namespace: DefaultArgs.eventLoggingNamespace,
          ttln: 60 * 60 * 1000,
        ),
        atSigns: [policy.toAtsign()],
        namespace: DefaultArgs.eventLoggingNamespace,
      );
      final npa = NPAImpl(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign()}),
        eventLoggingAtsign: events.toAtsign(),
      )..deviceConfigsPerAtsign = 2;
      await npa.run();
    });

    /// [from] sends [policy] a heartbeat named [name], by default as its
    /// device [device] does when its grants are named for it, asking for an
    /// events config when [needsConfig], [times] times at once.
    Future<void> reportFrom(
      String device, {
      required bool needsConfig,
      String from = daemon,
      String? name,
      int times = 1,
    }) async {
      final atClient = await harness.openClient(
        from,
        namespace: DefaultArgs.namespace,
      );
      final key = AtKey.fromString(
        '$policy:${name ?? 'report.$device.devices.policy.sshnp'}$from',
      );
      final value = jsonEncode({
        'devicename': device,
        if (needsConfig) 'needEventLoggingConfig': true,
      });
      await Future.wait([
        for (var i = 0; i < times; i++)
          atClient.notificationService.notify(
            NotificationParams.forUpdate(key, value: value),
            waitForFinalDeliveryStatus: false,
            checkForFinalDeliveryStatus: false,
          ),
      ]);
      await atClient.stop();
      await Future.delayed(const Duration(milliseconds: 500));
    }

    /// How many times [policy] has shared an events config in [namespace]
    /// with [to].
    int sharesIn(String namespace, {String to = daemon}) => harness
        .server[policy]
        .writes
        .where((k) => k == '$to:config.$namespace$policy')
        .length;

    test('17 The policy service shares an events config per device, up to a'
        ' cap', () async {
      await reportFrom('meter', needsConfig: false);
      await reportFrom('pump', needsConfig: true);
      await reportFrom('pump', needsConfig: true);

      expect(
        sharesIn('events.logging.meter.sshnp'),
        0,
        reason: 'a report not asking for one gets none',
      );
      expect(sharesIn('events.logging.pump.sshnp'), 1);
      expect(
        sharesIn(DefaultArgs.eventLoggingNamespace),
        1,
        reason: 'the shared config.events.logging.sshnp stays as today',
      );

      await reportFrom('valve', needsConfig: true);
      await reportFrom('tap', needsConfig: true);
      await reportFrom('gauge', needsConfig: true);

      expect(sharesIn('events.logging.valve.sshnp'), 1);
      expect(
        sharesIn('events.logging.tap.sshnp'),
        0,
        reason: 'two devices is the limit this service was given',
      );
      expect(sharesIn('events.logging.gauge.sshnp'), 0);
      expect(
        logs.records.where(
          (r) =>
              r.level >= Level.WARNING &&
              r.message.contains('Not sharing an events config'),
        ),
        hasLength(1),
        reason: 'the limit is logged once per Atsign',
      );
    });

    test('a heartbeat in another shape gets no per-device config', () async {
      for (final name in [
        'pump.devices.policy.sshnp',
        'xreport.pump.devices.policy.sshnp',
        'report.pump.devices.policy.sshnpx',
      ]) {
        await reportFrom('pump', needsConfig: true, name: name);
      }

      expect(
        sharesIn(DefaultArgs.eventLoggingNamespace),
        1,
        reason: 'each heartbeat reached the policy service',
      );
      expect(sharesIn('events.logging.pump.sshnp'), 0);
    });

    test('a report from an Atsign with no rules gets no config', () async {
      await reportFrom('pump', needsConfig: true, from: other);

      expect(sharesIn('events.logging.pump.sshnp', to: other), 0);
      expect(sharesIn(DefaultArgs.eventLoggingNamespace, to: other), 0);
    });

    test('reports arriving together share one config', () async {
      await reportFrom('pump', needsConfig: true, times: 2);

      expect(sharesIn('events.logging.pump.sshnp'), 1);
    });

    test('a share that fails is tried again on the next report', () async {
      harness.server[daemon].unreachable = true;
      await reportFrom('pump', needsConfig: true);
      expect(sharesIn('events.logging.pump.sshnp'), 0);

      harness.server[daemon].unreachable = false;
      await reportFrom('pump', needsConfig: true);
      expect(sharesIn('events.logging.pump.sshnp'), 1);
    });

    test(
      'a report naming a device the pattern refuses gets no config',
      () async {
        await reportFrom('a' * 37, needsConfig: true);

        expect(
          harness.server[policy].writes.where(
            (k) => k.contains('.events.logging.a'),
          ),
          isEmpty,
        );
      },
    );
  });

  group('Given a policy service without event logging', () {
    const policy = '@policy';
    const daemon = '@daemon';

    late NoPortsHarness harness;

    test('a report asking for an events config gets none, quietly', () async {
      harness = NoPortsHarness.create(atSigns: {policy, daemon});
      final npa = NPAImpl(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign()}),
        eventLoggingAtsign: null,
      );
      final Level? level = npa.logger.logger.level;
      addTearDown(() => npa.logger.logger.level = level);
      npa.logger.logger.level = Level.INFO;
      await npa.run();
      final atClient = await harness.openClient(
        daemon,
        namespace: DefaultArgs.namespace,
      );
      await atClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey.fromString('$policy:report.pump.devices.policy.sshnp$daemon'),
          value: jsonEncode({
            'devicename': 'pump',
            'needEventLoggingConfig': true,
          }),
        ),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
      );
      await atClient.stop();
      await Future.delayed(const Duration(milliseconds: 500));

      expect(
        harness.server[policy].received.map((n) => n.key),
        contains('$policy:report.pump.devices.policy.sshnp$daemon'),
        reason: 'the report reached the policy service',
      );
      expect(
        harness.server[policy].writes.where((k) => k.contains('config.')),
        isEmpty,
      );
      expect(logs.records.where((r) => r.level >= Level.WARNING), isEmpty);
    });
  });
}
