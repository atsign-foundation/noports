import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/types.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:test/test.dart';

import '../sshnp/sshnp_mocks.dart';

void main() {
  setUpAll(() {
    registerFallbackValue(AtKey());
    registerFallbackValue(NotificationParams.forUpdate(AtKey()..key = 'k'));
  });

  const policy = '@policy';
  const wideKey = '@device:config.events.logging.sshnp$policy';
  final shared = AtEventConfig(
    atSign: '@events'.toAtsign(),
    topic: 'abcd1234.events.logging.sshnp',
    ttln: 60000,
  );
  final forged = AtEventConfig(
    atSign: '@forger'.toAtsign(),
    topic: 'forged.events.logging.sshnp',
    ttln: 1,
  );

  late MockAtClient atClient;
  late MockNotificationService notificationService;
  late List<(String?, StreamController<AtNotification>)> subscriptions;
  late StreamController<NotificationListenerState> listenerStates;

  /// What the atServer answers a get of the config with.
  late Future<AtValue> Function() answerGet;

  /// The keys of the gets made so far.
  late List<String> gets;

  /// The heartbeats this daemon has sent its policy service, decoded.
  late List<Map<String, dynamic>> heartbeats;

  Future<AtValue> missing() async =>
      throw AtKeyNotFoundException('no event logging config');

  Future<AtValue> record(AtEventConfig config) async =>
      AtValue()..value = jsonEncode(config.toJson());

  setUp(() {
    atClient = MockAtClient();
    when(() => atClient.getPreferences()).thenReturn(AtClientPreference());
    notificationService = MockNotificationService();
    subscriptions = [];
    heartbeats = [];
    gets = [];
    answerGet = missing;
    listenerStates = StreamController<NotificationListenerState>.broadcast();
    when(() => atClient.notificationService).thenReturn(notificationService);
    when(() => atClient.getCurrentAtSign()).thenReturn('@device');
    when(
      () => notificationService.subscribe(
        regex: any(named: 'regex'),
        shouldDecrypt: any(named: 'shouldDecrypt'),
      ),
    ).thenAnswer((invocation) {
      final controller = StreamController<AtNotification>.broadcast();
      subscriptions.add((invocation.namedArguments[#regex], controller));
      return controller.stream;
    });
    when(
      () => notificationService.currentListenerStateStream,
    ).thenAnswer((_) => listenerStates.stream);
    when(
      () => notificationService.notify(
        any(),
        waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
        checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
        onSuccess: any(named: 'onSuccess'),
        onError: any(named: 'onError'),
      ),
    ).thenAnswer((invocation) async {
      final params = invocation.positionalArguments.first as NotificationParams;
      if (params.atKey.key.endsWith('devices.policy')) {
        heartbeats.add(jsonDecode(params.value!) as Map<String, dynamic>);
      }
      return NotificationResult();
    });
    when(
      () => atClient.put(
        any(),
        any(),
        putRequestOptions: any(named: 'putRequestOptions'),
      ),
    ).thenAnswer((_) async => true);
    when(
      () => atClient.delete(
        any(),
        deleteRequestOptions: any(named: 'deleteRequestOptions'),
      ),
    ).thenAnswer((_) async => true);
    when(
      () => atClient.get(
        any(),
        getRequestOptions: any(named: 'getRequestOptions'),
      ),
    ).thenAnswer((invocation) {
      gets.add('${invocation.positionalArguments.first}');
      return answerGet();
    });
  });

  SshnpdImpl daemon() => SshnpdImpl(
    atClient: atClient,
    username: 'testuser',
    homeDirectory: Directory.systemTemp.path,
    device: 'testdevice',
    managerAtsigns: ['@manager'],
    policyManagerAtsign: policy.toAtsign(),
    sshClient: SupportedSshClient.openssh,
    makeDeviceInfoVisible: false,
    addSshPublicKeys: false,
    localSshdPort: 22,
    sshPublicKeyPermissions: '',
    ephemeralPermissions: '',
    sshAlgorithm: SupportedSshAlgorithm.rsa,
    deviceGroup: 'default',
    version: '1.0.0',
    permitOpen: ['localhost:22'],
    strict: false,
    clientKeyCheckInterval: Duration.zero,
    requireEnrollmentSignature: false,
  )..initialized = true;

  /// Every record [d] logs from now on.
  List<LogRecord> logsOf(SshnpdImpl d) {
    final records = <LogRecord>[];
    d.logger.logger.level = Level.ALL;
    d.logger.logger.onRecord.listen(records.add);
    return records;
  }

  /// The notification [policy]'s atServer sends when it has shared a config
  /// with the daemon, carrying [value].
  AtNotification shareNotification(String value) => AtNotification.empty()
    ..key = wideKey
    ..from = policy
    ..to = '@device'
    ..operation = 'update'
    ..value = value;

  /// The stream the daemon's atServer notifies it of a config share on.
  StreamController<AtNotification> configSubscription() =>
      subscriptions.lastWhere((s) => s.$1!.contains(':config')).$2;

  /// Runs [body] in a zone where time is faked, with [d] running.
  void whileRunning(
    SshnpdImpl d,
    void Function(FakeAsync async, bool Function() ran) body,
  ) {
    fakeAsync((async) {
      var ran = false;
      d.run().then((_) => ran = true);
      async.flushMicrotasks();
      body(async, () => ran);
    });
  }

  group('sshnpd learns its event logging config without waiting at'
      ' start', () {
    test('The daemon starts without waiting for its event logging'
        ' config', () {
      late final Completer<AtValue> fetch;
      answerGet = () => (fetch = Completer<AtValue>()).future;
      final d = daemon();

      whileRunning(d, (async, ran) {
        expect(ran(), isTrue, reason: 'run() returned with the fetch pending');
        expect(gets, hasLength(1), reason: 'the fetch at start is under way');
        expect(heartbeats, isEmpty);

        fetch.completeError(AtKeyNotFoundException('none shared'));
        async.flushMicrotasks();

        expect(heartbeats, hasLength(1));
        expect(heartbeats.single['needEventLoggingConfig'], isTrue);
        d.stop();
        async.flushMicrotasks();
      });
    });

    test('The daemon finds a config shared in an earlier run', () {
      answerGet = () => record(shared);
      final d = daemon();

      whileRunning(d, (async, ran) {
        expect(gets.single, contains('config.events.logging.sshnp'));
        expect(d.elc?.topic, shared.topic);
        expect(heartbeats, hasLength(1));
        expect(heartbeats.single, isNot(contains('needEventLoggingConfig')));
        async.elapse(const Duration(seconds: 30));
        expect(gets, hasLength(1), reason: 'no retry was needed');
        d.stop();
        async.flushMicrotasks();
      });
    });

    test('The daemon retries once when no notification comes', () {
      final d = daemon();

      whileRunning(d, (async, ran) {
        expect(gets, hasLength(1), reason: 'the fetch at start found none');
        expect(d.elc, isNull);
        answerGet = () => record(shared);

        async.elapse(
          const Duration(seconds: 5) - const Duration(milliseconds: 1),
        );
        expect(d.elc, isNull, reason: 'not before 5 seconds');
        expect(gets, hasLength(1));

        async.elapse(const Duration(milliseconds: 1));
        expect(gets, hasLength(2), reason: 'one more fetch');
        expect(d.elc?.topic, shared.topic);

        async.elapse(const Duration(minutes: 1));
        expect(gets, hasLength(2), reason: 'and no more once it holds it');
        d.stop();
        async.flushMicrotasks();
      });

      gets.clear();
      answerGet = missing;
      final notified = daemon();
      whileRunning(notified, (async, ran) {
        answerGet = () => record(shared);
        configSubscription().add(shareNotification('ignored'));
        async.flushMicrotasks();
        expect(notified.elc?.topic, shared.topic);

        async.elapse(const Duration(minutes: 1));
        expect(gets, hasLength(2), reason: 'no retry once it was notified');
        notified.stop();
        async.flushMicrotasks();
      });
    });

    test('The daemon keeps asking a policy service that never shares', () {
      final d = daemon();
      final records = logsOf(d);

      whileRunning(d, (async, ran) {
        async.elapse(
          DefaultSshnpdArgs.policyHeartbeatFrequency * 2 +
              const Duration(seconds: 5),
        );

        expect(heartbeats, hasLength(3), reason: 'a heartbeat in each cycle');
        expect(
          heartbeats.map((h) => h['needEventLoggingConfig']),
          everyElement(isTrue),
        );
        expect(
          gets,
          hasLength(4),
          reason: 'the fetch at start, then one retry for each of 3 cycles',
        );
        expect(
          records.where(
            (r) => r.message.contains('No event logging config from $policy'),
          ),
          hasLength(1),
        );
        expect(d.elc, isNull, reason: 'its sessions have no events to send');
        d.stop();
        async.flushMicrotasks();
      });
    });

    test('A stopped daemon fetches no config', () {
      // Its retry pending.
      final pending = daemon();
      whileRunning(pending, (async, ran) {
        expect(gets, hasLength(1));
        expect(async.nonPeriodicTimerCount, 1, reason: 'the retry is pending');
        answerGet = () => record(shared);

        pending.stop();
        async.flushMicrotasks();
        async.elapse(DefaultSshnpdArgs.policyHeartbeatFrequency * 2);

        expect(gets, hasLength(1), reason: 'no fetch after stop');
        expect(pending.elc, isNull);
        expect(async.pendingTimers, isEmpty);
      });

      // A fetch under way when it is stopped.
      gets.clear();
      answerGet = missing;
      final underway = daemon();
      whileRunning(underway, (async, ran) {
        final fetch = Completer<AtValue>();
        answerGet = () => fetch.future;
        configSubscription().add(shareNotification('ignored'));
        async.flushMicrotasks();
        expect(gets, hasLength(2), reason: 'a fetch is under way');

        underway.stop();
        async.flushMicrotasks();
        fetch.complete(AtValue()..value = jsonEncode(shared.toJson()));
        async.flushMicrotasks();

        expect(underway.elc, isNull, reason: 'it was stopped before it ended');
        expect(async.pendingTimers, isEmpty);
      });

      // Stopped while run() is still starting.
      gets.clear();
      heartbeats.clear();
      answerGet = missing;
      final starting = daemon();
      fakeAsync((async) {
        final deleting = Completer<bool>();
        when(
          () => atClient.delete(
            any(),
            deleteRequestOptions: any(named: 'deleteRequestOptions'),
          ),
        ).thenAnswer((_) => deleting.future);
        starting.run();
        async.flushMicrotasks();
        starting.stop();
        async.flushMicrotasks();
        deleting.complete(true);
        async.flushMicrotasks();
        async.elapse(DefaultSshnpdArgs.policyHeartbeatFrequency * 2);

        expect(gets, isEmpty, reason: 'it was stopped before it got to fetch');
        expect(heartbeats, isEmpty, reason: 'and before it got to ask');
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('The daemon reads the config only from its policy Atsign\'s'
        ' record', () {
      final d = daemon();

      whileRunning(d, (async, ran) {
        expect(gets, hasLength(1));
        final forgedValue = jsonEncode(forged.toJson());

        configSubscription().add(shareNotification(forgedValue));
        async.flushMicrotasks();
        expect(gets, hasLength(2), reason: 'the notification made it fetch');
        expect(d.elc, isNull, reason: 'there is no record, so none is held');

        answerGet = () => record(shared);
        configSubscription().add(shareNotification(forgedValue));
        async.flushMicrotasks();
        expect(gets, hasLength(3));
        expect(d.elc?.topic, shared.topic, reason: 'what the record says');
        d.stop();
        async.flushMicrotasks();
      });
    });
  });
}
