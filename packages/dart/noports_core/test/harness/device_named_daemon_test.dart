import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/npt.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/src/common/enrollment_grants.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

/// Rules naming [daemons], granting every check they are asked.
class _Rules implements NPARequestHandler {
  _Rules(this.daemons, {this.held});

  final Set<Atsign> daemons;

  /// When given, a check about `@other` is answered only once it completes.
  final Future<void>? held;

  @override
  bool hasRulesFor(Atsign daemonAtsign) => daemons.contains(daemonAtsign);

  @override
  Future<NPAAuthCheckResponse> doAuthCheck(NPAAuthCheckRequest request) async {
    if (request.clientAtsign == '@other') await held;
    return NPAAuthCheckResponse(
      authorized: true,
      message: 'allowed',
      permitOpen: ['*:*'],
    );
  }
}

/// Keeps every log record it is handed.
class _Capturing implements LoggingHandler {
  _Capturing(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
}

/// A checker that allows every client it is asked about, and records them.
class _GivenChecker implements AuthChecker {
  final List<String> asked = [];

  @override
  Future<NPAAuthCheckResponse> mayConnect({
    required String clientAtsign,
  }) async {
    asked.add(clientAtsign);
    return NPAAuthCheckResponse(
      authorized: true,
      message: 'the given checker',
      permitOpen: ['*:*'],
    );
  }
}

void main() {
  const client = NoPortsHarness.clientAtSign;
  const daemon = NoPortsHarness.daemonAtSign;
  const relay = NoPortsHarness.relayAtSign;
  const policy = '@policy';
  const events = '@events';
  const other = '@other';
  const long = Timeout(Duration(seconds: 90));

  NoPortsHarness newHarness() => NoPortsHarness.create(
    atSigns: {client, daemon, relay, policy, events, other},
  );

  /// [device]'s enrollment on [daemon], holding [grants].
  FakeEnrollment enrollment(
    NoPortsHarness harness,
    Map<String, String> grants, {
    String device = NoPortsHarness.device,
  }) => harness.server[daemon].enroll(
    appName: 'noports',
    deviceName: device,
    namespaces: grants,
  );

  const wide = {'sshnp': 'rw', 'sshrvd': 'rw'};
  Map<String, String> narrowFor(String device) => {
    '$device.sshnp': 'rw',
    '$device.devices.policy.sshnp': 'rw',
    '$device.sessions.relays.sshnp': 'rw',
  };

  /// The keys of the notifications [to]'s atServer holds from [daemon].
  /// The Atsign Protocol's own shared-key notifications are left out.
  List<String> sent(NoPortsHarness harness, {required String to}) => [
    for (final n in harness.server[to].received)
      if (n.from == daemon && !n.key.contains(':shared_key@')) n.key,
  ];

  /// Every log record [sshnpd] writes from now on.
  List<LogRecord> logsOf(SshnpdImpl sshnpd) {
    final records = <LogRecord>[];
    sshnpd.logger.logger.level = Level.ALL;
    final sub = sshnpd.logger.logger.onRecord.listen(records.add);
    addTearDown(sub.cancel);
    return records;
  }

  /// Waits up to [within] for [done], polling.
  Future<void> until(
    bool Function() done, {
    Duration within = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(within);
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Starts an events receiver on [events] sharing its config with [policy],
  /// and a policy service on [policy] on this release granting every check
  /// about [daemon].
  Future<void> startPolicyService(
    NoPortsHarness harness, {
    Future<void>? held,
  }) async {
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
      handler: _Rules({daemon.toAtsign()}, held: held),
      eventLoggingAtsign: events.toAtsign(),
    ).run();
  }

  /// Runs an npt from [client] to [device] through [relay] to an echo
  /// server, and checks that bytes come back.
  Future<void> runSession(
    NoPortsHarness harness,
    int echoPort, {
    String device = NoPortsHarness.device,
  }) async {
    final npt = Npt.create(
      params: NptParams(
        clientAtSign: client,
        sshnpdAtSign: daemon,
        srvdAtSign: relay,
        remoteHost: '127.0.0.1',
        remotePort: echoPort,
        device: device,
        localPort: 0,
        localHost: '127.0.0.1',
        inline: true,
        timeout: const Duration(seconds: 30),
      ),
      atClient: await harness.openClient(
        client,
        namespace: DefaultArgs.namespace,
      ),
    );
    addTearDown(npt.close);
    final localPort = await npt.run();
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      localPort,
    );
    addTearDown(socket.destroy);
    final echoed = Completer<String>();
    socket.listen((bytes) {
      if (!echoed.isCompleted) echoed.complete(utf8.decode(bytes));
    });
    socket.write('hello');
    expect(await echoed.future.timeout(const Duration(seconds: 10)), 'hello');
  }

  /// A daemon for [device] on [daemon] as [grants], with [policy] as its
  /// policy service and no managers, once it holds an events config, or
  /// after 10 s.
  Future<SshnpdImpl> startPolicedDaemon(
    NoPortsHarness harness,
    int echoPort,
    Map<String, String> grants, {
    String device = NoPortsHarness.device,
  }) async {
    final sshnpd = await harness.startDaemon(
      permitOpen: ['127.0.0.1:$echoPort'],
      managerAtsigns: const [],
      policyAtSign: policy,
      device: device,
      enrollment: enrollment(harness, grants, device: device),
    );
    await until(() => sshnpd.elc != null, within: const Duration(seconds: 10));
    return sshnpd;
  }

  /// Every record logged from now on, at info and above, start-up included.
  List<LogRecord> logsFromStart() {
    final records = <LogRecord>[];
    final rootLevel = AtSignLogger.root_level;
    final handler = AtSignLogger.defaultLoggingHandler;
    addTearDown(() {
      AtSignLogger.root_level = rootLevel;
      AtSignLogger.defaultLoggingHandler = handler;
    });
    AtSignLogger.root_level = 'info';
    AtSignLogger.defaultLoggingHandler = _Capturing(records);
    return records;
  }

  /// How many times [enrollment] has asked its atServer for an enrollment
  /// record, as a client whose keys record no grants does to learn its own.
  int grantsRequests(NoPortsHarness harness, FakeEnrollment enrollment) => [
    for (final c in harness.server.connections)
      if (c.enrollment == enrollment)
        for (final command in c.commands)
          if (command.startsWith('enroll:fetch')) command,
  ].length;

  /// The keys of the session locks [daemon]'s atServer has written, in
  /// order.
  List<String> locks(NoPortsHarness harness) => [
    for (final k in harness.server[daemon].writes)
      if (k.contains('.session_mutexes.')) k,
  ];

  final uuid = '[0-9a-f-]{36}';

  group('Given a policy service and an events receiver on the new release', () {
    test('4 A wide daemon on the new release keeps today\'s key names, and'
        ' takes its device\'s session lock too', () async {
      final harness = newHarness();
      await startPolicyService(harness);
      await harness.startRelay();
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(harness, echo.port, wide);
      expect(sshnpd.narrow, isFalse);
      expect(
        sshnpd.elc,
        isNotNull,
        reason: 'it fetched config.events.logging.sshnp',
      );
      expect(
        harness.server[daemon].recordAt(
          '$daemon:config.events.logging.harness.sshnp$policy',
        ),
        isNull,
        reason: 'no device config was shared for it to fetch',
      );

      await runSession(harness, echo.port);
      await until(() => sent(harness, to: events).isNotEmpty);

      expect(
        sent(harness, to: policy),
        contains('$policy:harness.devices.policy.sshnp$daemon'),
      );
      expect(
        sent(harness, to: policy).where((k) => k.contains('.auth_checks.')),
        [
          matches(
            RegExp(
              '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.sshnp'
              '$daemon\$',
            ),
          ),
        ],
      );
      expect(sent(harness, to: events), isNotEmpty);
      expect(
        sent(harness, to: events),
        everyElement(
          matches(
            RegExp('^$events:[a-z0-9]+\\.events\\.logging\\.sshnp$daemon\$'),
          ),
        ),
      );
      expect(sent(harness, to: relay).where((k) => k.contains(':logging.')), [
        matches(RegExp('^$relay:logging\\.$uuid\\.sessions\\.sshrvd$daemon\$')),
      ]);
      final held = locks(harness);
      expect(
        held,
        hasLength(2),
        reason: 'it takes its device\'s lock, then the one every device shares',
      );
      final sid = held.first.split('.').first;
      expect(held, [
        '$sid.session_mutexes.harness.sshnp$daemon',
        '$sid.session_mutexes.sshnp$daemon',
      ]);
    }, timeout: long);

    test('a narrow daemon logs nothing at warning about its policy service\'s'
        ' answers and config share', () async {
      final records = <LogRecord>[];
      final rootLevel = AtSignLogger.root_level;
      final handler = AtSignLogger.defaultLoggingHandler;
      addTearDown(() {
        AtSignLogger.root_level = rootLevel;
        AtSignLogger.defaultLoggingHandler = handler;
      });
      AtSignLogger.root_level = 'info';
      AtSignLogger.defaultLoggingHandler = _Capturing(records);
      final harness = newHarness();
      await startPolicyService(harness);
      await harness.startRelay();
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(
        harness,
        echo.port,
        narrowFor(NoPortsHarness.device),
      );
      expect(sshnpd.narrow, isTrue);

      await runSession(harness, echo.port);
      await until(() => sent(harness, to: events).isNotEmpty);

      expect(
        records.where(
          (r) => r.message.contains('Fetched event logging config'),
        ),
        isNotEmpty,
        reason: 'the daemon\'s own records are captured',
      );
      expect(
        records
            .where((r) => r.level >= Level.WARNING)
            .map((r) => r.message)
            .where((m) => m.contains('names no request this daemon handles')),
        isEmpty,
      );
    }, timeout: long);

    test(
      '7 A narrow daemon uses key names that carry its device\'s name',
      () async {
        final harness = newHarness();
        await startPolicyService(harness);
        await harness.startRelay();
        final echo = await startEchoServer();
        final sshnpd = await startPolicedDaemon(
          harness,
          echo.port,
          narrowFor(NoPortsHarness.device),
        );
        expect(sshnpd.narrow, isTrue);
        expect(sshnpd.elc, isNotNull, reason: 'it fetched its events config');

        await runSession(harness, echo.port);
        await until(() => sent(harness, to: events).isNotEmpty);

        expect(
          sent(harness, to: policy),
          contains('$policy:report.harness.devices.policy.sshnp$daemon'),
        );
        expect(
          sent(harness, to: policy).where((k) => k.contains('.auth_checks.')),
          [
            matches(
              RegExp(
                '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.harness'
                '\\.sshnp$daemon\$',
              ),
            ),
          ],
        );
        expect(sent(harness, to: events), isNotEmpty);
        expect(
          sent(harness, to: events),
          everyElement(
            matches(
              RegExp(
                '^$events:[a-z0-9]+\\.events\\.logging\\.harness\\.sshnp$daemon\$',
              ),
            ),
          ),
        );
        expect(sent(harness, to: relay).where((k) => k.contains(':logging.')), [
          matches(
            RegExp(
              '^$relay:logging\\.$uuid\\.harness\\.sessions\\.relays\\.sshnp'
              '$daemon\$',
            ),
          ),
        ]);
        expect(locks(harness), [
          matches(
            RegExp('^$uuid\\.session_mutexes\\.harness\\.sshnp$daemon\$'),
          ),
        ]);
      },
      timeout: long,
    );

    test('29 A daemon whose device name cannot name a namespace of its own'
        ' never names a key or a lock for its device', () async {
      const device = 'relays';
      final harness = newHarness();
      await startPolicyService(harness);
      await harness.startRelay();
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(
        harness,
        echo.port,
        wide,
        device: device,
      );
      expect(sshnpd.elc, isNotNull, reason: 'it fetched its events config');

      await runSession(harness, echo.port, device: device);
      await until(() => sent(harness, to: events).isNotEmpty);

      expect(
        sent(harness, to: policy),
        contains('$policy:relays.devices.policy.sshnp$daemon'),
      );
      expect(
        sent(harness, to: policy).where((k) => k.contains('.auth_checks.')),
        [
          matches(
            RegExp(
              '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.sshnp'
              '$daemon\$',
            ),
          ),
        ],
      );
      expect(sent(harness, to: events), isNotEmpty);
      expect(
        sent(harness, to: events),
        everyElement(
          matches(
            RegExp('^$events:[a-z0-9]+\\.events\\.logging\\.sshnp$daemon\$'),
          ),
        ),
      );
      expect(sent(harness, to: relay).where((k) => k.contains(':logging.')), [
        matches(RegExp('^$relay:logging\\.$uuid\\.sessions\\.sshrvd$daemon\$')),
      ]);
      expect(locks(harness), [
        matches(RegExp('^$uuid\\.session_mutexes\\.sshnp$daemon\$')),
      ]);

      final narrowGrants = enrollment(
        harness,
        narrowFor(device),
        device: device,
      );
      final managed = await harness.startDaemon(
        permitOpen: ['127.0.0.1:${echo.port}'],
        device: device,
        enrollment: narrowGrants,
      );
      expect(
        grantsRequests(harness, narrowGrants),
        0,
        reason: 'its device name cannot name a namespace of its own, so it'
            ' does not read its grants',
      );
      expect(managed.narrow, isFalse);
      await managed.stop();
      await managed.atClient.stop();
      harness.server[daemon].enrollFetchFault = (
        delay: Duration.zero,
        error: 'refused by the test',
        namespace: null,
      );
      final narrowed = await harness.startDaemon(
        permitOpen: ['127.0.0.1:${echo.port}'],
        managerAtsigns: const [],
        policyAtSign: policy,
        device: device,
        enrollment: narrowGrants,
      );
      final records = logsOf(narrowed);
      expect(
        narrowed.narrow,
        isFalse,
        reason:
            'the name rule wins over a narrow enrollment, and it starts'
            ' without learning its grants',
      );
      harness.server[daemon].enrollFetchFault = null;
      await narrowed.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      expect(
        records.where(
          (r) =>
              r.message.contains('Sending auth check request') &&
              r.message.contains(' under __rpcs.sshnp '),
        ),
        hasLength(1),
      );
    }, timeout: long);
  });

  group('Given a Dart daemon for "harness", with or without a policy'
      ' service', () {
    late Duration limit;
    setUp(() => limit = ownGrantsLimit);
    tearDown(() => ownGrantsLimit = limit);

    /// Whether [sshnpd], handling a session request, sends its atServer a
    /// write for the lock every device shares.
    Future<bool> writesSharedLock(
      NoPortsHarness harness,
      SshnpdImpl sshnpd,
    ) async {
      final sessionId = Uuid().v4();
      await sshnpd.tryAcquireSessionMutex(
        AtNotification(
          'notification-1',
          '$daemon:npt_request.${NoPortsHarness.device}.sshnp$client',
          client,
          daemon,
          DateTime.now().millisecondsSinceEpoch,
          'key',
          true,
          value: jsonEncode({
            'payload': {'sessionId': sessionId, 'direct': true},
            'signature': 'test-signature',
            'hashingAlgo': 'sha256',
            'signingAlgo': 'rsa2048',
          }),
        ),
        'npt_request',
      );
      return harness.server.connections
          .expand((c) => c.commands)
          .any(
            (c) =>
                c.startsWith('update') &&
                c.contains('$sessionId.session_mutexes.sshnp$daemon'),
          );
    }

    test('36 A Dart daemon learns its own grants when it starts, to learn'
        ' whether its enrollment is narrow and whether it takes the lock every'
        ' device shares', () async {
      final harness = newHarness();
      final records = logsFromStart();
      final primary = harness.server[daemon].primaryEnrollment;
      final rows = <(String, FakeEnrollment Function(), bool, bool)>[
        ('"sshnp:rw,sshrvd:rw"', () => enrollment(harness, wide), false, true),
        (
          '"sshnp:rw" alone',
          () => enrollment(harness, {'sshnp': 'rw'}),
          false,
          true,
        ),
        ('"*:rw"', () => enrollment(harness, {'*': 'rw'}), false, true),
        (
          'none: it runs on its Atsign\'s primary keys',
          () => primary,
          false,
          true,
        ),
        ('an empty list', () => enrollment(harness, {}), false, false),
        (
          'a narrow enrollment for "harness"',
          () => enrollment(harness, narrowFor(NoPortsHarness.device)),
          true,
          false,
        ),
        (
          '"harness.sshnp:rw" alone',
          () => enrollment(harness, {'harness.sshnp': 'rw'}),
          true,
          false,
        ),
        (
          'a narrow enrollment for "valve"',
          () => enrollment(harness, narrowFor('valve')),
          false,
          false,
        ),
        (
          '"sshnp:r"',
          () => enrollment(harness, {'sshnp': 'r'}),
          false,
          false,
        ),
      ];
      for (final policed in [true, false]) {
        for (final recorded in [false, true]) {
          for (final (grants, enrol, narrow, sharedLock) in rows) {
            final held = enrol();
            if (recorded && held == primary) continue;
            final String row =
                '$grants, ${recorded ? 'recorded in' : 'not in'} its keys,'
                ' ${policed ? 'with' : 'without'} a policy service';
            held.keysRecordGrants = recorded;
            records.clear();
            final requestsBefore = grantsRequests(harness, held);
            final sshnpd = await harness.startDaemon(
              permitOpen: ['*:*'],
              managerAtsigns: policed ? const [] : const [client],
              policyAtSign: policed ? policy : null,
              enrollment: held,
            );
            expect(sshnpd.narrow, narrow, reason: row);
            expect(
              grantsRequests(harness, held) - requestsBefore,
              recorded || held == primary ? 0 : 1,
              reason:
                  '$row: keys that record its grants answer with no request,'
                  ' and otherwise its atServer is asked once',
            );
            final said = records
                .where(
                  (r) =>
                      r.message.startsWith('Naming keys for device harness; ') ||
                      r.message.startsWith(
                        'Using the key names every device shares; ',
                      ),
                )
                .toList();
            expect(said, hasLength(1), reason: row);
            expect(
              said.single.message,
              startsWith(
                '${narrow ? 'Naming keys for device harness' : 'Using the key names every device shares'}'
                '; taking the session lock for device harness'
                '${sharedLock ? ', then the one every device shares' : ' alone'}'
                ': ',
              ),
              reason: '$row: it logs which it is and which locks it takes',
            );
            expect(
              said.single.message,
              held == primary
                  ? endsWith('it runs on its Atsign\'s primary keys')
                  : endsWith('its enrollment holds ${held.namespaces}'),
              reason: row,
            );
            for (var session = 0; session < 2; session++) {
              expect(
                await writesSharedLock(harness, sshnpd),
                sharedLock,
                reason:
                    '$row: it takes the lock every device shares only when'
                    ' its grants let it write it',
              );
            }
            await sshnpd.stop();
            await sshnpd.atClient.stop();
            expect(sshnpd.narrow, narrow, reason: '$row: it stays so');
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 4)));

    final faults =
        <(String, ({Duration delay, String? error, Object? namespace}), String)>[
      (
        'no answer within the limit',
        (delay: const Duration(seconds: 3), error: null, namespace: null),
        'its atServer gave no answer in',
      ),
      (
        'an error',
        (delay: Duration.zero, error: 'refused by the test', namespace: null),
        'refused by the test',
      ),
      (
        'a record with no namespaces',
        (delay: Duration.zero, error: null, namespace: null),
        'holds no namespaces',
      ),
      (
        'an access that is not text',
        (delay: Duration.zero, error: null, namespace: {'harness.sshnp': 5}),
        'holds an access that is not text',
      ),
    ];

    test(
      '37 A Dart daemon that cannot learn its grants does not start',
      () async {
        final harness = newHarness();
        ownGrantsLimit = const Duration(milliseconds: 500);
        for (final (policed, (failure, fault, why)) in [
          for (final policed in [true, false])
            for (final fault in faults) (policed, fault),
        ]) {
          final String fails =
              '$failure, ${policed ? 'with' : 'without'} a policy service';
          harness.server[daemon].enrollFetchFault = fault;
          final held = enrollment(harness, narrowFor(NoPortsHarness.device));
          final reported = sent(harness, to: policy);
          await expectLater(
            harness.startDaemon(
              permitOpen: ['*:*'],
              managerAtsigns: policed ? const [] : const [client],
              policyAtSign: policed ? policy : null,
              enrollment: held,
            ),
            throwsA(
              isA<SshnpException>().having(
                (e) => '$e',
                'message',
                allOf(
                  startsWith('Could not learn this daemon\'s grants: '),
                  contains(why),
                ),
              ),
            ),
            reason: '$fails: it does not start, and says why',
          );
          expect(harness.daemon!.initialized, isFalse, reason: fails);
          await expectLater(
            harness.daemon!.run(),
            throwsStateError,
            reason: '$fails: it does not run as a wide daemon instead',
          );
          expect(
            sent(harness, to: policy),
            reported,
            reason: '$fails: it reports to its policy service under no name',
          );

          final recording = enrollment(
            harness,
            narrowFor(NoPortsHarness.device),
          )..keysRecordGrants = true;
          int heartbeats() => sent(harness, to: policy)
              .where(
                (k) => k.contains(
                  'report.${NoPortsHarness.device}.devices.policy',
                ),
              )
              .length;
          final int heartbeatsBefore = heartbeats();
          final sshnpd = await harness.startDaemon(
            permitOpen: ['*:*'],
            managerAtsigns: policed ? const [] : const [client],
            policyAtSign: policed ? policy : null,
            enrollment: recording,
          );
          expect(
            sshnpd.narrow,
            isTrue,
            reason:
                '$fails: a daemon whose keys record its grants starts'
                ' whatever its atServer would answer',
          );
          expect(grantsRequests(harness, recording), 0, reason: fails);
          if (policed) {
            await until(() => heartbeats() > heartbeatsBefore);
            expect(
              heartbeats(),
              greaterThan(heartbeatsBefore),
              reason: '$fails: its first heartbeat reached the policy service',
            );
          }
          await sshnpd.stop();
        }
      },
      timeout: long,
    );
  });

  /// Starts a policy service and wide daemons for "harness" and "valve" on
  /// one Atsign, each asking it; returns them with the first's log. The
  /// service answers a check about `@other` only once [held] completes.
  Future<(SshnpdImpl, SshnpdImpl, List<LogRecord>)> siblings({
    Future<void>? held,
  }) async {
    final harness = newHarness();
    await startPolicyService(harness, held: held);
    final pump = await harness.startDaemon(
      permitOpen: ['*:*'],
      managerAtsigns: const [],
      policyAtSign: policy,
      enrollment: enrollment(harness, wide),
    );
    final valve = await harness.startDaemon(
      permitOpen: ['*:*'],
      managerAtsigns: const [],
      policyAtSign: policy,
      device: 'valve',
      enrollment: enrollment(harness, wide),
    );
    return (pump, valve, logsOf(pump));
  }

  /// The request id of the last check [records] show their daemon asking.
  Future<int> askedId(List<LogRecord> records) async {
    final pattern = RegExp(r'Sending auth check request.*"reqId":(\d+)');
    await until(() => records.any((r) => pattern.hasMatch(r.message)));
    final asked = records.lastWhere((r) => pattern.hasMatch(r.message));
    return int.parse(pattern.firstMatch(asked.message)![1]!);
  }

  /// Checks that [records] show the answer to request [id] reached their
  /// daemon, and that it logged that answer no higher than finer.
  Future<void> heardAtFiner(List<LogRecord> records, int id) async {
    bool names(LogRecord r) => r.message.contains('request id $id;');
    await until(() => records.any(names));
    final naming = [
      for (final r in records)
        if (r.message.contains('$id')) r,
    ];
    expect(
      naming.where(names),
      isNotEmpty,
      reason: 'the answer to $id reached this daemon',
    );
    expect(
      naming.where((r) => r.level > Level.FINER).map((r) => r.message),
      isEmpty,
      reason: 'and it logged that answer no higher than finer',
    );
  }

  group('Given a wide Dart daemon for "harness" and a wide Dart daemon for'
      ' "valve" on one Atsign, each with a policy service', () {
    test('43 A daemon logs no warning for the policy service\'s answer to'
        ' another daemon\'s check', () async {
      final release = Completer<void>();
      final (pump, valve, pumpLogs) = await siblings(held: release.future);
      final valveLogs = logsOf(valve);

      var ownDecided = false;
      final own = pump.authCheck(
        AtNotification.empty()
          ..from = other
          ..to = daemon,
      );
      unawaited(own.then((_) => ownDecided = true));
      final ownId = await askedId(pumpLogs);
      final valveAnswer = await valve.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      final valveId = await askedId(valveLogs);
      expect(valveAnswer.authorized, isTrue);

      await heardAtFiner(pumpLogs, valveId);
      expect(ownDecided, isFalse, reason: 'it was waiting on its own check');
      release.complete();
      expect(
        (await own).authorized,
        isTrue,
        reason: 'its own check is decided by its own answer',
      );
      expect(
        pumpLogs.where(
          (r) =>
              r.message.contains('Got auth check response') &&
              r.message.contains('$ownId'),
        ),
        hasLength(1),
      );
    }, timeout: long);
  });

  group('Given a wide Dart daemon that holds no check with an answer\'s'
      ' request id', () {
    test('when the policy Atsign\'s answer arrives, then it decides nothing'
        ' and logs no higher than finer', () async {
      final (pump, valve, pumpLogs) = await siblings();
      final valveLogs = logsOf(valve);

      await valve.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      await heardAtFiner(pumpLogs, await askedId(valveLogs));
      expect(
        pumpLogs.where((r) => r.message.contains('Got auth check response')),
        isEmpty,
        reason: 'it decides nothing by the answer',
      );
      expect(
        pumpLogs
            .where(
              (r) =>
                  r.level > Level.FINER &&
                  r.message.toLowerCase().contains('response'),
            )
            .map((r) => r.message),
        isEmpty,
        reason: 'holding no check, it logs no answer above finer',
      );
    }, timeout: long);
  });

  group('Given a daemon built with its own AuthChecker and a policy Atsign', () {
    test('when it runs, then the given checker decides a client that is not a'
        ' manager, and the daemon builds none of its own', () async {
      final harness = newHarness();
      final given = _GivenChecker();
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrollment(harness, wide),
        configure: (d) => d.authChecker = given,
      );

      final answer = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );

      expect(answer.authorized, isTrue, reason: 'the given checker decides');
      expect(answer.message, 'the given checker');
      expect(given.asked, [client]);
      expect(
        identical(sshnpd.authChecker, given),
        isTrue,
        reason: 'the daemon builds no checker of its own',
      );
      expect(
        sent(harness, to: policy).where((k) => k.contains('.auth_checks.')),
        isEmpty,
        reason: 'and asks its policy service nothing',
      );
    }, timeout: long);
  });

  group('Given a wide replica and a replica enrolled "sshnp:r" of the daemon'
      ' for "harness"', () {
    test('12 A daemon whose enrollment cannot write its device\'s lock'
        ' declines the session', () async {
      final harness = newHarness();
      await harness.startRelay();
      final echo = await startEchoServer();
      final replicas = [
        for (final grants in [
          wide,
          const {'sshnp': 'r', 'sshrvd': 'rw'},
        ])
          await harness.startDaemon(
            permitOpen: ['127.0.0.1:${echo.port}'],
            enrollment: enrollment(harness, grants),
          ),
      ];
      final logs = [for (final replica in replicas) logsOf(replica)];
      final clientAtClient = await harness.openClient(
        client,
        namespace: DefaultArgs.namespace,
      );

      for (var i = 0; i < 3; i++) {
        final npt = Npt.create(
          params: NptParams(
            clientAtSign: client,
            sshnpdAtSign: daemon,
            srvdAtSign: relay,
            remoteHost: '127.0.0.1',
            remotePort: echo.port,
            device: NoPortsHarness.device,
            localPort: 0,
            localHost: '127.0.0.1',
            inline: true,
            timeout: const Duration(seconds: 30),
          ),
          atClient: clientAtClient,
        );
        addTearDown(npt.close);
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          await npt.run(),
        );
        addTearDown(socket.destroy);
        final echoed = Completer<String>();
        socket.listen((bytes) {
          if (!echoed.isCompleted) echoed.complete(utf8.decode(bytes));
        });
        socket.write('session $i');
        expect(
          await echoed.future.timeout(const Duration(seconds: 10)),
          'session $i',
        );
      }
      await Future.delayed(const Duration(seconds: 2));

      int connectors(List<LogRecord> records) =>
          records.where((r) => r.message.contains('Started rv')).length;
      expect(connectors(logs[0]), 3);
      expect(
        connectors(logs[1]),
        0,
        reason: 'the read-only replica starts no relay connector',
      );
      expect(
        logs[1].where(
          (r) =>
              r.level == Level.SHOUT &&
              r.message.contains('refused its session mutex') &&
              r.message.contains('as unauthorized'),
        ),
        hasLength(3),
      );
    }, timeout: long);
  });

  group('Given a narrow daemon run with managers and no policy service', () {
    test(
      '6 A narrow daemon with no policy service needs only its first namespace',
      () async {
        final harness = newHarness();
        await harness.startRelay();
        final echo = await startEchoServer();
        await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          enrollment: enrollment(harness, {'harness.sshnp': 'rw'}),
        );
        final writesBefore = harness.server[daemon].writes.length;
        final sentBefore = {
          for (final to in [client, relay]) to: sent(harness, to: to).length,
        };

        await runSession(harness, echo.port);

        final accepted = [
          ...harness.server[daemon].writes.skip(writesBefore),
          for (final to in [client, relay])
            ...sent(harness, to: to).skip(sentBefore[to]!),
        ];
        final noports = accepted
            .where((k) => !k.contains('shared_key') && !k.contains('publickey'))
            .toList();
        expect(noports, isNotEmpty);
        expect(
          noports,
          everyElement(matches(RegExp(r'\.harness\.sshnp@[^@:]+$'))),
        );
      },
      timeout: long,
    );
  });

  group('Given a narrow daemon for "harness" with event logging, and a relay'
      ' that does not serve relays.sshnp', () {
    test('23 A narrow daemon sends its logging config in its device\'s relay'
        ' namespace, whatever the relay serves', () async {
      final harness = newHarness();
      await startPolicyService(harness);
      await harness.startRelay(
        enrollment: harness.server[relay].enroll(
          appName: 'noports',
          deviceName: 'relay',
          namespaces: const {'sshrvd': 'rw'},
        ),
      );
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(
        harness,
        echo.port,
        narrowFor(NoPortsHarness.device),
      );
      expect(sshnpd.narrow, isTrue);
      expect(sshnpd.elc, isNotNull);
      final records = logsOf(sshnpd);

      await runSession(harness, echo.port);
      await until(
        () => sent(harness, to: relay).any((k) => k.contains(':logging.')),
      );
      await Future.delayed(const Duration(seconds: 1));

      expect(sent(harness, to: relay).where((k) => k.contains(':logging.')), [
        matches(
          RegExp(
            '^$relay:logging\\.$uuid\\.harness\\.sessions\\.relays\\.sshnp'
            '$daemon\$',
          ),
        ),
      ], reason: 'nothing goes as logging.<sid>.sessions.sshrvd');
      expect(
        records.where((r) => RegExp(r'\bserves?\b').hasMatch(r.message)),
        isEmpty,
        reason: 'it logs nothing about what the relay serves',
      );
      expect(
        [
          for (final n in harness.server[events].received)
            if (n.from == relay) n.key,
        ],
        isEmpty,
        reason: 'the relay logs no events for the session',
      );
    }, timeout: long);
  });

  group('Given a narrow daemon for "harness" and a policy service on a'
      ' release before this one', () {
    test('16 A narrow daemon behind an older policy service refuses its'
        ' clients, and says why', () async {
      final harness = newHarness();
      final older = AtRpc.server(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
        baseNameSpace: DefaultArgs.namespace,
        domainNameSpace: 'auth_checks',
        allowAll: true,
        enableRequestMutex: false,
        requestHandler: (request, from) async => AtRpcResp(
          reqId: request.reqId,
          respType: AtRpcRespType.success,
          payload: NPAAuthCheckResponse(
            authorized: true,
            message: 'allowed by the older service',
            permitOpen: ['*:*'],
          ).toJson(),
        ),
      );
      older.start();
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrollment(harness, narrowFor(NoPortsHarness.device)),
      );
      expect(sshnpd.narrow, isTrue);

      final started = DateTime.now();
      final answer = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      final took = DateTime.now().difference(started);
      await Future.delayed(const Duration(seconds: 1));

      expect(answer.authorized, isFalse);
      expect(
        answer.message,
        'Timed out waiting for authorizer response: no answer came from'
        ' $policy under __rpcs.harness.sshnp',
      );
      expect(took, greaterThanOrEqualTo(const Duration(milliseconds: 9500)));
      expect(took, lessThan(const Duration(seconds: 11)));
      expect(
        sent(harness, to: policy).where((k) => k.contains('.auth_checks.')),
        [
          matches(
            RegExp(
              '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.harness\\.sshnp'
              '$daemon\$',
            ),
          ),
        ],
        reason: 'it asks once, and under no other name',
      );
    }, timeout: long);
  });

  group('Given a narrow daemon for "harness" whose atServer refuses its'
      ' policy asks', () {
    test('when a client asks, then the daemon denies it with the refusal as'
        ' the cause', () async {
      final harness = newHarness();
      final enrolled = enrollment(harness, narrowFor(NoPortsHarness.device));
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrolled,
      );
      expect(sshnpd.narrow, isTrue);
      enrolled.namespaces['${NoPortsHarness.device}.sshnp'] = 'r';

      final answer = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );

      expect(answer.authorized, isFalse);
      expect(
        answer.message,
        allOf(
          startsWith('Could not ask the authorizer: '),
          contains('is not authorized to notify key: $policy:request.'),
          contains('.auth_checks.__rpcs.harness.sshnp$daemon'),
        ),
      );
    }, timeout: long);
  });

  group('Given a wide daemon for "harness" whose atServer refuses its policy'
      ' asks', () {
    test('a daemon denies at once, naming the cause, a second request from'
        ' the same client within 15 seconds of its first request, and does'
        ' not send again', () async {
      final harness = newHarness();
      final enrolled = enrollment(harness, {...wide});
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrolled,
      );
      expect(sshnpd.narrow, isFalse);
      expect(
        (sshnpd.authChecker as dynamic).rpc.answererNameSpace,
        isNull,
        reason: 'a wide daemon\'s checker names no answerer namespace',
      );
      enrolled.namespaces['sshnp'] = 'r';
      int asks() => [
        for (final c in harness.server.connections)
          if (c.enrollment == enrolled)
            for (final command in c.commands)
              if (command.startsWith('notify:') &&
                  command.contains('.auth_checks.'))
                command,
      ].length;
      Future<NPAAuthCheckResponse> check() => sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );

      final first = await check();
      expect(first.authorized, isFalse);
      expect(
        first.message,
        allOf(
          startsWith('Could not ask the authorizer: '),
          contains('is not authorized to notify key: $policy:request.'),
          contains('.auth_checks.__rpcs.sshnp$daemon'),
        ),
        reason: 'the failed send is the cause, not a timeout',
      );
      final asked = asks();
      expect(
        asked,
        isPositive,
        reason: 'the refused asks reached the atServer',
      );

      final second = Stopwatch()..start();
      final again = await check();
      second.stop();
      expect(asks(), asked, reason: 'nothing is sent again');
      expect(again.authorized, isFalse);
      expect(again.message, first.message, reason: 'it names the same cause');
      expect(
        second.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: 'the second request is denied at once',
      );
    }, timeout: long);
  });

  group('Given a wide daemon for "harness" whose policy service on the new'
      ' release grants every check', () {
    test('when its answer arrives before the daemon\'s send gives up, the'
        ' daemon applies the answer as soon as it arrives, and nothing'
        ' escapes', () async {
      final harness = newHarness();
      await startPolicyService(harness);
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(harness, echo.port, wide);
      final logs = logsOf(sshnpd);
      harness.server[daemon].deliverThenFail = (key) =>
          key.contains('.auth_checks.');
      int asks() => [
        for (final c in harness.server.connections)
          if (c.atSign.atSign == daemon)
            for (final command in c.commands)
              if (command.startsWith('notify:') &&
                  command.contains('.auth_checks.'))
                command,
      ].length;

      final answer = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      final decided = DateTime.now();

      expect(answer.authorized, isTrue, reason: 'the answer decides the check');
      expect(answer.message, 'allowed');
      final arrived = logs
          .firstWhere((r) => r.message.contains('Got auth check response'))
          .time;
      expect(
        decided.difference(arrived),
        lessThan(const Duration(seconds: 1)),
        reason: 'the answer is applied when it arrives, not when the send'
            ' gives up',
      );

      await until(() => asks() == 4, within: const Duration(seconds: 15));
      expect(
        asks(),
        4,
        reason: 'each reply was lost, so the ask was sent again until the send'
            ' gave up',
      );
      await Future.delayed(const Duration(seconds: 1));
    }, timeout: long);

    test('a client\'s policy decision serves its checks for 15 seconds from'
        ' its ask, and a later check asks again', () async {
      final harness = newHarness();
      await startPolicyService(harness);
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(harness, echo.port, wide);
      List<String> asks() => sent(
        harness,
        to: policy,
      ).where((k) => k.contains(':request.')).toList();
      Future<NPAAuthCheckResponse> check() => sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      Future<void> at(Duration since, DateTime started) =>
          Future.delayed(since - DateTime.now().difference(started));

      final started = DateTime.now();
      expect((await check()).authorized, isTrue);
      expect(asks(), hasLength(1));

      await at(const Duration(seconds: 13), started);
      expect((await check()).authorized, isTrue);
      expect(
        asks(),
        hasLength(1),
        reason: 'a check within 15 s of the ask shares its decision',
      );

      await at(const Duration(seconds: 16), started);
      expect(
        (sshnpd.authChecker as dynamic).completerMap,
        isEmpty,
        reason: 'the end of the window forgets its asks',
      );
      expect((await check()).authorized, isTrue);
      expect(
        asks(),
        hasLength(2),
        reason: 'a check after the window asks the policy service again',
      );
    }, timeout: long);
  });

  group('Given a narrow daemon for "harness" that has asked a policy check,'
      ' and has no decision yet', () {
    late NoPortsHarness harness;
    late SshnpdImpl sshnpd;
    late AtClient policyClient;
    late List<String> asks;

    setUp(() async {
      harness = newHarness();
      policyClient = await harness.openClient(
        policy,
        namespace: DefaultArgs.namespace,
      );
      sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrollment(harness, narrowFor(NoPortsHarness.device)),
      );
      expect(sshnpd.narrow, isTrue);
    });

    /// Sends [daemon], as [from], a success answer to request [id] under
    /// `harness.sshnp`, granting when [authorized].
    Future<void> answer(
      AtClient from,
      int id, {
      required bool authorized,
      required String message,
    }) async {
      await from.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'success.$id.auth_checks.__rpcs'
            ..sharedBy = from.getCurrentAtSign()
            ..sharedWith = daemon
            ..namespace = 'harness.sshnp'
            ..metadata = (Metadata()
              ..isPublic = false
              ..isEncrypted = true
              ..namespaceAware = false),
          value: jsonEncode(
            AtRpcResp(
              reqId: id,
              respType: AtRpcRespType.success,
              payload: NPAAuthCheckResponse(
                authorized: authorized,
                message: message,
                permitOpen: ['*:*'],
              ).toJson(),
            ).toJson(),
          ),
        ),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
      );
    }

    int idOf(String key) => int.parse(key.split('.')[1]);

    Future<int> asked() async {
      await until(
        () => (asks = sent(
          harness,
          to: policy,
        ).where((k) => k.contains('.auth_checks.')).toList()).isNotEmpty,
      );
      expect(asks, [
        matches(
          RegExp(
            '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.harness\\.sshnp'
            '$daemon\$',
          ),
        ),
      ]);
      return idOf(asks.single);
    }

    test('34 Only the policy Atsign\'s answer to a check\'s own request id'
        ' decides it', () async {
      final otherClient = await harness.openClient(
        other,
        namespace: DefaultArgs.namespace,
      );
      bool decided = false;
      final check = sshnpd
          .authCheck(
            AtNotification.empty()
              ..from = client
              ..to = daemon,
          )
          .whenComplete(() => decided = true);
      final id = await asked();

      await answer(
        otherClient,
        id,
        authorized: true,
        message: 'not from the policy Atsign',
      );
      await answer(
        policyClient,
        id + 1,
        authorized: true,
        message: 'another id',
      );
      await Future.delayed(const Duration(seconds: 1));
      expect(
        decided,
        isFalse,
        reason:
            'an answer from another Atsign or for another id decides nothing',
      );

      await answer(policyClient, id, authorized: true, message: 'first');
      await answer(policyClient, id, authorized: false, message: 'repeat');
      final result = await check;
      await Future.delayed(const Duration(seconds: 1));

      expect(result.authorized, isTrue);
      expect(result.message, 'first');
      final again = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      expect(again.message, 'first', reason: 'the repeat is ignored');
    }, timeout: long);

    test('an answer from the client\'s own Atsign decides nothing', () async {
      final clientClient = await harness.openClient(
        client,
        namespace: DefaultArgs.namespace,
      );
      bool decided = false;
      final check = sshnpd
          .authCheck(
            AtNotification.empty()
              ..from = client
              ..to = daemon,
          )
          .whenComplete(() => decided = true);
      final id = await asked();

      await answer(
        clientClient,
        id,
        authorized: true,
        message: 'not from the policy Atsign',
      );
      await Future.delayed(const Duration(seconds: 1));
      expect(
        decided,
        isFalse,
        reason: 'the client\'s own answer decides nothing',
      );

      await answer(policyClient, id, authorized: false, message: 'policy');
      final result = await check;
      expect(result.authorized, isFalse);
      expect(result.message, 'policy');
    }, timeout: long);
  });

  group('Given a narrow daemon for "harness" and a policy service on a'
      ' release before this one, with event logging, and no policy service on'
      ' this'
      ' release has shared "config.events.logging.harness.sshnp" with the'
      ' daemon within its ttl', () {
    /// [policy] shares an events config with [daemon] in each of
    /// [namespaces], as a policy service does, the last expiring after
    /// [ttl].
    Future<void> share(
      NoPortsHarness harness,
      List<String> namespaces, {
      required Duration ttl,
    }) async {
      final listener = AtEventListenerService(
        atClient: await harness.openClient(
          policy,
          namespace: DefaultArgs.namespace,
        ),
      );
      for (final namespace in namespaces) {
        await listener.shareEventLoggingConfigWithAtsigns(
          config: AtEventConfig(
            atSign: events.toAtsign(),
            topic: 'abcd1234.${DefaultArgs.eventLoggingNamespace}',
            ttln: 60000,
          ),
          atSigns: [daemon.toAtsign()],
          namespace: namespace,
          ttl: namespace == namespaces.last ? ttl : null,
        );
      }
    }

    test('a narrow daemon still finds a device config this release shared'
        ' within its ttl', () async {
      final harness = newHarness();
      await share(harness, [
        DefaultArgs.eventLoggingNamespace,
        DefaultArgs.deviceEventLoggingNamespace(NoPortsHarness.device),
      ], ttl: const Duration(minutes: 1));
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        policyAtSign: policy,
        enrollment: enrollment(harness, narrowFor(NoPortsHarness.device)),
      );
      expect(sshnpd.narrow, isTrue);
      await until(() => sshnpd.elc != null);
      expect(sshnpd.elc, isNotNull);
    }, timeout: long);

    test(
      '32 A narrow daemon behind an older policy service sends no events',
      () async {
        final harness = newHarness();
        await share(harness, [
          DefaultArgs.eventLoggingNamespace,
          DefaultArgs.deviceEventLoggingNamespace(NoPortsHarness.device),
        ], ttl: const Duration(seconds: 1));
        await Future.delayed(const Duration(seconds: 2));
        await harness.startRelay();
        final echo = await startEchoServer();
        final records = logsFromStart();
        final sshnpd = await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          policyAtSign: policy,
          enrollment: enrollment(harness, narrowFor(NoPortsHarness.device)),
        );
        expect(sshnpd.narrow, isTrue);

        await runSession(harness, echo.port);
        await Future.delayed(const Duration(seconds: 1));

        expect(sshnpd.elc, isNull);
        expect(
          records.where(
            (r) =>
                r.level == Level.INFO &&
                r.message.contains('No event logging config from $policy'),
          ),
          hasLength(1),
        );
        expect(sent(harness, to: events), isEmpty, reason: 'no events');
        expect(
          sent(harness, to: relay).where((k) => k.contains(':logging.')),
          isEmpty,
          reason: 'no logging config to any relay',
        );
      },
      timeout: long,
    );
  });

  group('Given a wide daemon for "harness" on the new release, and a policy'
      ' service with event logging, an events receiver and a relay, each on a'
      ' release before this one', () {
    test('40 A wide daemon on the new release works with an older policy'
        ' service, events receiver and relay', () async {
      final harness = newHarness();
      final policyClient = await harness.openClient(
        policy,
        namespace: DefaultArgs.namespace,
      );
      AtRpc.server(
        atClient: policyClient,
        baseNameSpace: DefaultArgs.namespace,
        domainNameSpace: 'auth_checks',
        allowAll: true,
        enableRequestMutex: false,
        requestHandler: (request, from) async => AtRpcResp(
          reqId: request.reqId,
          respType: AtRpcRespType.success,
          payload: NPAAuthCheckResponse(
            authorized: true,
            message: 'allowed by the older service',
            permitOpen: ['*:*'],
          ).toJson(),
        ),
      ).start();
      await AtEventListenerService(
        atClient: policyClient,
      ).shareEventLoggingConfigWithAtsigns(
        config: AtEventConfig(
          atSign: events.toAtsign(),
          topic: 'abcd1234.${DefaultArgs.eventLoggingNamespace}',
          ttln: 60000,
        ),
        atSigns: [daemon.toAtsign()],
        namespace: DefaultArgs.eventLoggingNamespace,
      );
      await harness.startRelay(
        enrollment: harness.server[relay].enroll(
          appName: 'noports',
          deviceName: 'relay',
          namespaces: const {'sshrvd': 'rw', 'sshnp': 'rw'},
        ),
      );
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(harness, echo.port, wide);
      expect(sshnpd.narrow, isFalse);
      expect(
        sshnpd.elc,
        isNotNull,
        reason: 'the daemon gets its events config',
      );

      final started = DateTime.now();
      final answer = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      expect(answer.message, 'allowed by the older service');
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(seconds: 2)),
        reason: 'no added wait',
      );
      expect(
        sent(harness, to: policy).where((k) => k.contains('.auth_checks.')),
        hasLength(1),
        reason: 'one ask',
      );

      await runSession(harness, echo.port);
      await until(
        () => harness.server[events].received.any((n) => n.from == relay),
      );
      expect(
        sent(harness, to: events),
        allOf(
          isNotEmpty,
          everyElement(
            matches(
              RegExp('^$events:[a-z0-9]+\\.events\\.logging\\.sshnp$daemon\$'),
            ),
          ),
        ),
        reason:
            'the daemon\'s events go under the name every events receiver'
            ' records',
      );
      expect(
        [
          for (final n in harness.server[events].received)
            if (n.from == relay) n.key,
        ],
        isNotEmpty,
        reason: 'the relay logs events for the session',
      );
    }, timeout: long);
  });

  group('Given a narrow enrollment for "pump" on $daemon, and a device'
      ' "valve" on it', () {
    /// An npt from [daemon] to "valve" through [relay] to the echo server at
    /// [echoPort], using [held].
    Npt nptTo(NoPortsHarness harness, int echoPort, AtClient held) =>
        Npt.create(
          params: NptParams(
            clientAtSign: daemon,
            sshnpdAtSign: daemon,
            srvdAtSign: relay,
            remoteHost: '127.0.0.1',
            remotePort: echoPort,
            device: 'valve',
            localPort: 0,
            localHost: '127.0.0.1',
            inline: true,
            timeout: const Duration(seconds: 30),
          ),
          atClient: held,
        );

    test('2 A narrow device cannot ask another device for a session', () async {
      final harness = newHarness();
      await harness.startRelay();
      final echo = await startEchoServer();
      await harness.startDaemon(
        permitOpen: ['127.0.0.1:${echo.port}'],
        device: 'valve',
        managerAtsigns: [daemon],
        enrollment: enrollment(harness, wide, device: 'valve'),
      );

      final narrowClient = nptTo(
        harness,
        echo.port,
        await harness.openClient(
          daemon,
          namespace: DefaultArgs.namespace,
          enrollment: enrollment(harness, narrowFor('pump'), device: 'pump'),
        ),
      );
      addTearDown(narrowClient.close);
      final started = DateTime.now();
      await expectLater(
        narrowClient.run(),
        throwsA(
          isA<SshnpError>().having(
            (e) => e.message.toString(),
            'message',
            allOf(
              startsWith(
                'Could not send its ping to Device "valve" on $daemon: ',
              ),
              contains('UnAuthorized client in request'),
              contains(
                'is not authorized to notify key: $daemon:ping.valve.sshnp'
                '$daemon',
              ),
            ),
          ),
        ),
        reason: 'the client reports the atServer\'s refusal',
      );
      expect(
        DateTime.now().difference(started),
        lessThan(const Duration(seconds: 5)),
        reason: 'it reports the refusal at once',
      );
      expect(
        [
          for (final n in harness.server[daemon].received)
            if (n.key.contains('.valve.sshnp')) n.key,
        ],
        isEmpty,
        reason: 'nothing named for "valve" reaches its daemon',
      );

      final wideClient = nptTo(
        harness,
        echo.port,
        await harness.openClient(
          daemon,
          namespace: DefaultArgs.namespace,
          enrollment: enrollment(harness, wide, device: 'pump_wide'),
        ),
      );
      addTearDown(wideClient.close);
      expect(
        await wideClient.run(),
        isPositive,
        reason: 'a wide enrollment on the same Atsign asks "valve" for a'
            ' session',
      );
    }, timeout: long);
  });
}
