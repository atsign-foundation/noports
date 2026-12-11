import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
// ignore: implementation_imports
import 'package:at_client/src/client/remote_secondary.dart';
import 'package:at_commons/at_builders.dart';
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/src/common/features.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/version.dart';
import 'package:test/test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:uuid/uuid.dart';

import '../../sshnp_core_constants.dart';
import '../../sshnp_mocks.dart';
import '../sshnp_ssh_key_handler/sshnp_ssh_key_handler_mocks.dart';
import 'sshnpd_channel_mocks.dart';

void main() {
  group('SshnpdChannel', () {
    late MockAtClient mockAtClient;
    late MockNotificationService mockNotificationService;
    late MockSshnpParams mockParams;
    late String sessionId;
    late String namespace;
    late StreamController<AtNotification> notificationStreamController;
    late NotifyStub notifyStub;
    late SubscribeStub subscribeStub;
    late HandleSshnpdPayloadStub payloadStub;
    late StubbedSshnpdChannel stubbedSshnpdChannel;

    // Invocation patterns as closures so they can be referred to by name
    // instead of explicitly writing these calls several times in the test
    notifyInvocation() => notifyStub(
      any(),
      any(),
      checkForFinalDeliveryStatus: any(named: 'checkForFinalDeliveryStatus'),
      waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
      ttln: any(named: 'ttln'),
    );
    subscribeInvocation() => subscribeStub(
      regex: any(named: 'regex'),
      shouldDecrypt: any(named: 'shouldDecrypt'),
    );
    payloadInvocation() => payloadStub(any());
    String device = 'myDevice';

    setUp(() {
      mockAtClient = MockAtClient();
      when(
        () => mockAtClient.getPreferences(),
      ).thenReturn(AtClientPreference());
      mockNotificationService = MockNotificationService();
      when(
        () => mockAtClient.notificationService,
      ).thenReturn(mockNotificationService);
      mockParams = MockSshnpParams();
      when(() => mockParams.verbose).thenReturn(false);
      sessionId = Uuid().v4();

      notificationStreamController = StreamController.broadcast();
      notifyStub = NotifyStub();
      subscribeStub = SubscribeStub();
      payloadStub = HandleSshnpdPayloadStub();

      when(() => mockParams.device).thenReturn(device);
      namespace = '$device.sshnp';

      stubbedSshnpdChannel = StubbedSshnpdChannel(
        atClient: mockAtClient,
        params: mockParams,
        sessionId: sessionId,
        namespace: namespace,
        notify: notifyStub.call,
        subscribe: subscribeStub.call,
        handleSshnpdPayload: payloadStub.call,
      );

      registerFallbackValue(AtKey());
      registerFallbackValue(Duration(minutes: 1));
      registerFallbackValue(AtNotification.empty());
    });

    test('public API', () {
      expect(stubbedSshnpdChannel.atClient, mockAtClient);
      expect(stubbedSshnpdChannel.params, mockParams);
      expect(stubbedSshnpdChannel.sessionId, sessionId);
      expect(stubbedSshnpdChannel.namespace, namespace);
    }); // test public API

    whenInitialization() {
      when(() => mockParams.clientAtSign).thenReturn('@client');
      when(() => mockParams.sshnpdAtSign).thenReturn('@sshnpd');
      when(
        subscribeInvocation,
      ).thenAnswer((_) => notificationStreamController.stream);
    }

    test('Initialization', () async {
      whenInitialization();
      expect(stubbedSshnpdChannel.sshnpdAck, SshnpdAck.notAcknowledged);
      expect(stubbedSshnpdChannel.initializeStarted, false);

      verifyNever(subscribeInvocation);

      // it's okay to call this directly for testing purposes
      await expectLater(stubbedSshnpdChannel.initialize(), completes);

      verify(
        () => subscribeStub(
          regex: '$sessionId.$namespace@sshnpd\$',
          shouldDecrypt: true,
        ),
      ).called(1);
    }); // test Initialization

    test('cancelSubscriptions detaches the session listener', () async {
      whenInitialization();
      await expectLater(stubbedSshnpdChannel.initialize(), completes);
      expect(notificationStreamController.hasListener, isTrue);

      await stubbedSshnpdChannel.cancelSubscriptions();
      expect(
        notificationStreamController.hasListener,
        isFalse,
        reason: 'a finished session must not stay attached to the AtClient',
      );

      // Npt.close may run more than once
      await expectLater(stubbedSshnpdChannel.cancelSubscriptions(), completes);
    });

    group('handlePingResponses', () {
      late SshnpdChannel c;
      pingTestParameterizedSetUp({required bool? daemonTwinKeys}) {
        c = SshnpdDefaultChannel(
          atClient: mockAtClient,
          params: mockParams,
          sessionId: 'abcde',
          namespace: 'test',
        );
        when(() => mockParams.sshnpdAtSign).thenReturn('@device');
        when(() => mockParams.clientAtSign).thenReturn('@client');

        when(
          () => mockNotificationService.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt'),
          ),
        ).thenAnswer((invocation) => notificationStreamController.stream);

        Map<String, dynamic> pingResponse = {
          'devicename': device,
          'deviceGroupName': DefaultSshnpdArgs.deviceGroupName,
          'version': packageVersion,
          'corePackageVersion': packageVersion,
          'supportedFeatures': {
            DaemonFeature.srAuth.name: true,
            DaemonFeature.srE2ee.name: true,
            DaemonFeature.acceptsPublicKeys.name: false,
            DaemonFeature.supportsPortChoice.name: true,
            DaemonFeature.adjustableTimeout.name: true,
            DaemonFeature.controlChannelHeartbeats.name: true,
            DaemonFeature.supportsRamEscr.name: true,
          },
          'authModes': RelayAuthMode.values.map((c) => c.name).toList(),
          'allowedServices': '*:*',
          'npCpVersion': DaemonFeature.latestVersion.toString(),
        };
        switch (daemonTwinKeys) {
          case true:
            pingResponse['supportedFeatures']![DaemonFeature.twinKeys.name] =
                true;
            break;
          case false:
            pingResponse['supportedFeatures']![DaemonFeature.twinKeys.name] =
                false;
            break;
          case null:
            // don't add into the pingResponse at all
            break;
        }
        registerFallbackValue(NotificationParams());
        when(
          () => mockNotificationService.notify(
            any(),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            encryptValue: any(named: 'encryptValue'),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
            onSentToSecondary: any(named: 'onSentToSecondary'),
          ),
        ).thenAnswer((i) async {
          notificationStreamController.add(
            AtNotification(
              '1',
              'heartbeat.device_id',
              '@device',
              '@client',
              DateTime.now().millisecondsSinceEpoch,
              'update',
              false,
              value: jsonEncode(pingResponse),
              operation: 'update',
            ),
          );
          return NotificationResult();
        });
      }

      test('twinKeys true if daemon says true', () async {
        pingTestParameterizedSetUp(daemonTwinKeys: true);
        await c.featureCheck([DaemonFeature.srE2ee]);
        expect(c.twinKeys, true);
      });
      test('twinKeys false if daemon says false', () async {
        pingTestParameterizedSetUp(daemonTwinKeys: false);
        await c.featureCheck([DaemonFeature.srE2ee]);
        expect(c.twinKeys, false);
      });
      test('twinKeys false if daemon says null', () async {
        pingTestParameterizedSetUp(daemonTwinKeys: null);
        await c.featureCheck([DaemonFeature.srE2ee]);
        expect(c.twinKeys, false);
      });
      test(
        'Given a ping, when the daemon answers, then the ping stops listening',
        () async {
          pingTestParameterizedSetUp(daemonTwinKeys: true);
          await c.featureCheck([DaemonFeature.srE2ee]);
          await pumpEventQueue();
          expect(
            notificationStreamController.hasListener,
            isFalse,
            reason: 'one answer is all a ping needs',
          );
        },
      );
      test('Given a ping, when the daemon answers with its atSign in another '
          'case, then the answer is accepted', () async {
        pingTestParameterizedSetUp(daemonTwinKeys: true);
        when(() => mockParams.sshnpdAtSign).thenReturn('@Device');
        await expectLater(c.featureCheck([DaemonFeature.srE2ee]), completes);
        expect(c.twinKeys, true);
      });
    });
    group('Given a ping, when the heartbeat that answers it arrives while the '
        'ping is still being sent', () {
      late SshnpdChannel c;
      late List<Object> uncaught;
      late _Warnings warnings;

      setUp(() {
        uncaught = [];
        warnings = _Warnings();
        final previous = AtSignLogger.defaultLoggingHandler;
        AtSignLogger.defaultLoggingHandler = warnings;
        addTearDown(() => AtSignLogger.defaultLoggingHandler = previous);
        when(() => mockParams.verbose).thenReturn(true);
        when(() => mockParams.sshnpdAtSign).thenReturn('@device');
        when(() => mockParams.clientAtSign).thenReturn('@client');
        c = SshnpdDefaultChannel(
          atClient: mockAtClient,
          params: mockParams,
          sessionId: 'abcde',
          namespace: 'test',
        );
        when(
          () => mockNotificationService.subscribe(
            regex: any(named: 'regex'),
            shouldDecrypt: any(named: 'shouldDecrypt'),
          ),
        ).thenAnswer((_) => notificationStreamController.stream);
        registerFallbackValue(NotificationParams());
      });

      /// Pings @device's device, whose heartbeat from [from] holds [value];
      /// completes with what the feature check threw, or null.
      Future<Object?> pingAnsweredWith(
        String value, {
        String from = '@device',
        Duration timeout = const Duration(seconds: 5),
      }) {
        when(
          () => mockNotificationService.notify(
            any(),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            encryptValue: any(named: 'encryptValue'),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
            onSentToSecondary: any(named: 'onSentToSecondary'),
          ),
        ).thenAnswer((_) async {
          notificationStreamController.add(
            AtNotification(
              '1',
              '@client:heartbeat.$device.sshnp$from',
              from,
              '@client',
              DateTime.now().millisecondsSinceEpoch,
              'update',
              false,
              value: value,
              operation: 'update',
            ),
          );
          await Future.delayed(const Duration(milliseconds: 100));
          return NotificationResult();
        });
        final outcome = Completer<Object?>();
        runZonedGuarded(
          () => c
              .featureCheck([DaemonFeature.srE2ee], timeout: timeout)
              .then(
                (_) => outcome.complete(null),
                onError: (Object e) => outcome.complete(e),
              ),
          (e, _) => uncaught.add(e),
        );
        return outcome.future;
      }

      for (final (String what, String value) in [
        ('not JSON', 'not json'),
        ('a JSON list', '[1, 2]'),
        ('a JSON string', '"text"'),
        ('JSON null', 'null'),
      ]) {
        test('and it holds $what, then the ping fails at once, naming the '
            'daemon and device', () async {
          final watch = Stopwatch()..start();
          final Object? thrown = await pingAnsweredWith(value);

          expect(
            thrown,
            isA<SshnpError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('Device $device of @device'),
                contains('not a JSON object'),
              ),
            ),
            reason: 'a heartbeat holding $what fails the ping, saying why',
          );
          expect(
            watch.elapsed,
            lessThan(const Duration(seconds: 2)),
            reason: 'the ping fails without waiting out its timeout',
          );
          expect(
            uncaught,
            isEmpty,
            reason: 'no error escapes the heartbeat listener or the ping',
          );
          expect(
            warnings.messages,
            contains(contains('Device $device of @device')),
            reason: 'the bad heartbeat is logged at warning',
          );
          await pumpEventQueue();
          expect(
            notificationStreamController.hasListener,
            isFalse,
            reason: 'the ping stops listening',
          );
        });
      }

      test('and it holds a JSON object, then the ping completes', () async {
        final Object? thrown = await pingAnsweredWith(
          jsonEncode({
            'supportedFeatures': {DaemonFeature.srE2ee.name: true},
          }),
        );

        expect(thrown, isNull, reason: 'a JSON object answers the ping');
        expect(uncaught, isEmpty, reason: 'no error escapes the ping');
      });

      test('and it holds no JSON but is from another Atsign, then the ping '
          'ignores it', () async {
        final Object? thrown = await pingAnsweredWith(
          'not json',
          from: '@stranger',
          timeout: const Duration(milliseconds: 500),
        );

        expect(
          thrown,
          isA<TimeoutException>(),
          reason: "a stranger's heartbeat neither answers nor fails the ping",
        );
        expect(uncaught, isEmpty, reason: 'no error escapes the ping');
      });
    });
    group('handleSshnpdResponses', () {
      test('handleSshnpdResponses', () async {
        whenInitialization();
        await expectLater(stubbedSshnpdChannel.initialize(), completes);
        when(payloadInvocation).thenAnswer((_) async => SshnpdAck.acknowledged);

        Future<SshnpdAck> ack = stubbedSshnpdChannel.waitForDaemonResponse();

        // manually add a notification to the stream
        final String notificationId = Uuid().v4();
        notificationStreamController.add(
          AtNotification.empty()
            ..id = notificationId
            ..to = '@client'
            ..from = '@sshnpd'
            ..key = '$sessionId.$namespace@sshnpd',
        );

        await expectLater(ack, completes);

        verify(
          () => payloadStub(
            any<AtNotification>(
              that: predicate(
                (AtNotification notification) =>
                    notification.id == notificationId,
              ),
            ),
          ),
        ).called(1);

        expect(stubbedSshnpdChannel.sshnpdAck, SshnpdAck.acknowledged);
      }); // test handleSshnpdResponses

      test('handleSshnpdResponses - acknowledged with errors', () async {
        whenInitialization();
        await expectLater(stubbedSshnpdChannel.initialize(), completes);
        when(
          payloadInvocation,
        ).thenAnswer((_) async => SshnpdAck.acknowledgedWithErrors);

        Future<SshnpdAck> ack = stubbedSshnpdChannel.waitForDaemonResponse();

        // manually add a notification to the stream
        final String notificationId = Uuid().v4();
        notificationStreamController.add(
          AtNotification.empty()
            ..id = notificationId
            ..to = '@client'
            ..from = '@sshnpd'
            ..key = '$sessionId.$namespace@sshnpd',
        );

        await expectLater(ack, completes);

        verify(
          () => payloadStub(
            any<AtNotification>(
              that: predicate(
                (AtNotification notification) =>
                    notification.id == notificationId,
              ),
            ),
          ),
        ).called(1);

        expect(
          stubbedSshnpdChannel.sshnpdAck,
          SshnpdAck.acknowledgedWithErrors,
        );
      }); // test handleSshnpdResponses - acknowledged with errors

      test('handleSshnpdResponses - not acknowledged', () async {
        whenInitialization();
        await expectLater(stubbedSshnpdChannel.initialize(), completes);
        when(
          payloadInvocation,
        ).thenAnswer((_) async => SshnpdAck.notAcknowledged);

        Future<SshnpdAck> ack = stubbedSshnpdChannel.waitForDaemonResponse(
          maxWaitMillis: 300,
        );

        // manually add a notification to the stream
        final String notificationId = Uuid().v4();
        notificationStreamController.add(
          AtNotification.empty()
            ..id = notificationId
            ..to = '@client'
            ..from = '@sshnpd'
            ..key = '$sessionId.$namespace@sshnpd',
        );

        await expectLater(ack, completes);

        verify(
          () => payloadStub(
            any<AtNotification>(
              that: predicate(
                (AtNotification notification) =>
                    notification.id == notificationId,
              ),
            ),
          ),
        ).called(1);

        expect(stubbedSshnpdChannel.sshnpdAck, SshnpdAck.notAcknowledged);
      }); // test handleSshnpdResponses - not acknowledged
    }); // group handleSshnpdResponses

    group('sharePublicKeyIfRequired', () {
      test('sharePublicKeyIfRequired', () async {
        when(() => mockParams.sendSshPublicKey).thenReturn(true);
        MockAtSshKeyPair identityKeyPair = MockAtSshKeyPair();

        when(
          () => identityKeyPair.publicKeyContents,
        ).thenReturn(TestingKeyPair.public);

        when(() => mockParams.clientAtSign).thenReturn('@client');
        when(() => mockParams.sshnpdAtSign).thenReturn('@sshnpd');

        when(
          () => notifyStub(
            any<AtKey>(
              that: predicate((AtKey key) => key.key == 'sshpublickey'),
            ),
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            ttln: any(named: 'ttln'),
            maxTries: any(named: 'maxTries'),
          ),
        ).thenAnswer((_) async {
          return NotificationResult();
        });

        verifyNever(notifyInvocation);

        await expectLater(
          stubbedSshnpdChannel.sharePublicKeyIfRequired(identityKeyPair),
          completes,
        );

        verify(
          () => notifyStub(
            any<AtKey>(
              that: predicate((AtKey key) => key.key == 'sshpublickey'),
            ),
            TestingKeyPair.public,
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            ttln: any(named: 'ttln'),
            maxTries: any(named: 'maxTries'),
          ),
        ).called(1);
      }); // test sharePublicKeyIfRequired

      test('sharePublicKeyIfRequired - sendSshPublicKey = false', () async {
        when(() => mockParams.sendSshPublicKey).thenReturn(false);
        MockAtSshKeyPair identityKeyPair = MockAtSshKeyPair();

        when(
          () => identityKeyPair.publicKeyContents,
        ).thenReturn(TestingKeyPair.public);

        verifyNever(notifyInvocation);

        await expectLater(
          stubbedSshnpdChannel.sharePublicKeyIfRequired(identityKeyPair),
          completes,
        );

        verifyNever(notifyInvocation);
      }); // test sharePublicKeyIfRequired - sendSshPublicKey = false

      test('sharePublicKeyIfRequired - identityKeyPair = null', () async {
        when(() => mockParams.sendSshPublicKey).thenReturn(true);

        verifyNever(notifyInvocation);

        await expectLater(
          stubbedSshnpdChannel.sharePublicKeyIfRequired(null),
          completes,
        );

        verifyNever(notifyInvocation);
      }); // test sharePublicKeyIfRequired - sendSshPublicKey = false

      test(
        'sharePublicKeyIfRequired - malformed public key contents',
        () async {
          when(() => mockParams.sendSshPublicKey).thenReturn(true);
          MockAtSshKeyPair identityKeyPair = MockAtSshKeyPair();

          when(
            () => identityKeyPair.publicKeyContents,
          ).thenReturn("I'm not an ssh public key!");

          verifyNever(notifyInvocation);

          await expectLater(
            stubbedSshnpdChannel.sharePublicKeyIfRequired(identityKeyPair),
            throwsA(isA<SshnpError>()),
          );

          verifyNever(notifyInvocation);
        },
      ); // test sharePublicKeyIfRequired - malformed public key contents
    }); // group sharePublicKeyIfRequired

    group('Username resolution', () {
      test('resolveRemoteUsername - params.remoteUsername override', () async {
        when(() => mockParams.remoteUsername).thenReturn('myRemoteUsername');
        Future<String?> remoteUsername = stubbedSshnpdChannel
            .resolveRemoteUsername();
        await expectLater(remoteUsername, completes);
        expect(await remoteUsername, 'myRemoteUsername');
      }); // test resolveRemoteUsername

      // -u is the escape hatch the "not a plain login name" error points at,
      // so it must be passed through as-is, without the plain-name check and
      // without consulting the device's shared username record.
      for (final username in ['John Smith', 'CORP\\alice']) {
        test(
            'resolveRemoteUsername - params.remoteUsername ${jsonEncode(username)}'
            ' is not a plain login name, but is used as given', () async {
          when(() => mockParams.remoteUsername).thenReturn(username);
          when(() => mockParams.clientAtSign).thenReturn('@client');
          when(() => mockParams.sshnpdAtSign).thenReturn('@sshnpd');
          when(() => mockAtClient.get(any<AtKey>()))
              .thenAnswer((i) async => AtValue()..value = 'mySharedUsername');

          expect(await stubbedSshnpdChannel.resolveRemoteUsername(), username);
          verifyNever(() => mockAtClient.get(any<AtKey>()));
        });
      }

      test('resolveRemoteUsername - params.remoteUsername null', () async {
        when(() => mockParams.remoteUsername).thenReturn(null);
        when(() => mockParams.clientAtSign).thenReturn('@client');
        when(() => mockParams.sshnpdAtSign).thenReturn('@sshnpd');

        when(
          () => mockAtClient.get(
            any<AtKey>(
              that: predicate((AtKey key) => key.key.startsWith('username.')),
            ),
          ),
        ).thenAnswer((i) async => AtValue()..value = 'mySharedUsername');

        Future<String?> remoteUsername = stubbedSshnpdChannel
            .resolveRemoteUsername();
        await expectLater(remoteUsername, completes);
        expect(await remoteUsername, 'mySharedUsername');
      }); // test resolveRemoteUsername

      group("Given the device's username record", () {
        void whenReadingIt(Future<AtValue> Function() read) {
          when(() => mockParams.remoteUsername).thenReturn(null);
          when(() => mockParams.clientAtSign).thenReturn('@client');
          when(() => mockParams.sshnpdAtSign).thenReturn('@sshnpd');
          when(
            () => mockAtClient.get(
              any<AtKey>(
                that: predicate(
                  (AtKey key) => key.key.startsWith('username.'),
                ),
              ),
            ),
          ).thenAnswer((i) => read());
        }

        test(
            'when it does not exist, then sshnp says the device is hidden or'
            ' does not exist, with the -u hint', () async {
          whenReadingIt(() async => throw AtKeyNotFoundException('none'));
          await expectLater(
            stubbedSshnpdChannel.resolveRemoteUsername(),
            throwsA(
              isA<SshnpError>()
                  .having(
                    (e) => e.toString(),
                    'message',
                    allOf(
                      contains("Device is hidden or doesn't exist"),
                      contains('none'),
                      contains('-u'),
                    ),
                  )
                  .having(
                    (e) => e.error,
                    'error',
                    isA<AtKeyNotFoundException>(),
                  )
                  .having((e) => e.stackTrace, 'stackTrace', isNotNull),
            ),
          );
        });

        test(
            'when reading it fails for another reason, then sshnp says it could'
            " not read the record, with at_client's reason and the -u hint",
            () async {
          whenReadingIt(
            () async => throw AtClientException.message('server unreachable'),
          );
          await expectLater(
            stubbedSshnpdChannel.resolveRemoteUsername(),
            throwsA(
              isA<SshnpError>().having(
                (e) => e.toString(),
                'message',
                allOf(
                  contains(
                    "Could not read the device's username record:"
                    ' server unreachable\n',
                  ),
                  contains('-u'),
                  isNot(contains('hidden or')),
                ),
              ).having((e) => e.error, 'error', isA<AtClientException>())
                  .having((e) => e.stackTrace, 'stackTrace', isNotNull),
            ),
          );
        });

        test(
            "when reading it fails with an error that is not at_client's, then"
            " sshnp says it could not read the record, naming the error's type,"
            ' with the -u hint', () async {
          whenReadingIt(
            () async => throw const FormatException('bad', 'the source text'),
          );
          await expectLater(
            stubbedSshnpdChannel.resolveRemoteUsername(),
            throwsA(
              isA<SshnpError>().having(
                (e) => e.toString(),
                'message',
                allOf(
                  contains(
                    "Could not read the device's username record:"
                    ' FormatException\n',
                  ),
                  contains('-u'),
                  isNot(contains('the source text')),
                ),
              ).having((e) => e.error, 'error', isA<FormatException>()),
            ),
          );
        });
      });

      group("Given the device's shared username record", () {
        void whenShared(Object? username) {
          when(() => mockParams.remoteUsername).thenReturn(null);
          when(() => mockParams.clientAtSign).thenReturn('@client');
          when(() => mockParams.sshnpdAtSign).thenReturn('@sshnpd');
          when(
            () => mockAtClient.get(
              any<AtKey>(
                that: predicate(
                  (AtKey key) => key.key.startsWith('username.'),
                ),
              ),
            ),
          ).thenAnswer((i) async => AtValue()..value = username);
        }

        for (final username in [
          '-x',
          'a b',
          'a;b',
          'a\$b',
          'a\\b',
          'a\nb',
          'a\u200bb',
          'a' * 65,
        ]) {
          test(
              'when it is ${jsonEncode(username)}, which is not a plain login'
              ' name, then resolveRemoteUsername refuses it and points at -u',
              () async {
            whenShared(username);
            await expectLater(
              stubbedSshnpdChannel.resolveRemoteUsername(),
              throwsA(
                isA<SshnpError>().having(
                  (e) => e.toString(),
                  'message',
                  contains('-u'),
                ),
              ),
            );
          });
        }

        test(
            'when it is not a string, then resolveRemoteUsername refuses it and'
            ' points at -u', () async {
          whenShared(42);
          await expectLater(
            stubbedSshnpdChannel.resolveRemoteUsername(),
            throwsA(
              isA<SshnpError>().having(
                (e) => e.toString(),
                'message',
                contains('-u'),
              ),
            ),
          );
        });

        // at_client answers a bare AtValue() (value null) when the server
        // returns data:null or empty; sshnp then falls back to the default
        // login name, so this must not be refused as "not a plain login name".
        test(
            'when it has no value, then resolveRemoteUsername returns null',
            () async {
          whenShared(null);
          expect(await stubbedSshnpdChannel.resolveRemoteUsername(), isNull);
        });

        for (final username in [
          'alice',
          'a.b_c-d',
          '_svc',
          'alice@corp.example',
          'jos\u00e9',
          'a' * 64,
          // digits (\p{N}), including a leading one
          'ec2-user',
          'user1',
          'pi4',
          '1user',
          // a combining mark (\p{M}): "jose" + U+0301 COMBINING ACUTE ACCENT
          'jose\u0301',
        ]) {
          test(
              'when it is the plain login name ${jsonEncode(username)}, then'
              ' resolveRemoteUsername returns it', () async {
            whenShared(username);
            expect(await stubbedSshnpdChannel.resolveRemoteUsername(), username);
          });
        }
      });

      test('resolveTunnelUsername - params.tunnelUsername override', () async {
        when(() => mockParams.tunnelUsername).thenReturn('myTunnelUsername');
        Future<String?> tunnelUsername = stubbedSshnpdChannel
            .resolveTunnelUsername(remoteUsername: null);

        await expectLater(tunnelUsername, completes);
        expect(await tunnelUsername, 'myTunnelUsername');
      }); // test resolveTunnelUsername - params.tunnelUsername override

      test(
        'resolveTunnelUsername - params.tunnelUsername override, remoteUsername string',
        () async {
          when(() => mockParams.tunnelUsername).thenReturn('myTunnelUsername2');
          Future<String?> tunnelUsername = stubbedSshnpdChannel
              .resolveTunnelUsername(remoteUsername: 'remoteUsername');

          await expectLater(tunnelUsername, completes);
          expect(await tunnelUsername, 'myTunnelUsername2');
        },
      ); // test resolveTunnelUsername - params.tunnelUsername override, remoteUsername string

      test('resolveTunnelUsername - params.tunnelUsername null', () async {
        when(() => mockParams.tunnelUsername).thenReturn(null);
        Future<String?> tunnelUsername = stubbedSshnpdChannel
            .resolveTunnelUsername(remoteUsername: 'fallbackUsername');

        await expectLater(tunnelUsername, completes);
        expect(await tunnelUsername, 'fallbackUsername');
      }); // test resolveTunnelUsername - params.tunnelUsername null

      test('resolveTunnelUsername - both usernames null', () async {
        when(() => mockParams.tunnelUsername).thenReturn(null);
        Future<String?> tunnelUsername = stubbedSshnpdChannel
            .resolveTunnelUsername(remoteUsername: null);

        await expectLater(tunnelUsername, completes);
        expect(await tunnelUsername, null);
      }); // resolveTunnelUsername - both usernames null
    }); // group Username resolution

    group('Device List', () {
      // TODO
    }); // group Device List
    test('getAtKeysRemote', () async {
      final remoteSecondary = MockRemoteSecondary();
      registerFallbackValue(ScanVerbBuilder());

      final sharedWith = 'mySharedWith';
      final sharedBy = 'mySharedBy';
      final regex = 'myRegex';
      final showHiddenKeys = true;

      when(() => mockAtClient.getRemoteSecondary()).thenReturn(remoteSecondary);
      when(
        () => remoteSecondary.executeVerb(
          any<VerbBuilder>(
            that: allOf(
              isA<ScanVerbBuilder>(),
              predicate(
                (ScanVerbBuilder builder) =>
                    builder.sharedWith == sharedWith &&
                    builder.sharedBy == sharedBy &&
                    builder.regex == regex &&
                    builder.showHiddenKeys == showHiddenKeys,
              ),
            ),
          ),
        ),
      ).thenAnswer((_) async => 'data:["phone.wavi@alice"]');

      verifyNever(() => mockAtClient.getRemoteSecondary());
      verifyNever(() => remoteSecondary.executeVerb(any()));

      Future<List<AtKey>> result = stubbedSshnpdChannel.getAtKeysRemote(
        sharedWith: sharedWith,
        sharedBy: sharedBy,
        regex: regex,
        showHiddenKeys: showHiddenKeys,
      );

      verifyInOrder([
        () => mockAtClient.getRemoteSecondary(),
        () => remoteSecondary.executeVerb(
          any<VerbBuilder>(
            that: allOf(
              isA<ScanVerbBuilder>(),
              predicate(
                (ScanVerbBuilder builder) =>
                    builder.sharedWith == sharedWith &&
                    builder.sharedBy == sharedBy &&
                    builder.regex == regex &&
                    builder.showHiddenKeys == showHiddenKeys,
              ),
            ),
          ),
        ),
      ]);

      await expectLater(result, completes);
      expect(
        await result,
        allOf(
          isA<List<AtKey>>(),
          hasLength(1),
          predicate(
            (List<AtKey> list) =>
                list.single.key == 'phone' &&
                list.single.namespace == 'wavi' &&
                list.single.sharedBy == '@alice',
          ),
        ),
      );

      verifyNever(() => mockAtClient.getRemoteSecondary());
      verifyNever(() => remoteSecondary.executeVerb(any()));

      expect(mockAtClient.getRemoteSecondary(), isA<RemoteSecondary>());
    }); // test getAtKeysRemote
  }); // group SshnpdChannel
}

/// The warnings logged by every logger made while this is the default handler.
class _Warnings implements LoggingHandler {
  final List<String> messages = [];

  @override
  void call(LogRecord record) {
    if (record.level == Level.WARNING) messages.add(record.message);
  }
}
