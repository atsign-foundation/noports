import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';

import 'fake_atserver.dart';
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

/// A policy service whose events config shares wait for [gate], recording
/// the namespace of each.
class _GatedShares extends NPAImpl {
  _GatedShares({
    required super.atClient,
    required super.homeDirectory,
    required super.handler,
    required super.eventLoggingAtsign,
  });

  final Completer<void> gate = Completer<void>();
  final List<String> namespaces = [];

  @override
  Future<void> shareEventLoggingConfigWithAtsigns({
    required AtEventConfig config,
    required List<Atsign> atSigns,
    required String namespace,
    Duration? ttl,
  }) async {
    namespaces.add(namespace);
    await gate.future;
  }
}

/// A policy service whose events config shares throw while [refuse] is set.
class _RefusableShares extends NPAImpl {
  _RefusableShares({
    required super.atClient,
    required super.homeDirectory,
    required super.handler,
    required super.eventLoggingAtsign,
    super.deviceConfigsPerAtsign,
    super.now,
  });

  bool refuse = false;

  @override
  Future<void> shareEventLoggingConfigWithAtsigns({
    required AtEventConfig config,
    required List<Atsign> atSigns,
    required String namespace,
    Duration? ttl,
  }) async {
    if (refuse) throw Exception('share refused');
    await super.shareEventLoggingConfigWithAtsigns(
      config: config,
      atSigns: atSigns,
      namespace: namespace,
      ttl: ttl,
    );
  }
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
    const second = '@second';
    const events = '@events';

    late NoPortsHarness harness;
    late _RefusableShares npa;
    late DateTime now;

    setUp(() async {
      now = DateTime.utc(2026, 12, 2, 9);
      harness = NoPortsHarness.create(
        atSigns: {policy, daemon, other, second, events},
      );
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
      npa = _RefusableShares(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign(), second.toAtsign()}),
        eventLoggingAtsign: events.toAtsign(),
        deviceConfigsPerAtsign: 2,
        now: () => now,
      );
      await npa.run();
    });

    /// [from] sends [policy] a heartbeat named [name], by default as its
    /// device [device] does when its grants are named for it, asking for an
    /// events config when [needsConfig], or holding [value] when given.
    Future<void> reportFrom(
      String device, {
      required bool needsConfig,
      String from = daemon,
      String? name,
      String? value,
    }) async {
      final atClient = await harness.openClient(
        from,
        namespace: DefaultArgs.namespace,
      );
      await atClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey.fromString(
            '$policy:${name ?? 'report.$device.devices.policy.sshnp'}$from',
          ),
          value:
              value ??
              jsonEncode({
                'devicename': device,
                if (needsConfig) 'needEventLoggingConfig': true,
              }),
        ),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
      );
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

    test('17 The policy service shares an events config for each device, up to'
        ' a limit', () async {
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

      await reportFrom('pump', needsConfig: true, from: second);

      expect(
        sharesIn('events.logging.pump.sshnp', to: second),
        1,
        reason: 'each Atsign has a limit of its own',
      );

      await reportFrom('valve', needsConfig: true, from: second);
      await reportFrom('tap', needsConfig: true, from: second);

      expect(sharesIn('events.logging.tap.sshnp', to: second), 0);
      expect(
        logs.records.where(
          (r) =>
              r.level >= Level.WARNING &&
              r.message.contains('Not sharing an events config'),
        ),
        hasLength(2),
        reason: 'each Atsign that reaches its limit is logged once',
      );
    });

    test('a device\'s events config expires after 24 hours, and the config'
        ' every device reads does not', () async {
      await reportFrom('pump', needsConfig: true);

      final device = harness.server[policy].recordAt(
        '$daemon:config.events.logging.pump.sshnp$policy',
      );
      expect(device, isNotNull);
      expect(device!.metadata['ttl'], 24 * 60 * 60 * 1000);
      expect(device.metadata['ttr'], -1);
      final every = harness.server[policy].recordAt(
        '$daemon:config.${DefaultArgs.eventLoggingNamespace}$policy',
      );
      expect(every, isNotNull);
      expect(every!.metadata['ttl'], isNull);
      expect(every.metadata['ttr'], -1);
    });

    test('a report shares a device\'s config again once its last share is'
        ' more than 12 hours old, and the config every device reads only once'
        ' a run', () async {
      await reportFrom('pump', needsConfig: true);
      expect(sharesIn(DefaultArgs.eventLoggingNamespace), 1);
      expect(sharesIn('events.logging.pump.sshnp'), 1);

      now = now.add(const Duration(hours: 12));
      await reportFrom('pump', needsConfig: true);
      expect(
        sharesIn('events.logging.pump.sshnp'),
        1,
        reason: 'exactly 12 hours is not more than 12',
      );

      now = now.add(const Duration(milliseconds: 1));
      await reportFrom('pump', needsConfig: false);
      expect(
        sharesIn('events.logging.pump.sshnp'),
        2,
        reason: 'any report renews a share more than 12 hours old',
      );
      expect(
        sharesIn(DefaultArgs.eventLoggingNamespace),
        1,
        reason: 'the config every device reads is shared once a run',
      );
      expect(
        sharesIn('events.logging.meter.sshnp'),
        0,
        reason: 'a device never shared still needs a report that asks',
      );

      now = now.add(const Duration(hours: 1));
      await reportFrom('pump', needsConfig: true);
      expect(sharesIn(DefaultArgs.eventLoggingNamespace), 1);
      expect(sharesIn('events.logging.pump.sshnp'), 2);
    });

    test('a device shared again does not count toward the device limit',
        () async {
      await reportFrom('pump', needsConfig: true);
      await reportFrom('valve', needsConfig: true);
      now = now.add(const Duration(hours: 13));
      await reportFrom('pump', needsConfig: false);

      expect(sharesIn('events.logging.pump.sshnp'), 2);
      expect(
        logs.records.where(
          (r) => r.message.contains('Not sharing an events config'),
        ),
        isEmpty,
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
      await reportFrom('valve', needsConfig: true);

      expect(
        sharesIn('events.logging.valve.sshnp'),
        1,
        reason: 'the report after it was served',
      );
      expect(sharesIn('events.logging.pump.sshnp', to: other), 0);
      expect(sharesIn(DefaultArgs.eventLoggingNamespace, to: other), 0);
    });

    test('the same device on two Atsigns gets a config for each', () async {
      await reportFrom('pump', needsConfig: true);
      await reportFrom('pump', needsConfig: true, from: second);

      expect(sharesIn('events.logging.pump.sshnp'), 1);
      expect(sharesIn('events.logging.pump.sshnp', to: second), 1);
    });

    test('a report whose key and Atsigns are not in canonical form gets its'
        ' config', () async {
      await reportFrom('meter', needsConfig: false);
      harness.server[policy].receiveAsIs(
        FakeNotification(
          id: 'a-report-not-canonical',
          from: '@Daemon',
          to: '@Policy',
          key: '@Po.licy:REPORT.Pump.devices.policy.sshnp@Dae.mon',
          value: jsonEncode({
            'devicename': 'Pump',
            'needEventLoggingConfig': true,
          }),
          operation: 'update',
          messageType: 'key',
          isEncrypted: false,
          metadata: null,
        ),
      );
      await Future.delayed(const Duration(milliseconds: 500));

      expect(sharesIn('events.logging.pump.sshnp'), 1);
      expect(
        sharesIn(DefaultArgs.eventLoggingNamespace),
        1,
        reason: 'the Atsign-wide config is shared once per Atsign',
      );
    });

    test(
      'a share that fails is logged, and tried again on the next report',
      () async {
        final Level level = npa.logger.logger.level;
        addTearDown(() => npa.logger.logger.level = level);
        npa.logger.logger.level = Level.INFO;
        harness.server[daemon].unreachable = true;
        await reportFrom('pump', needsConfig: true);
        expect(sharesIn('events.logging.pump.sshnp'), 0);
        expect(
          logs.records.where(
            (r) =>
                r.level == Level.WARNING &&
                r.message.contains(
                  'Failed to share the events config for device pump',
                ),
          ),
          hasLength(1),
        );

        harness.server[daemon].unreachable = false;
        await reportFrom('pump', needsConfig: true);
        expect(sharesIn('events.logging.pump.sshnp'), 1);
        expect(
          sharesIn(DefaultArgs.eventLoggingNamespace),
          1,
          reason: 'the Atsign-wide config is tried again too',
        );
      },
    );

    test('a renewal that fails is tried again on the next report, which'
        ' need not ask', () async {
      await reportFrom('pump', needsConfig: true);
      expect(sharesIn('events.logging.pump.sshnp'), 1);

      now = now.add(const Duration(hours: 12, milliseconds: 1));
      npa.refuse = true;
      await reportFrom('pump', needsConfig: false);
      expect(sharesIn('events.logging.pump.sshnp'), 1);

      npa.refuse = false;
      await reportFrom('pump', needsConfig: false);
      expect(
        sharesIn('events.logging.pump.sshnp'),
        2,
        reason: 'a failed renewal keeps the device as shared, and due',
      );
    });

    test(
      'a report naming a device the pattern refuses gets no config',
      () async {
        await reportFrom('a' * 37, needsConfig: true);

        expect(
          sharesIn(DefaultArgs.eventLoggingNamespace),
          1,
          reason: 'the report reached the policy service',
        );
        expect(
          harness.server[policy].writes.where(
            (k) => k.contains('.events.logging.a'),
          ),
          isEmpty,
        );
      },
    );

    test('a report whose value is JSON but not an object gets no config,'
        ' and the report after it is served', () async {
      for (final body in ['[1]', '"x"', '7', 'null', 'true']) {
        await reportFrom('pump', needsConfig: true, value: body);
      }
      expect(sharesIn('events.logging.pump.sshnp'), 0);

      await reportFrom('valve', needsConfig: true);
      expect(sharesIn('events.logging.valve.sshnp'), 1);
    });

    test('a report whose value is not JSON gets no config', () async {
      await reportFrom('pump', needsConfig: true, value: 'this is not json');
      await reportFrom('valve', needsConfig: true);

      expect(sharesIn('events.logging.pump.sshnp'), 0);
      expect(
        sharesIn('events.logging.valve.sshnp'),
        1,
        reason: 'the report after it was served',
      );
    });
  });

  group('Given a policy service built with its defaults', () {
    test(
      'it shares an events config with at most 1,000 devices per Atsign',
      () async {
        final harness = NoPortsHarness.create(atSigns: {'@policy'});
        final npa = NPAImpl(
          atClient: await harness.openClient(
            '@policy',
            namespace: DefaultArgs.namespace,
          ),
          homeDirectory: harness.home.path,
          handler: _Rules({}),
          eventLoggingAtsign: null,
        );

        expect(npa.deviceConfigsPerAtsign, 1000);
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
      final Level level = npa.logger.logger.level;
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

  group('Given a policy service whose events config shares are slow', () {
    const policy = '@policy';
    const daemon = '@daemon';
    const events = '@events';

    test('two reports for one device while a share is under way share one'
        ' config', () async {
      final harness = NoPortsHarness.create(atSigns: {policy, daemon, events});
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
      final npa = _GatedShares(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign()}),
        eventLoggingAtsign: events.toAtsign(),
      );
      await npa.run();
      final atClient = await harness.openClient(
        daemon,
        namespace: DefaultArgs.namespace,
      );
      for (var i = 0; i < 2; i++) {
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
      }
      for (var i = 0; i < 50 && npa.namespaces.length < 2; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      expect(
        npa.namespaces,
        hasLength(2),
        reason: 'each report is waiting on a share',
      );

      npa.gate.complete();
      await Future.delayed(const Duration(milliseconds: 200));

      expect(
        npa.namespaces.where((n) => n == 'events.logging.pump.sshnp'),
        hasLength(1),
      );
      expect(
        npa.namespaces.where((n) => n == DefaultArgs.eventLoggingNamespace),
        hasLength(1),
        reason: 'the Atsign-wide config is shared once too',
      );
    });
  });
}
