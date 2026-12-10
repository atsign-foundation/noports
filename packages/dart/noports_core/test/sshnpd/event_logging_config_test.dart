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

/// A daemon whose grants make it [narrow].
class _NarrowDaemon extends SshnpdImpl {
  _NarrowDaemon({
    required super.atClient,
    required super.username,
    required super.homeDirectory,
    required super.device,
    required super.managerAtsigns,
    required super.policyManagerAtsign,
    required super.sshClient,
    required super.makeDeviceInfoVisible,
    required super.addSshPublicKeys,
    required super.localSshdPort,
    required super.sshPublicKeyPermissions,
    required super.ephemeralPermissions,
    required super.sshAlgorithm,
    required super.deviceGroup,
    required super.version,
    required super.permitOpen,
    required super.strict,
    required super.clientKeyCheckInterval,
    required super.requireEnrollmentSignature,
  });

  @override
  bool get narrow => true;
}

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

  /// How many more heartbeats fail to send.
  late int failingHeartbeats;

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
    failingHeartbeats = 0;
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
        if (failingHeartbeats > 0) {
          failingHeartbeats--;
          throw Exception('the atServer is unreachable');
        }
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

  SshnpdImpl daemon({bool narrow = false, String policyAtsign = policy}) =>
      (narrow ? _NarrowDaemon.new : SshnpdImpl.new)(
    atClient: atClient,
    username: 'testuser',
    homeDirectory: Directory.systemTemp.path,
    device: 'testdevice',
    managerAtsigns: ['@manager'],
    policyManagerAtsign: policyAtsign.toAtsign(),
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
        expect(
          heartbeats.single['needEventLoggingConfig'],
          isTrue,
          reason: 'a policy service started since shares it again',
        );
        async.elapse(DefaultSshnpdArgs.policyHeartbeatFrequency);
        expect(heartbeats, hasLength(2));
        expect(
          heartbeats.last,
          isNot(contains('needEventLoggingConfig')),
          reason: 'only the first heartbeat of a run asks once it holds one',
        );
        expect(async.nonPeriodicTimerCount, 0, reason: 'no retry is pending');
        async.elapse(const Duration(seconds: 30));
        expect(gets, hasLength(1), reason: 'no retry was needed');
        d.stop();
        async.flushMicrotasks();
      });
    });

    test('a first heartbeat that is not sent leaves the ask for the next', () {
      answerGet = () => record(shared);
      failingHeartbeats = 1;
      final d = daemon();

      whileRunning(d, (async, ran) {
        expect(d.elc?.topic, shared.topic);
        async.elapse(DefaultSshnpdArgs.policyHeartbeatFrequency * 2);
        expect(
          heartbeats.map((h) => h['needEventLoggingConfig']),
          [true, true, null],
        );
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

      // Stopped while its heartbeat is in flight.
      gets.clear();
      final asking = daemon();
      when(
        () => atClient.delete(
          any(),
          deleteRequestOptions: any(named: 'deleteRequestOptions'),
        ),
      ).thenAnswer((_) async => true);
      fakeAsync((async) {
        final sending = Completer<NotificationResult>();
        when(
          () => notificationService.notify(
            any(),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((invocation) {
          final params =
              invocation.positionalArguments.first as NotificationParams;
          return params.atKey.key.endsWith('devices.policy')
              ? sending.future
              : Future.value(NotificationResult());
        });
        asking.run();
        async.flushMicrotasks();
        asking.stop();
        async.flushMicrotasks();
        sending.complete(NotificationResult());
        async.flushMicrotasks();

        expect(async.pendingTimers, isEmpty, reason: 'no retry after stop');
        async.elapse(DefaultSshnpdArgs.policyHeartbeatFrequency * 2);
        expect(gets, hasLength(1), reason: 'only the fetch at start');
      });

      // A config notification delivered after it was stopped.
      final late = daemon();
      fakeAsync((async) {
        late.run();
        async.flushMicrotasks();
        late.stop();
        late.handlePolicyConfigNotification(
          AtNotification.empty()
            ..key = '@device:config.testdevice.devices.policy.sshnp$policy'
            ..value = jsonEncode({'eventLoggingConfig': shared.toJson()}),
        );
        async.flushMicrotasks();

        expect(late.elc, isNull, reason: 'a stopped daemon takes no config');
      });
    });

    test('The daemon listens only for its own config share from its policy'
        ' Atsign', () {
      void listensOnlyFor({
        required bool narrow,
        required String policyAtsign,
      }) {
        const wideName = 'config.events.logging.sshnp';
        const narrowName = 'config.events.logging.testdevice.sshnp';
        final String own = narrow ? narrowName : wideName;
        final String foreign = narrow ? wideName : narrowName;
        String key(String name, [String? sharedBy]) =>
            '@device:$name${sharedBy ?? policyAtsign}';
        String withX(String text, int at) => text.replaceRange(at, at + 1, 'X');

        final d = daemon(narrow: narrow, policyAtsign: policyAtsign);
        subscriptions.clear();
        whileRunning(d, (async, ran) {
          final String regex = subscriptions
              .map((s) => s.$1!)
              .singleWhere((r) => r.contains(':config'));
          bool matches(String text) => RegExp(regex).hasMatch(text);

          expect(matches(key(own)), isTrue, reason: 'its own: $regex');
          final String sharedKey = key(own);
          final List<String> refused = [
            '${sharedKey}x',
            '$sharedKey.extra',
            key(foreign),
            key(own, '@other'),
            key(own, '@${policyAtsign.substring(policyAtsign.length - 4)}'),
            for (var i = 0; i < sharedKey.length; i++)
              if (sharedKey[i] == '.') withX(sharedKey, i),
          ];
          expect(refused, isNotEmpty);
          for (final refusedKey in refused) {
            expect(matches(refusedKey), isFalse, reason: '$refusedKey: $regex');
          }
          d.stop();
          async.flushMicrotasks();
        });
      }

      listensOnlyFor(narrow: false, policyAtsign: policy);
      listensOnlyFor(narrow: true, policyAtsign: policy);
      listensOnlyFor(narrow: false, policyAtsign: '@po|licy');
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
