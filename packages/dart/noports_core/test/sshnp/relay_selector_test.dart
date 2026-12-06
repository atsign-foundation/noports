import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/noports_exception.dart';
import 'package:noports_core/src/common/relay_selector.dart';
import 'package:noports_core/src/sshnp/models/sshnp_result.dart'
    show SshnpError;
import 'package:noports_core/srvd.dart';
import 'package:test/test.dart';

import '../common/own_grants_stub.dart';
import 'sshnp_mocks.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

AtNotification _discoverResponse(
  String fromRv,
  String toClient,
  Map<String, dynamic> ipInfo,
) => AtNotification(
  fromRv,
  'discover_response.${Srvd.namespace}$fromRv',
  fromRv,
  toClient,
  DateTime.now().millisecondsSinceEpoch,
  'update',
  false,
  value: jsonEncode(ipInfo),
  operation: 'update',
);

AtNotification _latencyResponse(
  String fromDaemon,
  String toClient,
  String device,
  Map<String, int> latencies,
) => AtNotification(
  fromDaemon,
  'relay_latency_response.$device.${DefaultArgs.namespace}',
  fromDaemon,
  toClient,
  DateTime.now().millisecondsSinceEpoch,
  'update',
  false,
  value: jsonEncode(latencies),
  operation: 'update',
);

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('RelaySelector', () {
    late MockAtClient mockAtClient;
    late MockNotificationService mockNotificationService;
    late StreamController<AtNotification> streamCtrl;
    late RelaySelector rs;

    /// What the selectors did, in order: `measure` for each latency
    /// measurement, `notify` for each notification sent, and `grants` for
    /// each read of the client's enrollment record.
    late List<String> events;

    const clientAtSign = '@client';
    const sshnpdAtSign = '@daemon';
    const device = 'mydevice';
    const rootDomain = 'root.atsign.org';

    setUpAll(() {
      registerFallbackValue(AtKey());
      registerFallbackValue(const Duration(seconds: 10));
      registerFallbackValue(AtNotification.empty());
      registerFallbackValue(NotificationParams.forUpdate(AtKey()));
    });

    /// A selector sharing this group's mocks, whose latency measurement
    /// gives each relay 1 ms and records itself in [events].
    RelaySelector selector() => RelaySelector(
          atClient: mockAtClient,
          clientAtSign: clientAtSign,
          sshnpdAtSign: sshnpdAtSign,
          device: device,
          rootDomain: rootDomain,
          latencyMeasurer: (ipMap) async {
            events.add('measure');
            return {for (final relay in ipMap.keys) relay: 1};
          },
        );

    setUp(() {
      mockAtClient = MockAtClient();
      when(
        () => mockAtClient.getPreferences(),
      ).thenReturn(AtClientPreference());
      mockNotificationService = MockNotificationService();

      when(() => mockAtClient.getCurrentAtSign()).thenReturn(clientAtSign);
      when(
        () => mockAtClient.notificationService,
      ).thenReturn(mockNotificationService);

      streamCtrl = StreamController.broadcast();

      when(
        () => mockNotificationService.subscribe(
          regex: any(named: 'regex'),
          shouldDecrypt: any(named: 'shouldDecrypt'),
        ),
      ).thenAnswer((_) => streamCtrl.stream);

      // Default notify stub — does nothing; overridden per test as needed.
      when(
        () => mockNotificationService.notify(
          any(),
          checkForFinalDeliveryStatus: any(
            named: 'checkForFinalDeliveryStatus',
          ),
          waitForFinalDeliveryStatus: any(named: 'waitForFinalDeliveryStatus'),
          onSuccess: any(named: 'onSuccess'),
          onError: any(named: 'onError'),
        ),
      ).thenAnswer((_) async => NotificationResult());

      events = [];
      rs = selector();
    });

    tearDown(() => streamCtrl.close());

    // -----------------------------------------------------------------------
    // constructor
    // -----------------------------------------------------------------------
    group('constructor', () {
      test('builds rvServerListUrl from plain domain', () {
        expect(
          rs.rvServerListUrl,
          'https://atsign-foundation.github.io/noports/root.atsign.org/standard_relays.json',
        );
      });

      test('strips proxy: prefix from rootDomain', () {
        final withProxy = RelaySelector(
          atClient: mockAtClient,
          clientAtSign: clientAtSign,
          sshnpdAtSign: sshnpdAtSign,
          device: device,
          rootDomain: 'proxy:proxy0001.atsign.org',
        );
        expect(
          withProxy.rvServerListUrl,
          'https://atsign-foundation.github.io/noports/proxy0001.atsign.org/standard_relays.json',
        );
      });
    });

    // -----------------------------------------------------------------------
    // requestRelayIpAddress
    // -----------------------------------------------------------------------
    group('requestRelayIpAddress', () {
      const rv = '@rv_am';

      test('returns IP info from discover response', () async {
        final expected = {'ipaddr': '1.2.3.4', 'port': 443};
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          streamCtrl.add(_discoverResponse(rv, clientAtSign, expected));
          return NotificationResult();
        });

        final result = await rs.requestRelayIpAddress(rv.toAtsign());
        expect(result, expected);
      });

      void answerDiscoverWith(Map<String, dynamic> answer) {
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          events.add('notify');
          streamCtrl.add(_discoverResponse(rv, clientAtSign, answer));
          return NotificationResult();
        });
      }

      /// Has [selector] choose among [rv] alone, as [answerDiscoverWith]
      /// made it answer, waiting for no device latency report.
      Future<void> choose(RelaySelector selector) async => expect(
            await selector.selectBestRelay(
              rvAtSigns: [rv.toAtsign()],
              deviceLatencyTimeout: Duration.zero,
            ),
            rv,
          );

      test('asks the relay for the namespaces it serves', () async {
        answerDiscoverWith({'ipaddr': '1.2.3.4', 'port': null});

        await rs.requestRelayIpAddress(rv.toAtsign());

        final sent = verify(
          () => mockNotificationService.notify(
            captureAny(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).captured.single as NotificationParams;
        expect(jsonDecode(sent.value!), {
          'items': ['ipaddr', 'port', 'namespaces'],
        });
      });

      test(
        'a relay that lists relays.sshnp is used in relays.sshnp, and its'
        ' list is not passed on with its address',
        () async {
          answerDiscoverWith({
            'ipaddr': '1.2.3.4',
            'port': null,
            'namespaces': ['sshrvd', 'relays.sshnp'],
          });

          final result = await rs.requestRelayIpAddress(rv.toAtsign());
          expect(result, {'ipaddr': '1.2.3.4', 'port': null});

          await choose(rs);
          expect(rs.namespaceFor(rv), 'relays.sshnp');
        },
      );

      test('the namespaces a relay lists are compared folded', () async {
        answerDiscoverWith({
          'ipaddr': '1.2.3.4',
          'port': null,
          'namespaces': ['SSHRVD', 'Relays.Sshnp'],
        });

        await choose(rs);

        expect(rs.namespaceFor(rv), 'relays.sshnp');
      });

      test('entries a relay lists that are not strings are passed over',
          () async {
        answerDiscoverWith({
          'ipaddr': '1.2.3.4',
          'port': null,
          'namespaces': [1, null, 'relays.sshnp'],
        });

        await choose(rs);

        expect(rs.namespaceFor(rv), 'relays.sshnp');
      });

      test('a relay that does not list relays.sshnp is used in sshrvd',
          () async {
        for (final answer in [
          {'ipaddr': '1.2.3.4', 'port': null},
          {
            'ipaddr': '1.2.3.4',
            'port': null,
            'namespaces': ['sshrvd'],
          },
        ]) {
          answerDiscoverWith(answer);
          await choose(rs);
          expect(rs.namespaceFor(rv), 'sshrvd', reason: '$answer');
        }
      });

      test('a relay this selector never asked is used in sshrvd', () async {
        answerDiscoverWith({
          'ipaddr': '1.2.3.4',
          'port': null,
          'namespaces': ['sshrvd', 'relays.sshnp'],
        });
        await choose(rs);

        expect(rs.namespaceFor('@rv_other'), 'sshrvd');
      });

      test('namespaceFor before selectBestRelay has run is refused', () {
        expect(
          () => rs.namespaceFor(rv),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'namespaceFor needs selectBestRelay to have run',
            ),
          ),
        );
      });

      group(
          '20 A client choosing among several relays uses relays.sshnp only'
          ' when the chosen relay lists it', () {
        void listsRelaysSshnp(bool lists) => answerDiscoverWith({
              'ipaddr': '1.2.3.4',
              'port': null,
              'namespaces': ['sshrvd', if (lists) 'relays.sshnp'],
            });

        /// Makes the client an enrollment holding [grants], recording each
        /// read of its record in [events].
        void enrolledWith(Map<String, dynamic> grants) =>
            stubOwnGrantsRead(mockAtClient, () async {
              events.add('grants');
              return Enrollment()..namespace = grants;
            });

        test(
            'a caller on its primary keys uses relays.sshnp without reading'
            ' them', () async {
          listsRelaysSshnp(true);
          await choose(rs);

          expect(rs.namespaceFor(rv), 'relays.sshnp');
          verifyNever(() => mockAtClient.getLocalSecondary());
        });

        test(
            'grants covering its relay messages in relays.sshnp give'
            ' relays.sshnp', () async {
          listsRelaysSshnp(true);
          for (final grants in [
            {'sshnp': 'rw', 'sshrvd': 'rw'},
            {'*': 'rw'},
            {'relays.sshnp': 'rw', '$device.sshnp': 'rw'},
          ]) {
            enrolledWith(grants);
            final selecting = selector();
            await choose(selecting);
            expect(selecting.namespaceFor(rv), 'relays.sshnp',
                reason: '$grants');
          }
        });

        test('grants not covering them give sshrvd', () async {
          listsRelaysSshnp(true);
          for (final grants in [
            {'$device.sshnp': 'rw', 'sshrvd': 'rw'},
            {'sshnp': 'r', 'sshrvd': 'rw'},
            {
              'request_ports.relays.sshnp': 'rw',
              'auth_modes.relays.sshnp': 'rw',
              'sshrvd': 'rw',
            },
            {'auth_modes.relays.sshnp': 'rw', 'relays.sshnp': 'r'},
            {'request_ports.relays.sshnp': 'rw', 'relays.sshnp': 'r'},
          ]) {
            enrolledWith(grants);
            final selecting = selector();
            await choose(selecting);
            expect(selecting.namespaceFor(rv), 'sshrvd', reason: '$grants');
          }
        });

        test('a relay that does not list relays.sshnp gives sshrvd, whatever'
            ' its grants', () async {
          listsRelaysSshnp(false);
          enrolledWith({'sshnp': 'rw', 'sshrvd': 'rw'});
          await choose(rs);

          expect(rs.namespaceFor(rv), 'sshrvd');
        });

        test('it learns its grants once, before it measures any relay',
            () async {
          listsRelaysSshnp(true);
          enrolledWith({'sshnp': 'rw', 'sshrvd': 'rw'});

          await choose(rs);
          for (var i = 0; i < 3; i++) {
            expect(rs.namespaceFor(rv), 'relays.sshnp');
          }
          await choose(rs);

          expect(
            events.first,
            'grants',
            reason: 'the grants are learnt before any relay is asked or'
                ' measured',
          );
          expect(
            events.where((e) => e == 'grants'),
            hasLength(1),
            reason: 'they are learnt once',
          );
          expect(events, contains('measure'));
        });

        test('a selector whose selectBestRelay never runs reads nothing', () {
          selector();
          verifyNever(() => mockAtClient.getLocalSecondary());
          verifyNever(() => mockAtClient.enrollmentId);
        });

        /// Each way the client's request for its grants fails, with the
        /// cause it names after "Could not learn this client's grants: ".
        final failures = <String, (Future<Enrollment?> Function(), String)>{
          'no answer': (
            () => Completer<Enrollment?>().future,
            'its atServer gave no answer in 10 seconds',
          ),
          'an error': (
            () async => throw AtClientException.message('the atServer refused'),
            'the atServer refused',
          ),
          'a record with no namespaces': (
            () async => Enrollment(),
            'Cannot read the grants of enrollment e1: its record holds no'
                ' namespaces',
          ),
          'an access that is not text': (
            () async => Enrollment()..namespace = {'sshrvd': 5},
            'Cannot read the grants of enrollment e1: its record holds an'
                ' access that is not text',
          ),
        };

        test('grants that cannot be learnt stop it before it measures any'
            ' relay, and it says why', () {
          listsRelaysSshnp(true);
          for (final MapEntry(key: way, value: (read, cause))
              in failures.entries) {
            events.clear();
            fakeAsync((async) {
              stubOwnGrantsRead(mockAtClient, () {
                events.add('grants');
                return read();
              });
              final selecting = selector();
              Object? failure;
              selecting.selectBestRelay(
                rvAtSigns: [rv.toAtsign(), '@rv_eu'.toAtsign()],
              ).then((_) {}, onError: (Object e) {
                failure = e;
              });
              async.flushMicrotasks();
              if (way == 'no answer') {
                expect(failure, isNull, reason: 'it waits 10 seconds');
                async.elapse(const Duration(seconds: 10));
              }

              expect(
                failure,
                isA<SshnpException>().having(
                  (e) => '$e',
                  'message',
                  "Could not learn this client's grants: $cause",
                ),
                reason: '$way: it stops, and says why',
              );
              expect(
                events,
                ['grants'],
                reason: '$way: no relay is asked or measured',
              );
              expect(
                () => selecting.namespaceFor(rv),
                throwsStateError,
                reason: way,
              );
            });
          }
        });
      });
      test('throws TimeoutException when RV never responds', () {
        expect(
          () => rs.requestRelayIpAddress(
            rv.toAtsign(),
            timeout: const Duration(milliseconds: 50),
          ),
          throwsA(isA<TimeoutException>()),
        );
      });

      test('notification from wrong sender is ignored → timeout', () {
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          // from '@wrong', not rv → filtered by `notification.from == rvAtSign`
          streamCtrl.add(
            _discoverResponse('@wrong', clientAtSign, {
              'ipaddr': '9.9.9.9',
              'port': 443,
            }),
          );
          return NotificationResult();
        });

        expect(
          () => rs.requestRelayIpAddress(
            rv.toAtsign(),
            timeout: const Duration(milliseconds: 50),
          ),
          throwsA(isA<TimeoutException>()),
        );
      });

      test('notification with null value is ignored → timeout', () {
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          streamCtrl.add(
            AtNotification(
              rv,
              'discover_response.${Srvd.namespace}$rv',
              rv,
              clientAtSign,
              DateTime.now().millisecondsSinceEpoch,
              'update',
              false,
              value: null, // filtered by `notification.value != null`
              operation: 'update',
            ),
          );
          return NotificationResult();
        });

        expect(
          () => rs.requestRelayIpAddress(
            rv.toAtsign(),
            timeout: const Duration(milliseconds: 50),
          ),
          throwsA(isA<TimeoutException>()),
        );
      });

      for (final answer in ['["x"]', 'not json', '"text"']) {
        test('a discover answer $answer fails that relay\'s request at once',
            () async {
          when(
            () => mockNotificationService.notify(
              any(),
              checkForFinalDeliveryStatus: any(
                named: 'checkForFinalDeliveryStatus',
              ),
              waitForFinalDeliveryStatus: any(
                named: 'waitForFinalDeliveryStatus',
              ),
              onSuccess: any(named: 'onSuccess'),
              onError: any(named: 'onError'),
            ),
          ).thenAnswer((_) async {
            streamCtrl.add(
              AtNotification(
                rv,
                'discover_response.${Srvd.namespace}$rv',
                rv,
                clientAtSign,
                DateTime.now().millisecondsSinceEpoch,
                'update',
                false,
                value: answer,
                operation: 'update',
              ),
            );
            return NotificationResult();
          });

          await expectLater(
            rs.requestRelayIpAddress(
              rv.toAtsign(),
              timeout: const Duration(seconds: 5),
            ),
            throwsA(isA<FormatException>()),
          );
        });
      }
    });

    // -----------------------------------------------------------------------
    // fetchDeviceLatencies
    // -----------------------------------------------------------------------
    group('fetchDeviceLatencies', () {
      final rvServers = {
        '@rv_am': {'ipaddr': '1.2.3.4', 'port': 443},
        '@rv_eu': {'ipaddr': '1.2.3.5', 'port': 443},
      };

      test('returns latency map when device responds', () async {
        final expected = {'@rv_am': 42, '@rv_eu': 45};
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          streamCtrl.add(
            _latencyResponse(sshnpdAtSign, clientAtSign, device, expected),
          );
          return NotificationResult();
        });

        final result = await rs.fetchDeviceLatencies(rvServers);
        expect(result, expected);
      });

      test(
          '14. Without the flag, a v6 client stops at once on a v5 daemon and'
          ' says how to reach it: its relay latency ask', () async {
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer(
          (_) async => NotificationResult()
            ..atClientException = NamespaceKeyUnavailableException(
              sshnpdAtSign,
              '$device.sshnp',
            ),
        );

        await expectLater(
          rs
              .fetchDeviceLatencies(
                rvServers,
                timeout: const Duration(minutes: 1),
              )
              .timeout(const Duration(seconds: 5)),
          throwsA(
            isA<SshnpError>().having(
              (e) => '$e',
              'says',
              'Device "$device" on $sshnpdAtSign has no post-quantum key, so'
                  ' nothing was sent to it; --allow-legacy-encryption allows'
                  ' the session, sending with the encryption earlier releases'
                  ' use',
            ),
          ),
          reason: 'it does not wait for an answer',
        );
      });

      test('throws TimeoutException when device never responds', () {
        expect(
          () => rs.fetchDeviceLatencies(
            rvServers,
            timeout: const Duration(milliseconds: 50),
          ),
          throwsA(isA<TimeoutException>()),
        );
      });

      test('notification from wrong sender is ignored → timeout', () {
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          // from '@wrong', not sshnpdAtSign → filtered
          streamCtrl.add(
            _latencyResponse('@wrong', clientAtSign, device, {'@rv_am': 10}),
          );
          return NotificationResult();
        });

        expect(
          () => rs.fetchDeviceLatencies(
            rvServers,
            timeout: const Duration(milliseconds: 50),
          ),
          throwsA(isA<TimeoutException>()),
        );
      });

      test('malformed JSON response throws FormatException', () async {
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          streamCtrl.add(
            AtNotification(
              sshnpdAtSign,
              'relay_latency_response.$device.${DefaultArgs.namespace}',
              sshnpdAtSign,
              clientAtSign,
              DateTime.now().millisecondsSinceEpoch,
              'update',
              false,
              value: 'not-valid-json{{{',
              operation: 'update',
            ),
          );
          return NotificationResult();
        });

        expect(
          () => rs.fetchDeviceLatencies(rvServers),
          throwsA(isA<FormatException>()),
        );
      });

      test(
        'subscription is cancelled after timeout — late response is inert',
        () async {
          await expectLater(
            rs.fetchDeviceLatencies(
              rvServers,
              timeout: const Duration(milliseconds: 50),
            ),
            throwsA(isA<TimeoutException>()),
          );

          // onTimeout cancels the subscription; the broadcast controller must
          // have no listeners left, and a late response must go nowhere.
          expect(streamCtrl.hasListener, isFalse);
          streamCtrl.add(
            _latencyResponse(sshnpdAtSign, clientAtSign, device, {
              '@rv_am': 99,
            }),
          );
        },
      );

      test(
        'second notification after completer completed does not throw',
        () async {
          final expected = {'@rv_am': 42};
          when(
            () => mockNotificationService.notify(
              any(),
              checkForFinalDeliveryStatus: any(
                named: 'checkForFinalDeliveryStatus',
              ),
              waitForFinalDeliveryStatus: any(
                named: 'waitForFinalDeliveryStatus',
              ),
              onSuccess: any(named: 'onSuccess'),
              onError: any(named: 'onError'),
            ),
          ).thenAnswer((_) async {
            streamCtrl.add(
              _latencyResponse(sshnpdAtSign, clientAtSign, device, expected),
            );
            return NotificationResult();
          });

          final result = await rs.fetchDeviceLatencies({
            '@rv_am': {'ipaddr': '1.2.3.4', 'port': 443},
          });
          expect(result, expected);

          // subscription was already cancelled; second emission must not crash
          streamCtrl.add(
            _latencyResponse(sshnpdAtSign, clientAtSign, device, {
              '@rv_am': 99,
            }),
          );
        },
      );
    });

    // -----------------------------------------------------------------------
    // selectBestRelay
    // -----------------------------------------------------------------------
    group('selectBestRelay', () {
      const rv1 = '@rv_am';
      const rv2 = '@rv_eu';

      /// Builds a [RelaySelector] sharing this group's mocks, with
      /// [latencyMeasurer] injected via the constructor instead of mutated
      /// post-construction.
      RelaySelector rsWithLatency(
        Future<Map<String, int>> Function(Map<String, dynamic>) latencyMeasurer,
      ) {
        return RelaySelector(
          atClient: mockAtClient,
          clientAtSign: clientAtSign,
          sshnpdAtSign: sshnpdAtSign,
          device: device,
          rootDomain: rootDomain,
          latencyMeasurer: latencyMeasurer,
        );
      }

      /// Emit discover responses for all [ipMap] entries on each notify call
      /// up to [rvCount] (the number of RVs passed as `rvAtSigns` to
      /// `selectBestRelay` — NOT `ipMap.length`, since a caller may query
      /// more RVs than resolve an IP), then emit the device latency
      /// response. Emitting all discover responses every time is safe: the
      /// isCompleted guard in requestRelayIpAddress silently drops
      /// duplicates.
      void setupNotify({
        required Map<String, Map<String, dynamic>> ipMap,
        Map<String, int>? deviceLatencies,
        required int rvCount,
        Set<String> skipDiscoverFor = const {},
        // Overrides the device-latency phase entirely, e.g. to emit a
        // malformed response. When both this and [deviceLatencies] are
        // null, the device phase emits nothing (simulates a pre-5.15
        // daemon that never responds).
        void Function()? onDevicePhase,
      }) {
        int callCount = 0;
        when(
          () => mockNotificationService.notify(
            any(),
            checkForFinalDeliveryStatus: any(
              named: 'checkForFinalDeliveryStatus',
            ),
            waitForFinalDeliveryStatus: any(
              named: 'waitForFinalDeliveryStatus',
            ),
            onSuccess: any(named: 'onSuccess'),
            onError: any(named: 'onError'),
          ),
        ).thenAnswer((_) async {
          callCount++;
          if (callCount <= rvCount) {
            for (final e in ipMap.entries) {
              if (!skipDiscoverFor.contains(e.key)) {
                streamCtrl.add(_discoverResponse(e.key, clientAtSign, e.value));
              }
            }
          } else if (onDevicePhase != null) {
            onDevicePhase();
          } else if (deviceLatencies != null) {
            streamCtrl.add(
              _latencyResponse(
                sshnpdAtSign,
                clientAtSign,
                device,
                deviceLatencies,
              ),
            );
          }
          return NotificationResult();
        });
      }

      test('selects RV with lowest combined average latency', () async {
        setupNotify(
          ipMap: {
            rv1: {'ipaddr': '1.2.3.4', 'port': 443},
            rv2: {'ipaddr': '1.2.3.5', 'port': 443},
          },
          deviceLatencies: {rv1: 10, rv2: 100},
          rvCount: 2,
        );
        // rv1 avg=15, rv2 avg=95
        final rs = rsWithLatency((_) async => {rv1: 20, rv2: 90});

        final result = await rs.selectBestRelay(
          rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
        );
        expect(result, rv1);
      });

      test('throws StateError when no RV IPs resolve', () {
        // notify does nothing → no discover_response arrives → all timeout
        expect(
          () => rs.selectBestRelay(
            rvAtSigns: [rv1.toAtsign()],
            relayIpDiscoveryTimeout: const Duration(milliseconds: 50),
          ),
          throwsA(isA<StateError>()),
        );
      });

      test(
        'partial IP resolution — selects best from resolved RVs only',
        () async {
          // rv1 has no discover response; rv2 responds normally
          setupNotify(
            ipMap: {
              rv1: {'ipaddr': '1.2.3.4', 'port': 443},
              rv2: {'ipaddr': '1.2.3.5', 'port': 443},
            },
            deviceLatencies: {rv2: 30},
            rvCount: 2,
            skipDiscoverFor: {rv1},
          );
          final rs = rsWithLatency((_) async => {rv2: 40});

          final result = await rs.selectBestRelay(
            rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
            relayIpDiscoveryTimeout: const Duration(milliseconds: 50),
          );
          expect(result, rv2);
        },
      );

      test('throws StateError when all client latencies are -1', () {
        setupNotify(
          ipMap: {
            rv1: {'ipaddr': '1.2.3.4', 'port': 443},
            rv2: {'ipaddr': '1.2.3.5', 'port': 443},
          },
          deviceLatencies: {rv1: 10, rv2: 20},
          rvCount: 2,
        );
        final rs = rsWithLatency((_) async => {rv1: -1, rv2: -1});

        expect(
          () => rs.selectBestRelay(rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()]),
          throwsA(isA<StateError>()),
        );
      });

      test('single resolved RV is returned', () async {
        setupNotify(
          ipMap: {
            rv1: {'ipaddr': '1.2.3.4', 'port': 443},
          },
          deviceLatencies: {rv1: 15},
          rvCount: 1,
        );
        final rs = rsWithLatency((_) async => {rv1: 10});

        final result = await rs.selectBestRelay(rvAtSigns: [rv1.toAtsign()]);
        expect(result, rv1);
      });

      test('latency tie — first-inserted RV wins deterministically', () async {
        setupNotify(
          ipMap: {
            rv1: {'ipaddr': '1.2.3.4', 'port': 443},
            rv2: {'ipaddr': '1.2.3.5', 'port': 443},
          },
          deviceLatencies: {rv1: 10, rv2: 10},
          rvCount: 2,
        );
        final rs = rsWithLatency((_) async => {rv1: 10, rv2: 10});

        final result = await rs.selectBestRelay(
          rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
        );
        // lowestAverageLatency uses strict `<` while iterating
        // daemonLatencies.keys in insertion order, so on a tie the
        // first-inserted key (rv1) always wins.
        expect(result, rv1);
      });

      // ---------------------------------------------------------------------
      // device-latency fallback (issue #2752)
      // ---------------------------------------------------------------------
      group('device-latency fallback', () {
        test(
          'device never responds within timeout → falls back to client-only latency',
          () async {
            setupNotify(
              ipMap: {
                rv1: {'ipaddr': '1.2.3.4', 'port': 443},
                rv2: {'ipaddr': '1.2.3.5', 'port': 443},
              },
              rvCount: 2,
              // no deviceLatencies, no onDevicePhase → device phase is silent,
              // simulating a pre-5.15 daemon that never responds.
            );
            final rs = rsWithLatency((_) async => {rv1: 5, rv2: 50});

            final result = await rs.selectBestRelay(
              rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
              deviceLatencyTimeout: const Duration(milliseconds: 100),
            );
            expect(result, rv1);
          },
        );

        test(
          'device responds with malformed data → falls back to client-only latency',
          () async {
            setupNotify(
              ipMap: {
                rv1: {'ipaddr': '1.2.3.4', 'port': 443},
                rv2: {'ipaddr': '1.2.3.5', 'port': 443},
              },
              rvCount: 2,
              onDevicePhase: () {
                streamCtrl.add(
                  AtNotification(
                    sshnpdAtSign,
                    'relay_latency_response.$device.${DefaultArgs.namespace}',
                    sshnpdAtSign,
                    clientAtSign,
                    DateTime.now().millisecondsSinceEpoch,
                    'update',
                    false,
                    value: 'not-valid-json{{{',
                    operation: 'update',
                  ),
                );
              },
            );
            final rs = rsWithLatency((_) async => {rv1: 50, rv2: 5});

            final result = await rs.selectBestRelay(
              rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
              deviceLatencyTimeout: const Duration(milliseconds: 200),
            );
            expect(result, rv2);
          },
        );

        test('fallback with all client latencies -1 → StateError', () {
          setupNotify(
            ipMap: {
              rv1: {'ipaddr': '1.2.3.4', 'port': 443},
              rv2: {'ipaddr': '1.2.3.5', 'port': 443},
            },
            rvCount: 2,
          );
          final rs = rsWithLatency((_) async => {rv1: -1, rv2: -1});

          expect(
            () => rs.selectBestRelay(
              rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
              deviceLatencyTimeout: const Duration(milliseconds: 100),
            ),
            throwsA(isA<StateError>()),
          );
        });

        test(
          'silent device must not surface TimeoutException (issue #2752 regression guard)',
          () async {
            setupNotify(
              ipMap: {
                rv1: {'ipaddr': '1.2.3.4', 'port': 443},
                rv2: {'ipaddr': '1.2.3.5', 'port': 443},
              },
              rvCount: 2,
            );
            final rs = rsWithLatency((_) async => {rv1: 5, rv2: 50});

            // A regression to the pre-fix behavior either throws
            // TimeoutException or hangs until the suite deadline; the
            // test-level timeout below turns a hang into a fast failure.
            await expectLater(
              rs.selectBestRelay(
                rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
                deviceLatencyTimeout: const Duration(milliseconds: 100),
              ),
              completion(rv1),
            );
          },
          timeout: const Timeout(Duration(seconds: 5)),
        );

        test(
          'device-phase notify never completes → outer timeout still triggers fallback',
          () async {
            // Guards D6: the internal timeout in fetchDeviceLatencies is only
            // armed after `await notify(...)` returns. If notify itself never
            // completes (a stalled/retrying AtClientBindings.notify), only an
            // outer .timeout() on the whole future can bound the wait.
            int callCount = 0;
            when(
              () => mockNotificationService.notify(
                any(),
                checkForFinalDeliveryStatus: any(
                  named: 'checkForFinalDeliveryStatus',
                ),
                waitForFinalDeliveryStatus: any(
                  named: 'waitForFinalDeliveryStatus',
                ),
                onSuccess: any(named: 'onSuccess'),
                onError: any(named: 'onError'),
              ),
            ).thenAnswer((_) {
              callCount++;
              if (callCount <= 2) {
                streamCtrl.add(
                  _discoverResponse(rv1, clientAtSign, {
                    'ipaddr': '1.2.3.4',
                    'port': 443,
                  }),
                );
                streamCtrl.add(
                  _discoverResponse(rv2, clientAtSign, {
                    'ipaddr': '1.2.3.5',
                    'port': 443,
                  }),
                );
                return Future.value(NotificationResult());
              }
              // device-phase notify: never completes.
              return Completer<NotificationResult>().future;
            });

            final rs = rsWithLatency((_) async => {rv1: 5, rv2: 50});

            final result = await rs.selectBestRelay(
              rvAtSigns: [rv1.toAtsign(), rv2.toAtsign()],
              deviceLatencyTimeout: const Duration(milliseconds: 100),
            );
            expect(result, rv1);
          },
        );
      });
    });

    // -----------------------------------------------------------------------
    // lowestAverageLatency
    // -----------------------------------------------------------------------
    group('lowestAverageLatency', () {
      test('picks correct winner', () {
        final result = rs.lowestAverageLatency(
          {'@rv_am': 10, '@rv_eu': 100},
          {'@rv_am': 20, '@rv_eu': 90},
        );
        expect(result.toString(), '@rv_am');
      });

      test('throws StateError on empty maps', () {
        expect(
          () => rs.lowestAverageLatency({}, {}),
          throwsA(isA<StateError>()),
        );
      });

      test('skips RV unreachable by device (-1 daemon)', () {
        expect(
          rs
              .lowestAverageLatency(
                {'@rv_am': -1, '@rv_eu': 80},
                {'@rv_am': 10, '@rv_eu': 90},
              )
              .toString(),
          '@rv_eu',
        );
      });

      test('skips RV unreachable by client (-1 client)', () {
        expect(
          rs
              .lowestAverageLatency(
                {'@rv_am': 10, '@rv_eu': 80},
                {'@rv_am': -1, '@rv_eu': 90},
              )
              .toString(),
          '@rv_eu',
        );
      });

      test('single valid RV is returned', () {
        expect(
          rs.lowestAverageLatency({'@rv_am': 50}, {'@rv_am': 50}).toString(),
          '@rv_am',
        );
      });

      test('all RVs have -1 → StateError', () {
        expect(
          () => rs.lowestAverageLatency(
            {'@rv_am': -1, '@rv_eu': -1},
            {'@rv_am': -1, '@rv_eu': -1},
          ),
          throwsA(isA<StateError>()),
        );
      });

      test('RV in daemon map but absent from client map is skipped', () {
        // @rv_ap has no client latency → clientLatencies['@rv_ap'] == null → -1
        expect(
          rs
              .lowestAverageLatency(
                {'@rv_ap': 5, '@rv_eu': 80},
                {'@rv_eu': 90}, // @rv_ap absent
              )
              .toString(),
          '@rv_eu',
        );
      });

      test('three-way tie returns a result without throwing', () {
        expect(
          () => rs.lowestAverageLatency(
            {'@rv_am': 10, '@rv_eu': 10, '@rv_ap': 10},
            {'@rv_am': 10, '@rv_eu': 10, '@rv_ap': 10},
          ),
          returnsNormally,
        );
      });
    });

    // -----------------------------------------------------------------------
    // lowestLatency
    // -----------------------------------------------------------------------
    group('lowestLatency', () {
      test('picks correct winner', () {
        expect(
          rs.lowestLatency({'@rv_am': 50, '@rv_eu': 10}).toString(),
          '@rv_eu',
        );
      });

      test('skips -1 entries', () {
        expect(
          rs.lowestLatency({'@rv_am': -1, '@rv_eu': 30}).toString(),
          '@rv_eu',
        );
      });

      test('all -1 → StateError', () {
        expect(
          () => rs.lowestLatency({'@rv_am': -1, '@rv_eu': -1}),
          throwsA(isA<StateError>()),
        );
      });

      test('empty map → StateError', () {
        expect(() => rs.lowestLatency({}), throwsA(isA<StateError>()));
      });

      test('single entry is returned', () {
        expect(rs.lowestLatency({'@rv_am': 42}).toString(), '@rv_am');
      });
    });
  });
}
