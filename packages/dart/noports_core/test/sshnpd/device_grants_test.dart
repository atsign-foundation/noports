import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
// ignore: implementation_imports
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:fake_async/fake_async.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/npa.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

class MockAtClient extends Mock implements AtClient {}

class MockAtNotification extends Mock implements AtNotification {}

class MockRemoteSecondary extends Mock implements RemoteSecondary {}

class FakeVerbBuilder extends Fake implements VerbBuilder {}

class MockNotificationService extends Mock implements NotificationService {}

class FakeNotificationParams extends Fake implements NotificationParams {}

/// Records each auth check a daemon asks for, and refuses it.
class RecordingAuthChecker implements AuthChecker {
  final List<String> asked = [];

  @override
  Future<NPAAuthCheckResponse> mayConnect({
    required String clientAtsign,
  }) async {
    asked.add(clientAtsign);
    return NPAAuthCheckResponse(
      authorized: false,
      message: 'refused by the test',
      permitOpen: [],
    );
  }
}

/// Fails each auth check the way a policy request that could not be sent does.
class ThrowingAuthChecker implements AuthChecker {
  final Object error;

  ThrowingAuthChecker(this.error);

  @override
  Future<NPAAuthCheckResponse> mayConnect({
    required String clientAtsign,
  }) async {
    throw error;
  }
}

/// Never answers an auth check.
class SilentAuthChecker implements AuthChecker {
  @override
  Future<NPAAuthCheckResponse> mayConnect({required String clientAtsign}) =>
      Completer<NPAAuthCheckResponse>().future;
}

void main() {
  late MockAtClient atClient;
  late MockNotificationService notificationService;
  late RecordingAuthChecker checker;
  late SshnpdImpl daemon;

  setUpAll(() {
    registerFallbackValue(FakeVerbBuilder());
    registerFallbackValue(FakeNotificationParams());
  });

  SshnpdImpl buildDaemon(AuthChecker? authChecker, {bool withPolicy = true}) {
    return SshnpdImpl(
      atClient: atClient,
      username: 'testuser',
      homeDirectory: '/home/testuser',
      device: 'pump',
      managerAtsigns: ['@manager'],
      policyManagerAtsign: withPolicy ? '@p'.toAtsign() : null,
      authChecker: authChecker,
      sshClient: SupportedSshClient.openssh,
      makeDeviceInfoVisible: false,
      addSshPublicKeys: false,
      localSshdPort: 22,
      sshPublicKeyPermissions: '',
      ephemeralPermissions: '',
      sshAlgorithm: SupportedSshAlgorithm.rsa,
      deviceGroup: 'default',
      version: '1.0.0',
      permitOpen: ['*:*'],
      strict: false,
      clientKeyCheckInterval: Duration.zero,
      requireEnrollmentSignature: false,
    );
  }

  Future<NotificationResult> notifyCall() => notificationService.notify(
    any(),
    checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
    waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
    onSuccess: any(named: 'onSuccess'),
    onError: any(named: 'onError'),
  );

  setUp(() {
    atClient = MockAtClient();
    when(() => atClient.getCurrentAtSign()).thenReturn('@d');
    notificationService = MockNotificationService();
    when(() => atClient.notificationService).thenReturn(notificationService);
    when(notifyCall).thenAnswer((_) async => NotificationResult());
    checker = RecordingAuthChecker();
    daemon = buildDaemon(checker);
  });

  AtNotification notification(String from, String key) {
    final n = MockAtNotification();
    when(() => n.id).thenReturn('notification-1');
    when(() => n.from).thenReturn(from);
    when(() => n.to).thenReturn('@d');
    when(() => n.key).thenReturn(key);
    when(() => n.value).thenReturn('');
    when(() => n.receivedUnder).thenReturn(legacyCryptoProviderId);
    return n;
  }

  group('Given a daemon for "pump" with a policy service', () {
    test(
      '13 A daemon sends no policy check for a message that is not a request',
      () async {
        daemon.logger.logger.level = Level.ALL;
        final records = <LogRecord>[];
        final sub = daemon.logger.logger.onRecord.listen(records.add);
        addTearDown(sub.cancel);
        final keys = [
          ('@p', '@d:ack.1.auth_checks.__rpcs.pump.sshnp@p'),
          ('@c', '@d:ack.1.auth_checks.__rpcs.pump.sshnp@c'),
          ('@c', '@d:x.ping.pump.sshnp@c'),
          ('@c', '@d:pump.sshnp@c'),
          ('@c', '@d:.pump.sshnp@c'),
        ];
        for (final (from, key) in keys) {
          await daemon.clientRequestNotificationHandler(
            notification(from, key),
          );
          expect(checker.asked, isEmpty, reason: key);
        }
        expect(
          records.where(
            (r) =>
                r.level == Level.WARNING &&
                r.message.contains('names no request this daemon handles'),
          ),
          hasLength(keys.length - 1),
        );
        expect(
          records.where(
            (r) =>
                r.level == Level.FINER &&
                r.message.contains('from @p to the listener it is for'),
          ),
          hasLength(1),
          reason: "the policy service's answer is left to the policy check",
        );
      },
    );

    test('when a stranger sends an events message, then the daemon logs it'
        ' at warning', () async {
      final records = <LogRecord>[];
      daemon.logger.logger.level = Level.ALL;
      final sub = daemon.logger.logger.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      await daemon.clientRequestNotificationHandler(
        notification('@c', '@d:abcd1234.events.logging.pump.sshnp@c'),
      );

      expect(checker.asked, isEmpty);
      expect(
        records.where(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains(
                'Ignoring abcd1234.events.logging from @c, which names no'
                ' request',
              ),
        ),
        hasLength(1),
        reason: 'only events from its own Atsign are its own traffic',
      );
    });

    test('when a report from another Atsign reaches the policy listener,'
        ' then the daemon logs it at warning', () async {
      final records = <LogRecord>[];
      daemon.logger.logger.level = Level.ALL;
      final sub = daemon.logger.logger.onRecord.listen(records.add);
      addTearDown(sub.cancel);
      AtNotification report(String from) {
        final n = notification(from, '@d:report.pump.devices.policy.sshnp@p');
        when(() => n.to).thenReturn('@d');
        return n;
      }

      daemon.policyNotificationHandler(report('@c'));
      daemon.policyNotificationHandler(report('@d'));
      await pumpEventQueue();

      expect(
        records
            .where((r) => r.message.contains('"report" message received'))
            .map((r) => (r.level, r.message.contains('from @c'))),
        [(Level.WARNING, true)],
      );
      expect(
        records.where(
          (r) =>
              r.level == Level.FINER &&
              r.message.contains("this daemon's own report"),
        ),
        hasLength(1),
        reason: 'its own report is left to its policy service',
      );
    });

    test(
      'a single-label type the daemon does not handle gets no auth check',
      () async {
        await daemon.clientRequestNotificationHandler(
          notification('@c', '@d:heartbeat.pump.sshnp@c'),
        );
        expect(checker.asked, isEmpty);
      },
    );

    test('the original reverse ssh request and its private key get no auth'
        ' check', () async {
      for (final type in ['sshd', 'privatekey']) {
        await daemon.clientRequestNotificationHandler(
          notification('@c', '@d:$type.pump.sshnp@c'),
        );
      }
      expect(checker.asked, isEmpty);
    });

    test('every request type the daemon handles from a caller who is not a'
        ' manager gets an auth check', () async {
      const types = [
        'sshpublickey',
        'ping',
        'ssh_request',
        'npt_request',
        'relay_latency_request',
      ];
      for (final type in types) {
        await daemon.clientRequestNotificationHandler(
          notification('@c', '@d:$type.pump.sshnp@c'),
        );
      }
      expect(checker.asked, List.filled(types.length, '@c'));
    });
  });

  group('Given a daemon for "pump" with managers and no policy service', () {
    setUp(() => daemon = buildDaemon(null, withPolicy: false));

    test('when a client that is not a manager asks, then the daemon denies'
        ' it, naming the managers list', () async {
      final answer = await daemon.authCheck(
        notification('@c', '@d:npt_request.pump.sshnp@c'),
      );

      expect(answer.authorized, isFalse);
      expect(answer.message, '@c is not in --managers list');
    });

    test('when a sender that is not an Atsign sends a policy answer, then the'
        ' daemon logs it at warning', () async {
      final records = <LogRecord>[];
      daemon.logger.logger.level = Level.ALL;
      final sub = daemon.logger.logger.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      await daemon.clientRequestNotificationHandler(
        notification(
          'not an atsign',
          '@d:ack.1.auth_checks.__rpcs.pump.sshnpnot an atsign',
        ),
      );

      expect(
        records.where(
          (r) =>
              r.level == Level.WARNING &&
              r.message.contains('names no request this daemon handles'),
        ),
        hasLength(1),
        reason: 'a sender that is not an Atsign is never its policy service',
      );
    });
  });

  group(
    'Given a daemon whose session-mutex write is refused as unauthorised',
    () {
      late List<LogRecord> records;

      setUp(() {
        final remote = MockRemoteSecondary();
        when(() => atClient.getRemoteSecondary()).thenReturn(remote);
        when(() => remote.executeVerb(any())).thenThrow(
          AtExceptionUtils.get(
            'AT0009',
            'Enrollment Id: e1 is not authorized for update operation'
                ' on the key: s1.session_mutexes.sshnp@d',
          ),
        );
        records = [];
        daemon.logger.logger.level = Level.ALL;
        final sub = daemon.logger.logger.onRecord.listen(records.add);
        addTearDown(sub.cancel);
      });

      test('when a session request arrives, then it declines it and logs why'
          ' at shout', () async {
        final request = MockAtNotification();
        when(() => request.from).thenReturn('@c');
        when(() => request.value).thenReturn(
          jsonEncode({
            'payload': {'sessionId': Uuid().v4(), 'direct': true},
            'signature': 'test-signature',
            'hashingAlgo': 'sha256',
            'signingAlgo': 'rsa2048',
          }),
        );

        expect(
          await daemon.tryAcquireSessionMutex(request, 'npt_request'),
          isFalse,
        );
        expect(
          records.where(
            (r) =>
                r.level == Level.SHOUT &&
                r.message.contains('refused its session mutex') &&
                r.message.contains('as unauthorized'),
          ),
          hasLength(1),
        );
      });
    },
  );

  group('Given a daemon with a policy service, and a client that is not a'
      ' manager', () {
    test(
      'a daemon denies a request when it cannot ask its policy service',
      () async {
        final causes = [
          AtClientException.message('send failed'),
          TimeoutException('notify timed out'),
        ];
        for (final cause in causes) {
          final daemon = buildDaemon(ThrowingAuthChecker(cause));
          daemon.logger.logger.level = Level.ALL;
          final records = <LogRecord>[];
          final sub = daemon.logger.logger.onRecord.listen(records.add);

          await daemon.clientRequestNotificationHandler(
            notification('@c', '@d:ping.pump.sshnp@c'),
          );
          await sub.cancel();

          final denials = records.where(
            (r) => r.message.contains('Ignoring ping from @c'),
          );
          expect(
            denials,
            hasLength(1),
            reason: '$cause: the request is denied',
          );
          expect(denials.single.level, Level.SHOUT);
          expect(
            denials.single.message,
            contains(
              'which is not authorized: Could not ask the authorizer: $cause',
            ),
          );
          expect(
            records.where(
              (r) =>
                  r.message.contains('Unexpected exception') ||
                  r.message.contains('Stack Trace'),
            ),
            isEmpty,
            reason:
                '$cause: the failure is a denial, not an unexpected'
                ' exception',
          );
        }
        verifyNever(notifyCall);
      },
    );

    test('when its policy check fails with an Error, then the daemon ignores'
        ' the request and logs the error with its stack trace', () async {
      final daemon = buildDaemon(ThrowingAuthChecker(StateError('a bug')));
      final records = <LogRecord>[];
      final sub = daemon.logger.logger.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      await daemon.clientRequestNotificationHandler(
        notification('@c', '@d:ping.pump.sshnp@c'),
      );

      expect(
        records.where(
          (r) => r.message.contains('Could not ask the authorizer'),
        ),
        isEmpty,
        reason: 'an Error is not taken for a failure to ask',
      );
      expect(
        records.where((r) => r.message.contains('Unexpected exception')),
        hasLength(1),
      );
      expect(
        records.where((r) => r.message.startsWith('Stack Trace:')),
        hasLength(1),
      );
      verifyNever(notifyCall);
    });

    test('a daemon denies a request when its policy service does not answer'
        ' within 10 seconds', () {
      fakeAsync((async) {
        final daemon = buildDaemon(SilentAuthChecker());
        final records = <LogRecord>[];
        final sub = daemon.logger.logger.onRecord.listen(records.add);
        var handled = false;
        daemon
            .clientRequestNotificationHandler(
              notification('@c', '@d:ping.pump.sshnp@c'),
            )
            .then((_) => handled = true);
        async.elapse(const Duration(seconds: 9));
        expect(handled, isFalse, reason: 'the daemon waits 10 seconds');
        async.elapse(const Duration(seconds: 2));
        expect(handled, isTrue, reason: 'the daemon stops waiting');
        sub.cancel();
        expect(
          records.where(
            (r) =>
                r.level == Level.SHOUT &&
                r.message.contains(
                  'Ignoring ping from @c, which is not authorized:'
                  ' Timed out waiting for authorizer response',
                ),
          ),
          hasLength(1),
        );
      });
      verifyNever(notifyCall);
    });

    test('a manager\'s ping is answered with a notify', () async {
      await daemon.clientRequestNotificationHandler(
        notification('@manager', '@d:ping.pump.sshnp@manager'),
      );
      verify(notifyCall).called(1);
    });
  });
}
