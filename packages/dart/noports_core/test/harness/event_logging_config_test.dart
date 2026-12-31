import 'dart:async';

import 'package:at_client/at_client.dart' hide StringBuffer;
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

void main() {
  const daemon = NoPortsHarness.daemonAtSign;
  const policy = '@policy';
  const events = '@events';
  const device = NoPortsHarness.device;

  /// Starts an events receiver sharing its config with [policy], and a
  /// policy service on [policy] that shares it on with each daemon that asks.
  Future<NoPortsHarness> startPolicyService() async {
    final harness = NoPortsHarness.create(atSigns: {daemon, policy, events});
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
    await NPAImpl(
      atClient: await harness.openClient(
        policy,
        namespace: DefaultArgs.namespace,
      ),
      homeDirectory: harness.home.path,
      handler: _Rules({daemon.toAtsign()}),
      eventLoggingAtsign: events.toAtsign(),
    ).run();
    return harness;
  }

  /// Starts a daemon with [grants] and waits up to 3 seconds, less than its
  /// retry's 5, for it to fetch its config; returns the keys of the
  /// notifications its atServer received from [policy].
  Future<List<String>> startAndAwaitConfig(
    NoPortsHarness harness,
    Map<String, String> grants,
  ) async {
    final fetched = Completer<void>();
    final sshnpd = await harness.startDaemon(
      permitOpen: ['localhost:22'],
      managerAtsigns: const [],
      policyAtSign: policy,
      enrollment: harness.server[daemon].enroll(
        appName: 'noports',
        deviceName: device,
        namespaces: grants,
      ),
      configure: (d) {
        d.logger.logger.level = Level.ALL;
        d.logger.logger.onRecord.listen((r) {
          if (r.message.startsWith('Fetched event logging config')) {
            if (!fetched.isCompleted) fetched.complete();
          }
        });
      },
    );
    await fetched.future.timeout(const Duration(seconds: 3));
    expect(sshnpd.elc, isNotNull);
    return [
      for (final n in harness.server[daemon].received)
        if (n.from == policy) n.key,
    ];
  }

  group('sshnpd learns its event logging config without waiting at start', () {
    test('The daemon fetches the config when its atServer says it has been'
        ' shared', () async {
      final harness = await startPolicyService();

      final notified = await startAndAwaitConfig(harness, {
        'sshnp': 'rw',
        'sshrvd': 'rw',
      });

      expect(notified, contains('$daemon:config.events.logging.sshnp$policy'));
    });

    test('A device-named daemon fetches its own device\'s config when its'
        ' atServer says it has been shared', () async {
      final harness = await startPolicyService();

      final notified = await startAndAwaitConfig(harness, {
        '$device.sshnp': 'rw',
        '$device.devices.policy.sshnp': 'rw',
        '$device.sessions.relays.sshnp': 'rw',
      });

      expect(
        notified,
        contains('$daemon:config.events.logging.$device.sshnp$policy'),
      );
    });
  });
}
