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
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

/// Rules naming [daemons], granting every check they are asked.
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
        permitOpen: ['*:*'],
      );
}

/// Keeps every log record it is handed.
class _Capturing implements LoggingHandler {
  _Capturing(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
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
  Future<void> startPolicyService(NoPortsHarness harness) async {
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

  /// The keys of the session locks [daemon]'s atServer has written, in
  /// order.
  List<String> locks(NoPortsHarness harness) => [
    for (final k in harness.server[daemon].writes)
      if (k.contains('.session_mutexes.')) k,
  ];

  final uuid = '[0-9a-f-]{36}';

  group('Given a policy service and an events receiver on the new release', () {
    test('4 A wide daemon on the new release names its keys for its device, and'
        ' takes today\'s session lock too', () async {
      final harness = newHarness();
      await startPolicyService(harness);
      await harness.startRelay();
      final echo = await startEchoServer();
      final sshnpd = await startPolicedDaemon(harness, echo.port, wide);
      expect(sshnpd.elc, isNotNull, reason: 'it fetched its events config');

      await runSession(harness, echo.port);
      await until(() => sent(harness, to: events).isNotEmpty);

      expect(
        sent(harness, to: policy),
        containsAll([
          '$policy:report.harness.devices.policy.sshnp$daemon',
          matches(
            RegExp(
              '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.harness\\.sshnp'
              '$daemon\$',
            ),
          ),
        ]),
      );
      expect(
        sent(
          harness,
          to: policy,
        ).where((k) => k.contains('.auth_checks.__rpcs.sshnp')),
        isEmpty,
        reason: 'the device-named ask was answered, so no second ask went',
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
      final held = locks(harness);
      expect(held, hasLength(2));
      final sid = held.first.split('.').first;
      expect(held, [
        '$sid.session_mutexes.harness.sshnp$daemon',
        '$sid.session_mutexes.sshnp$daemon',
      ]);
    }, timeout: long);

    test('a daemon logs nothing at warning about its policy service\'s'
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
      await startPolicedDaemon(harness, echo.port, wide);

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

    test('29 A daemon whose device name enrolling refuses keeps today\'s key'
        ' names', () async {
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

  group('Given a daemon for "harness" with event logging, and a relay that'
      ' does not serve relays.sshnp', () {
    test(
      '23 A daemon sends its logging config in its device\'s relay namespace,'
      ' whatever the relay serves',
      () async {
        final harness = newHarness();
        await harness.startRelay(
          enrollment: harness.server[relay].enroll(
            appName: 'noports',
            deviceName: 'relay',
            namespaces: const {'sshrvd': 'rw'},
          ),
        );
        final echo = await startEchoServer();
        final sshnpd = await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          enrollment: enrollment(harness, wide),
        );
        final records = logsOf(sshnpd);
        sshnpd.elc = AtEventConfig(
          atSign: events.toAtsign(),
          topic: 'abcd1234.${DefaultArgs.eventLoggingNamespace}',
          ttln: 60000,
        );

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
      },
      timeout: long,
    );
  });

  group('Given a wide daemon for "harness" and a policy service on a release'
      ' before this one', () {
    test('16 A daemon whose policy check has no decision after 5 seconds asks'
        ' again under today\'s key name', () async {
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
        enrollment: enrollment(harness, wide),
      );
      final records = logsOf(sshnpd);

      final started = DateTime.now();
      final answer = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      final took = DateTime.now().difference(started);

      expect(answer.authorized, isTrue);
      expect(answer.message, 'allowed by the older service');
      expect(took, greaterThanOrEqualTo(const Duration(seconds: 5)));
      expect(took, lessThan(const Duration(seconds: 6)));
      final asks = sent(
        harness,
        to: policy,
      ).where((k) => k.contains('.auth_checks.')).toList();
      expect(asks, [
        matches(
          RegExp(
            '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.harness\\.sshnp'
            '$daemon\$',
          ),
        ),
        matches(
          RegExp(
            '^$policy:request\\.\\d+\\.auth_checks\\.__rpcs\\.sshnp$daemon\$',
          ),
        ),
      ]);
      String idOf(String key) => key.split('.')[1];
      expect(idOf(asks[0]), isNot(idOf(asks[1])), reason: 'a new id');
      expect(
        records.where(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains(
                'No decision from $policy under'
                ' __rpcs.harness.sshnp after 5 s',
              ),
        ),
        hasLength(1),
      );
    }, timeout: long);
  });

  group('Given a wide daemon for "harness" whose policy service on the new'
      ' release grants every check', () {
    test('a client\'s policy decision serves its checks for 20 seconds from'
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

      await at(const Duration(seconds: 17), started);
      expect((await check()).authorized, isTrue);
      expect(
        asks(),
        hasLength(1),
        reason: 'a check within 20 s of the ask shares its decision',
      );

      await at(const Duration(seconds: 21), started);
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

  group('Given a daemon for "harness" that asks a policy service which has'
      ' decided neither ask', () {
    late NoPortsHarness harness;
    late SshnpdImpl sshnpd;
    late AtClient policyClient;
    late AtClient otherClient;
    late List<String> asks;

    setUp(() async {
      harness = newHarness();
      policyClient = await harness.openClient(
        policy,
        namespace: DefaultArgs.namespace,
      );
      otherClient = await harness.openClient(
        other,
        namespace: DefaultArgs.namespace,
      );
      sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrollment(harness, wide),
      );
    });

    /// Sends [daemon], as [from], a success answer to request [id] under
    /// [namespace], granting when [authorized].
    Future<void> answer(
      AtClient from,
      int id,
      String namespace, {
      required bool authorized,
      required String message,
    }) async {
      await from.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'success.$id.auth_checks.__rpcs'
            ..sharedBy = from.getCurrentAtSign()
            ..sharedWith = daemon
            ..namespace = namespace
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

    Future<void> bothAsked() async {
      await until(
        () =>
            (asks = sent(
              harness,
              to: policy,
            ).where((k) => k.contains('.auth_checks.')).toList()).length ==
            2,
        within: const Duration(seconds: 10),
      );
      expect(asks, hasLength(2));
    }

    test('34 The first answer to either ask decides a policy check', () async {
      bool decided = false;
      final check = sshnpd
          .authCheck(
            AtNotification.empty()
              ..from = client
              ..to = daemon,
          )
          .whenComplete(() => decided = true);
      await bothAsked();
      final first = idOf(asks[0]);
      final second = idOf(asks[1]);

      await answer(
        otherClient,
        first,
        'harness.sshnp',
        authorized: true,
        message: 'not from the policy Atsign',
      );
      await answer(
        otherClient,
        second,
        'sshnp',
        authorized: true,
        message: 'not from the policy Atsign',
      );
      await answer(
        policyClient,
        first + second,
        'sshnp',
        authorized: true,
        message: 'another id',
      );
      await Future.delayed(const Duration(seconds: 1));
      expect(
        decided,
        isFalse,
        reason:
            'an answer from another Atsign or for another id'
            ' decides nothing',
      );

      await answer(
        policyClient,
        first,
        'harness.sshnp',
        authorized: true,
        message: 'first',
      );
      await answer(
        policyClient,
        second,
        'sshnp',
        authorized: false,
        message: 'second',
      );
      final result = await check;
      await Future.delayed(const Duration(seconds: 1));

      expect(result.authorized, isTrue);
      expect(result.message, 'first');
    }, timeout: long);

    test('an answer from the client\'s own Atsign, to either ask, decides'
        ' nothing', () async {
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
      await bothAsked();
      final first = idOf(asks[0]);
      final second = idOf(asks[1]);

      await answer(
        clientClient,
        first,
        'harness.sshnp',
        authorized: true,
        message: 'not from the policy Atsign',
      );
      await answer(
        clientClient,
        second,
        'sshnp',
        authorized: true,
        message: 'not from the policy Atsign',
      );
      await Future.delayed(const Duration(seconds: 1));
      expect(
        decided,
        isFalse,
        reason: 'the client\'s own answer decides nothing',
      );

      await answer(
        policyClient,
        first,
        'harness.sshnp',
        authorized: false,
        message: 'policy',
      );
      final result = await check;
      expect(result.authorized, isFalse);
      expect(result.message, 'policy');
    }, timeout: long);

    test('33 A daemon whose second ask is refused, or whose asks both go'
        ' unanswered, refuses the client', () async {
      final records = logsOf(sshnpd);
      final started = DateTime.now();
      final result = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      final took = DateTime.now().difference(started);
      await Future.delayed(const Duration(seconds: 2));

      expect(result.authorized, isFalse);
      expect(took, greaterThanOrEqualTo(const Duration(seconds: 15)));
      expect(took, lessThan(const Duration(seconds: 16)));
      final sentAsks = sent(
        harness,
        to: policy,
      ).where((k) => k.contains('.auth_checks.')).toList();
      expect(sentAsks, hasLength(2), reason: 'no third ask');
      expect(
        records.where(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains(
                'No answer came from $policy under __rpcs.harness.sshnp,'
                ' nor under __rpcs.sshnp, within 15 s',
              ),
        ),
        hasLength(1),
      );
    }, timeout: long);
  });

  group('Given a narrow daemon whose second ask the atServer refuses', () {
    test('33 A daemon whose second ask is refused, or whose asks both go'
        ' unanswered, refuses the client', () async {
      final harness = newHarness();
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrollment(harness, narrowFor(NoPortsHarness.device)),
      );
      final records = logsOf(sshnpd);
      final started = DateTime.now();
      final result = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );
      final took = DateTime.now().difference(started);
      await Future.delayed(const Duration(seconds: 2));

      expect(result.authorized, isFalse);
      expect(took, greaterThanOrEqualTo(const Duration(seconds: 15)));
      expect(took, lessThan(const Duration(seconds: 16)));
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
        reason:
            'the atServer refused the second ask, and there is no'
            ' third',
      );
      expect(
        records.where(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains(
                'No answer came from $policy under __rpcs.harness.sshnp,'
                ' nor under __rpcs.sshnp, within 15 s',
              ),
        ),
        hasLength(1),
      );
    }, timeout: long);
  });

  group('Given a daemon for "harness" whose enrollment holds no namespace it'
      ' can ask under', () {
    test('a daemon that could not send an ask says so when it refuses the'
        ' client', () async {
      final harness = newHarness();
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        managerAtsigns: const [],
        policyAtSign: policy,
        enrollment: enrollment(harness, const {
          'harness.devices.policy.sshnp': 'rw',
        }),
      );
      final records = logsOf(sshnpd);
      final result = await sshnpd.authCheck(
        AtNotification.empty()
          ..from = client
          ..to = daemon,
      );

      expect(result.authorized, isFalse);
      expect(
        result.message,
        'No answer came from $policy under __rpcs.sshnp within 15 s;'
        ' could not ask $policy under __rpcs.harness.sshnp',
      );
      expect(
        records.where(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains(
                'Could not ask $policy under __rpcs.harness.sshnp, request ',
              ),
        ),
        hasLength(1),
      );
    }, timeout: long);
  });

  group('Given a daemon for "harness" and a policy service on a release'
      ' before this one, with event logging, and no policy service on this'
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

    test('a daemon still finds a device config this release shared within its'
        ' ttl', () async {
      final harness = newHarness();
      await share(harness, [
        DefaultArgs.eventLoggingNamespace,
        DefaultArgs.deviceEventLoggingNamespace(NoPortsHarness.device),
      ], ttl: const Duration(minutes: 1));
      final sshnpd = await harness.startDaemon(
        permitOpen: ['*:*'],
        policyAtSign: policy,
        enrollment: enrollment(harness, wide),
      );
      await until(() => sshnpd.elc != null);
      expect(sshnpd.elc, isNotNull);
    }, timeout: long);

    test(
      '32 A daemon behind an older policy service sends no events',
      () async {
        final harness = newHarness();
        await share(harness, [
          DefaultArgs.eventLoggingNamespace,
          DefaultArgs.deviceEventLoggingNamespace(NoPortsHarness.device),
        ], ttl: const Duration(seconds: 1));
        await Future.delayed(const Duration(seconds: 2));
        await harness.startRelay();
        final echo = await startEchoServer();
        final records = <LogRecord>[];
        final rootLevel = AtSignLogger.root_level;
        addTearDown(() => AtSignLogger.root_level = rootLevel);
        AtSignLogger.root_level = 'info';
        AtSignLogger.defaultLoggingHandler = _Capturing(records);
        final sshnpd = await harness.startDaemon(
          permitOpen: ['127.0.0.1:${echo.port}'],
          policyAtSign: policy,
          enrollment: enrollment(harness, wide),
        );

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
}
