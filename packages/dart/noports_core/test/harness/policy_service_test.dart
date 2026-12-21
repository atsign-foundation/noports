import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/npp.dart'
    show
        Client,
        ClientGroup,
        ClientGroupMember,
        Daemon,
        NppCache,
        NppDataOperation,
        NppService,
        Service,
        ServiceACL;
import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

/// Rules naming [daemons], answering every check it is asked with a grant,
/// and recording each one.
class _Rules implements NPARequestHandler {
  _Rules(this.daemons);

  final Set<Atsign> daemons;
  final List<NPAAuthCheckRequest> checked = [];

  @override
  bool hasRulesFor(Atsign daemonAtsign) => daemons.contains(daemonAtsign);

  @override
  Future<NPAAuthCheckResponse> doAuthCheck(NPAAuthCheckRequest request) async {
    checked.add(request);
    return NPAAuthCheckResponse(
      authorized: true,
      message: 'allowed',
      permitOpen: ['localhost:22'],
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
  group(
      'Given a policy service @policy whose rules name daemon @daemon and not'
      ' @other', () {
    const policy = '@policy';
    const daemon = '@daemon';
    const other = '@other';
    const events = '@events';

    late NoPortsHarness harness;
    late _Rules rules;
    late AtClient policyClient;
    final rpcs = <String, AtRpcClient>{};

    setUp(() async {
      harness = NoPortsHarness.create(atSigns: {policy, daemon, other, events});
      rules = _Rules({daemon.toAtsign()});
      rpcs.clear();

      final listener = AtEventListenerService(
        atClient:
            await harness.openClient(events, namespace: DefaultArgs.namespace),
      );
      await listener.shareEventLoggingConfigWithAtsigns(
        config: await listener.getOrCreateConfig(
          namespace: DefaultArgs.eventLoggingNamespace,
          ttln: 60 * 60 * 1000,
        ),
        atSigns: [policy.toAtsign()],
        namespace: DefaultArgs.eventLoggingNamespace,
      );

      policyClient =
          await harness.openClient(policy, namespace: DefaultArgs.namespace);
      await NPAImpl(
        atClient: policyClient,
        homeDirectory: harness.home.path,
        handler: rules,
        eventLoggingAtsign: events.toAtsign(),
      ).run();
    });

    /// [from]'s auth-check client for [policy], opened once per test.
    Future<AtRpcClient> rpcFor(String from) async =>
        rpcs[from] ??= AtRpcClient(
          serverAtsign: policy,
          atClient:
              await harness.openClient(from, namespace: DefaultArgs.namespace),
          baseNameSpace: DefaultArgs.namespace,
          domainNameSpace: 'auth_checks',
        );

    /// [from] asks [policy] whether `@alice` may use [about]'s device, and
    /// returns the answer, or null when none comes within 2 s.
    Future<Map<String, dynamic>?> ask(String from, {required String about}) async {
      final rpc = await rpcFor(from);
      try {
        return await rpc.call(NPAAuthCheckRequest(
          daemonAtsign: about,
          daemonDeviceName: 'device',
          daemonDeviceGroupName: 'default',
          clientAtsign: '@alice',
        ).toJson()).timeout(const Duration(seconds: 2));
      } on TimeoutException {
        return null;
      }
    }

    /// How many notifications [policy] has sent [to].
    int repliesTo(String to) =>
        harness.server[to].received.where((n) => n.from == policy).length;

    /// [from] sends [policy] a device heartbeat, as a daemon does.
    Future<void> heartbeatFrom(String from) async {
      final atClient =
          await harness.openClient(from, namespace: DefaultArgs.namespace);
      await atClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey.fromString(
            '$policy:device.devices.policy.${DefaultArgs.namespace}$from',
          ),
          value: '{"devicename":"device"}',
        ),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
      );
      await atClient.stop();
      await Future.delayed(const Duration(milliseconds: 500));
    }

    /// The policy log entries [policy] writes while [act] runs, as the
    /// admin API decrypts them, waiting up to 2 s for the first.
    Future<List<Map<String, dynamic>>> policyLogDuring(
        Future<void> Function() act) async {
      final entries = <Map<String, dynamic>>[];
      final subscription = policyClient.notificationService
          .subscribe(regex: r'\.logs\.policy\.sshnp@', shouldDecrypt: true)
          .listen((n) => entries.add(jsonDecode(n.value!)));
      await act();
      for (var i = 0; i < 20 && entries.isEmpty; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      await subscription.cancel();
      return entries;
    }

    /// How many times [policy] has shared its event-logging config with [to].
    int configSharesWith(String to) => harness.server[policy].writes
        .where((k) =>
            k == '$to:config.${DefaultArgs.eventLoggingNamespace}$policy')
        .length;

    test(
        'when @daemon asks about one of its clients, then the service answers'
        ' from its rules', () async {
      final answer = await ask(daemon, about: daemon);

      expect(answer?['authorized'], isTrue);
      expect(answer?['permitOpen'], ['localhost:22']);
      expect(rules.checked, hasLength(1));
    });

    test(
        "when @other asks about itself, then the service sends no reply and"
        " doesn't consult its rules", () async {
      expect(await ask(other, about: other), isNull);

      expect(repliesTo(other), 0);
      expect(rules.checked, isEmpty);
    });

    test('when @other asks about @daemon, then the service sends no reply',
        () async {
      expect(await ask(other, about: daemon), isNull);

      expect(repliesTo(other), 0);
      expect(rules.checked, isEmpty);
    });

    test(
        'when @daemon asks about @daemon2, then the service replies'
        ' authorized: false with no permitOpen, without consulting its rules,'
        ' and the policy log gets one entry naming @daemon, its request and'
        ' the refusal', () async {
      late Map<String, dynamic>? answer;
      final log = await policyLogDuring(
          () async => answer = await ask(daemon, about: '@daemon2'));

      expect(answer?['authorized'], isFalse);
      expect(answer?['permitOpen'], isEmpty);
      expect(rules.checked, isEmpty);
      expect(log, hasLength(1),
          reason: 'the refusal is logged like any answer');
      expect(log.single['daemon'], daemon);
      final payload = log.single['payload'];
      expect(payload['request']['payload']['daemonAtsign'], '@daemon2');
      expect(payload['response']['payload']['authorized'], isFalse);
      expect(payload['response']['payload']['message'],
          'A daemon may ask only about itself');
    });

    test(
        "when rules naming @other are added, then @other's next request is"
        ' answered', () async {
      expect(await ask(other, about: other), isNull);

      rules.daemons.add(other.toAtsign());

      expect((await ask(other, about: other))?['authorized'], isTrue);
    });

    test(
        "when the rules naming @daemon are removed, then @daemon's next"
        ' request gets no reply', () async {
      expect((await ask(daemon, about: daemon))?['authorized'], isTrue);
      final repliesBefore = repliesTo(daemon);

      rules.daemons.remove(daemon.toAtsign());

      expect(await ask(daemon, about: daemon), isNull);
      expect(repliesTo(daemon), repliesBefore);
    });

    test(
        'when @daemon sends a heartbeat, then the service shares its'
        ' event-logging config with @daemon, once', () async {
      await heartbeatFrom(daemon);
      await heartbeatFrom(daemon);

      expect(configSharesWith(daemon), 1);
    });

    test(
        "when @other sends a heartbeat, then the service shares nothing with"
        " it, and doesn't add it to the set it has shared with", () async {
      await heartbeatFrom(other);
      expect(configSharesWith(other), 0);

      rules.daemons.add(other.toAtsign());
      await heartbeatFrom(other);

      expect(configSharesWith(other), 1,
          reason: 'an earlier heartbeat without rules left nothing behind');
    });
  });

  group('Given a policy service @policy with no event-logging atSign', () {
    const policy = '@policy';
    const daemon = '@daemon';

    final logs = _CapturingLoggingHandler();
    late LoggingHandler previousHandler;
    late NoPortsHarness harness;

    setUpAll(() {
      previousHandler = AtSignLogger.defaultLoggingHandler;
      AtSignLogger.defaultLoggingHandler = logs;
    });

    tearDownAll(() => AtSignLogger.defaultLoggingHandler = previousHandler);

    setUp(() async {
      logs.records.clear();
      harness = NoPortsHarness.create(atSigns: {policy, daemon});
      await NPAImpl(
        atClient:
            await harness.openClient(policy, namespace: DefaultArgs.namespace),
        homeDirectory: harness.home.path,
        handler: _Rules({daemon.toAtsign()}),
        eventLoggingAtsign: null,
      ).run();
    });

    test(
        'when @daemon asks about one of its clients, then the service answers,'
        ' and logs nothing at warning or above', () async {
      final rpc = AtRpcClient(
        serverAtsign: policy,
        atClient:
            await harness.openClient(daemon, namespace: DefaultArgs.namespace),
        baseNameSpace: DefaultArgs.namespace,
        domainNameSpace: 'auth_checks',
      );

      final answer = await rpc.call(NPAAuthCheckRequest(
        daemonAtsign: daemon,
        daemonDeviceName: 'device',
        daemonDeviceGroupName: 'default',
        clientAtsign: '@alice',
      ).toJson()).timeout(const Duration(seconds: 2));

      expect(answer['authorized'], isTrue);
      expect(
          logs.records
              .where((r) => r.level >= Level.WARNING)
              // NOTE: at_client's AtRpc logs its own request/mutex
              // bookkeeping at shout; that is its noise, not ours.
              .where((r) => !r.message.contains('handle request from'))
              .map((r) => r.message),
          isEmpty);
    });
  });

  group('Given a policy service on the new release', () {
    const policy = '@policy';
    const daemon = '@daemon';
    const other = '@other';

    final logs = _CapturingLoggingHandler();
    final List<LogRecord> rpcLogs = [];
    late LoggingHandler previousHandler;
    late NoPortsHarness harness;
    late _Rules rules;

    setUpAll(() {
      previousHandler = AtSignLogger.defaultLoggingHandler;
      AtSignLogger.defaultLoggingHandler = logs;
    });

    tearDownAll(() => AtSignLogger.defaultLoggingHandler = previousHandler);

    /// Starts a replica of the policy service for [policy] as [enrollment]
    /// (by default its first), answering from [rules].
    Future<void> startPolicy({FakeEnrollment? enrollment}) async => NPAImpl(
          atClient: await harness.openClient(
            policy,
            namespace: DefaultArgs.namespace,
            enrollment: enrollment,
          ),
          homeDirectory: harness.home.path,
          handler: rules,
          eventLoggingAtsign: null,
        ).run();

    setUp(() async {
      logs.records.clear();
      rpcLogs.clear();
      final rpcLevel = AtRpc.logger.level;
      AtRpc.logger.level = 'info';
      addTearDown(() => AtRpc.logger.level = rpcLevel);
      final subscription = AtRpc.logger.logger.onRecord.listen(rpcLogs.add);
      addTearDown(subscription.cancel);
      harness = NoPortsHarness.create(atSigns: {policy, daemon, other});
      rules = _Rules({daemon.toAtsign()});
      await startPolicy();
    });

    /// [from] asks [policy] whether `@alice` may use its device [named], as
    /// an enrollment holding only [device]'s grants when [narrow], asking
    /// beneath its device's namespace, or else as its wide first enrollment.
    Future<Map<String, dynamic>> askAs({
      required String device,
      String? named,
      required bool narrow,
      String from = daemon,
    }) async {
      final client = await harness.openClient(
        from,
        namespace: DefaultArgs.namespace,
        enrollment: narrow
            ? harness.server[from].enroll(
                appName: 'noports',
                deviceName: device,
                namespaces: {
                  '$device.sshnp': 'rw',
                  '$device.devices.policy.sshnp': 'rw',
                  '$device.sessions.relays.sshnp': 'rw',
                },
              )
            : null,
      );
      final rpc = AtRpcClient(
        serverAtsign: policy,
        atClient: client,
        baseNameSpace:
            narrow ? '$device.${DefaultArgs.namespace}' : DefaultArgs.namespace,
        domainNameSpace: 'auth_checks',
        answererNameSpace: narrow ? DefaultArgs.namespace : null,
      );
      return rpc.call(NPAAuthCheckRequest(
        daemonAtsign: from,
        daemonDeviceName: named ?? device,
        daemonDeviceGroupName: 'default',
        clientAtsign: '@alice',
      ).toJson()).timeout(const Duration(seconds: 5));
    }

    /// The keys of the auth check answers [policy] has sent [to].
    List<String> answersTo(String to) => [
          for (final n in harness.server[to].received)
            if (n.from == policy && n.key.contains('.auth_checks.')) n.key,
        ];

    /// The lines AtRpc has logged that are [matching], once there are
    /// [count] of them or 5 s have passed.
    Future<List<String>> rpcLogged(
      bool Function(String message) matching, {
      int count = 1,
    }) async {
      List<String> found() =>
          [for (final r in rpcLogs) if (matching(r.message)) r.message];
      for (var i = 0; i < 50 && found().length < count; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      return found();
    }

    test('14 The policy service answers checks under both key names', () async {
      final fromPump = await askAs(device: 'pump', narrow: true);
      final fromWide = await askAs(device: 'valve', narrow: false);

      expect(fromPump['authorized'], isTrue);
      expect(fromWide['authorized'], isTrue);
      final answers = answersTo(daemon);
      expect(
        answers.where(
          (k) => k.endsWith('.auth_checks.__rpcs.pump.sshnp$policy'),
        ),
        isNotEmpty,
        reason: 'pump is answered under pump.sshnp',
      );
      expect(
        answers.where((k) => k.endsWith('.auth_checks.__rpcs.sshnp$policy')),
        isNotEmpty,
        reason: 'the wide daemon is answered under sshnp',
      );
      expect(rules.checked.map((r) => r.daemonDeviceName), ['pump', 'valve']);
    });

    test(
        "15 The policy service refuses a check under one device's name about"
        ' another device', () async {
      final answer = await askAs(device: 'pump', named: 'valve', narrow: true);

      expect(answer['authorized'], isFalse);
      expect(rules.checked, isEmpty, reason: 'no rule is consulted');
      expect(
        logs.records.where((r) =>
            r.level == Level.WARNING &&
            r.message.contains('under "pump.sshnp" about device "valve"')),
        isNotEmpty,
      );
    });

    test(
        'when a narrow device on an Atsign with no rules asks about itself,'
        ' then the service ignores it and consults no rule', () async {
      askAs(device: 'pump', narrow: true, from: other).ignore();

      final ignored = await rpcLogged((m) =>
          m.startsWith('Ignoring request from atSign "$other"') &&
          m.contains('.auth_checks.__rpcs.pump.sshnp'));

      expect(ignored, isNotEmpty, reason: 'the device-named half ignored it');
      expect(rules.checked, isEmpty);
      expect(answersTo(other), isEmpty);
    });

    test(
        'when two replicas of the service get one device-named check, then'
        ' only one of them handles it', () async {
      await startPolicy(
        enrollment: harness.server[policy].enroll(
          appName: 'npa',
          deviceName: 'replica',
          namespaces: {'sshnp': 'rw'},
        ),
      );

      final answer = await askAs(device: 'pump', narrow: true);
      final decisions = await rpcLogged(
        (m) => RegExp(r'mutex [0-9a-f]{32}\.session_mutexes\.').hasMatch(m),
        count: 2,
      );

      expect(answer['authorized'], isTrue);
      expect(
        decisions.where((m) => m.startsWith('Will not handle')),
        hasLength(1),
        reason: 'the other replica could not take the request',
      );
      expect(decisions, hasLength(2));
      expect(rules.checked, hasLength(1));
    });
  });

  group(
      'Given an npp policy service @policy whose rules hold a different number'
      ' of each kind', () {
    const policy = '@policy';
    const other = '@other';
    const events = '@events';

    late NoPortsHarness harness;
    late List<Map<String, dynamic>> received;
    final npaLogs = <LogRecord>[];
    Logger? npaLogger;
    StreamSubscription<LogRecord>? npaLogSubscription;
    NppService? startedNpp;

    setUp(() async {
      harness = NoPortsHarness.create(atSigns: {policy, other, events});
      received = [];
      npaLogs.clear();

      final listener = AtEventListenerService(
        atClient:
            await harness.openClient(events, namespace: DefaultArgs.namespace),
      );
      final elc = await listener.getOrCreateConfig(
        namespace: DefaultArgs.eventLoggingNamespace,
        ttln: 60 * 60 * 1000,
      );
      await listener.shareEventLoggingConfigWithAtsigns(
        config: elc,
        atSigns: [policy.toAtsign()],
        namespace: DefaultArgs.eventLoggingNamespace,
      );
      listener
          .getJsonStream(elc)
          .listen((json) => received.add(jsonDecode(json)));
    });

    tearDown(() async {
      await startedNpp?.stop(reason: 'test ended');
      startedNpp = null;
      await npaLogSubscription?.cancel();
      npaLogger?.level = Level.SHOUT;
    });

    /// Rules holding a different number of each kind, so a count reported
    /// under the wrong name shows up: 2 clients, 3 client groups, 6 client
    /// group members, 1 daemon, 4 services and 5 service ACLs.
    NppCache rulesOfEachKind() {
      final rules = NppCache();
      final clients = [
        Client(name: 'Alice', atSign: '@alice'),
        Client(name: 'Bob', atSign: '@bob'),
      ];
      final groups = [
        ClientGroup(name: 'g1'),
        ClientGroup(name: 'g2'),
        ClientGroup(name: 'g3'),
      ];
      for (final client in clients) {
        rules.putClient(client);
      }
      for (final group in groups) {
        rules.putClientGroup(group);
      }
      for (final client in clients) {
        for (final group in groups) {
          rules.putClientGroupMember(ClientGroupMember(
              clientId: client.id!, clientGroupId: group.id!));
        }
      }
      final daemon = Daemon(atSign: '@daemon');
      rules.putDaemon(daemon);
      final services = [
        for (var i = 1; i <= 4; i++)
          Service(
              daemonId: daemon.id!,
              deviceName: 'device$i',
              deviceGroupName: '__none__'),
      ];
      for (final service in services) {
        rules.putService(service);
      }
      for (var i = 1; i <= 5; i++) {
        rules.putServiceACL(ServiceACL(
            serviceId: services.first.id!,
            clientGroupId: groups.first.id!,
            permitOpen: 'localhost:$i'));
      }
      return rules;
    }

    /// Starts [policy]'s npp service, as npp.dart does after loading its
    /// rules from files, recording everything its NPAImpl logs in [npaLogs],
    /// and returns it.
    Future<NppService> start({required String? eventLoggingAtSign}) async {
      final npp = NppService(
        atClient:
            await harness.openClient(policy, namespace: DefaultArgs.namespace),
        nppCache: rulesOfEachKind(),
        managerAllowList: {policy, other},
        binariesVersion: '1.2.3',
        persistenceMethod: 'file',
        homeDirectory: harness.home.path,
        eventLoggingAtSign: eventLoggingAtSign,
      )..init();
      startedNpp = npp;
      // NOTE NPAImpl's logger is set to SHOUT, so it is lowered here to see
      // its warnings; every NPAImpl shares it, so tearDown restores it
      npaLogger = npp.npa.logger.logger..level = Level.ALL;
      npaLogSubscription = npaLogger!.onRecord.listen(npaLogs.add);
      await npp.start();
      return npp;
    }

    /// How many events [policy] has sent @events, as @events's atServer
    /// holds them. The shared key notification that @policy's first encrypted
    /// send brings is left out: it isn't an event.
    int eventsSent() => harness.server[events].received
        .where((n) => n.from == policy)
        .where((n) => n.key.contains('.${DefaultArgs.eventLoggingNamespace}@'))
        .length;

    test(
        'when it starts with @events as its event logging Atsign, then @events'
        ' receives one rulesLoaded event from @policy counting its rules',
        () async {
      await start(eventLoggingAtSign: events);
      for (var i = 0; i < 50 && received.isEmpty; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }

      expect(received, hasLength(1));
      final event = received.single;
      expect(event['event'], 'rulesLoaded');
      expect(event['sender'], policy);
      expect(event['policyAtsign'], policy);
      expect(event['timestamp'], endsWith('Z'));
      expect(event['persistenceMethod'], 'file');
      expect(event['binariesVersion'], '1.2.3');
      expect(event['rules'], {
        'clients': 2,
        'clientGroups': 3,
        'clientGroupMembers': 6,
        'daemons': 1,
        'services': 4,
        'serviceACLs': 5,
      });
    });

    test(
        'when it starts and stops with no event logging Atsign, then it sends'
        ' @events nothing, and its policy service logs nothing at warning or'
        ' above',
        () async {
      final npp = await start(eventLoggingAtSign: null);
      await Future.delayed(const Duration(seconds: 1));
      expect(npp.heartbeatRunning, isFalse,
          reason: 'no event logging Atsign, so no heartbeat timer');
      await npp.stop(reason: 'SIGINT');

      expect(received, isEmpty);
      expect(
          harness.server[events].received.where((n) => n.from == policy),
          isEmpty);
      expect(
          npaLogs
              .where((r) => r.level >= Level.WARNING)
              // NOTE: at_client's AtRpc logs its own request/mutex
              // bookkeeping at shout; that is its noise, not ours.
              .where((r) => !r.message.contains('handle request from'))
              .map((r) => r.message),
          isEmpty);
    });

    test(
        'when its policy service flushes its events, then every event it had'
        ' sent has reached @events, and an event sent afterwards is dropped'
        ' with a log line rather than thrown', () async {
      final npp = await start(eventLoggingAtSign: events);
      for (var i = 1; i <= 5; i++) {
        await npp.npa.sendEvent({'event': 'test$i'});
      }

      await npp.npa.flushEvents();

      expect(eventsSent(), 6,
          reason: 'rulesLoaded and the five test events, with no waiting');

      await npp.npa.sendEvent({'event': 'late'});
      expect(
          npaLogs
              .where((r) => r.level >= Level.SHOUT)
              .map((r) => r.message),
          contains(startsWith('Failed to log event late')));
    });

    test(
        'when it starts with @events as its event logging Atsign, then its'
        ' heartbeat runs, and a heartbeat carries the interval and the rule'
        ' counts at the time', () async {
      final npp = await start(eventLoggingAtSign: events);
      expect(npp.heartbeatRunning, isTrue);
      for (var i = 2; i <= 7; i++) {
        npp.nppCache.putDaemon(Daemon(atSign: '@daemon$i'));
      }

      await npp.sendHeartbeat();
      for (var i = 0; i < 50 && received.length < 2; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }

      final heartbeat = received.singleWhere((e) => e['event'] == 'heartbeat');
      expect(heartbeat['sender'], policy);
      expect(heartbeat['policyAtsign'], policy);
      expect(heartbeat['timestamp'], endsWith('Z'));
      expect(heartbeat['interval'], 60);
      expect(heartbeat['rules'], {
        'clients': 2,
        'clientGroups': 3,
        'clientGroupMembers': 6,
        'daemons': 7,
        'services': 4,
        'serviceACLs': 5,
      });
    });

    test(
        'when it stops, then its heartbeat stops, and stopped, with the reason'
        ' and uptime, has reached @events without waiting; stopping again'
        ' sends nothing more', () async {
      final npp = await start(eventLoggingAtSign: events);
      await Future.delayed(const Duration(milliseconds: 1100));

      await npp.stop(reason: 'SIGTERM');
      await npp.stop(reason: 'SIGINT');

      expect(npp.heartbeatRunning, isFalse);
      expect(eventsSent(), 2, reason: 'rulesLoaded, then one stopped');
      expect(
          npaLogs
              .map((r) => r.message)
              .where((m) => m.startsWith('Failed to log event')),
          isEmpty,
          reason: 'the second stop() does nothing, not a failed send');
      for (var i = 0; i < 50 && received.length < 2; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      expect(received.map((e) => e['event']), ['rulesLoaded', 'stopped']);
      expect(received.last['reason'], 'SIGTERM');
      expect(received.last['uptime'],
          allOf(greaterThanOrEqualTo(1), lessThan(1000)),
          reason: 'it ran just over a second, so whole seconds, not 0 or ms');
    });

    test(
        'when a manager puts a rule, then @events receives a ruleChanged event'
        ' from @policy naming the manager and the stored rule', () async {
      final npp = await start(eventLoggingAtSign: events);

      final response = await npp.managerRpcListener.callbacks.handleRequest(
          AtRpcReq(
              reqId: 7,
              payload: NppDataOperation.putClient(
                      Client(name: 'Carol', atSign: '@carol'))
                  .atRpcPayload),
          policy);

      expect(response.respType, AtRpcRespType.success);
      for (var i = 0; i < 50 && received.length < 2; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      final event = received.singleWhere((e) => e['event'] == 'ruleChanged');
      expect(event['sender'], policy);
      expect(event['policyAtsign'], policy);
      expect(event['fromAtsign'], policy);
      expect(event['reqId'], 7);
      expect(event['operation'], 'put');
      expect(event['target'], 'Client');
      expect(event['rule'], {
        'id': response.payload['clientId'],
        'name': 'Carol',
        'atSign': '@carol'
      });
    });

    test(
        'when @other, on the manager allow list, sends a put through AtRpc with'
        ' a forged fromAtsign, then it is refused and @events receives'
        ' managerRequestRefused naming @other', () async {
      final npp = await start(eventLoggingAtSign: events);
      final rpc = AtRpcClient(
        serverAtsign: policy,
        atClient:
            await harness.openClient(other, namespace: DefaultArgs.namespace),
        baseNameSpace: npp.baseNamespace,
        domainNameSpace: npp.domainNamespace,
      );

      await expectLater(
          rpc.call({
            ...NppDataOperation.putClient(
                    Client(name: 'Mallory', atSign: '@mallory'))
                .atRpcPayload,
            'fromAtsign': policy,
          }),
          throwsA(contains('Unauthorized atSign')));

      for (var i = 0; i < 50 && received.length < 2; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      final event =
          received.singleWhere((e) => e['event'] == 'managerRequestRefused');
      expect(event['sender'], policy);
      expect(event['policyAtsign'], policy);
      expect(event['fromAtsign'], other);
      expect(event['reqId'], isA<int>());
      expect(event.keys, isNot(contains('rule')));
      expect(npp.nppCache.clients, hasLength(2));
    });

    test(
        'when it stops, then a manager put is refused and changes nothing',
        () async {
      final npp = await start(eventLoggingAtSign: events);
      await npp.stop(reason: 'SIGINT');

      final response = await npp.managerRpcListener.callbacks.handleRequest(
          AtRpcReq(
              reqId: 9,
              payload: NppDataOperation.putClient(
                      Client(name: 'Carol', atSign: '@carol'))
                  .atRpcPayload),
          policy);

      expect(response.respType, AtRpcRespType.error);
      expect(response.message, 'npp is stopping');
      expect(npp.nppCache.clients, hasLength(2));
    });
  });
}
