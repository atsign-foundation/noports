/// Catalogue: features/post_quantum/post_quantum.feature
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_auth/at_auth_io.dart' show FileAtKeysIo;
import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/srvd.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show postQuantumStartUpLimit, waitBeforeRefusing;
import 'package:test/test.dart';

import 'fake_atserver.dart';
import 'noports_harness.dart';

/// Keeps every log record it is handed.
class _Capturing implements LoggingHandler {
  _Capturing(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
}

void main() {
  const daemon = NoPortsHarness.daemonAtSign;
  const relay = NoPortsHarness.relayAtSign;
  const client = NoPortsHarness.clientAtSign;
  const policy = '@policy';
  const legacyPeer = '@legacy';
  const xWingPeer = '@xwing';
  const bothPeer = '@both';
  const device = NoPortsHarness.device;
  const long = Timeout(Duration(seconds: 90));

  NoPortsHarness newHarness() => NoPortsHarness.create(
    atSigns: {client, daemon, relay, policy, legacyPeer, xWingPeer, bothPeer},
  );

  FakeEnrollment enrollment(
    NoPortsHarness harness,
    String atSign,
    Map<String, String> grants,
  ) => harness.server[atSign].enroll(
    appName: 'noports',
    deviceName: device,
    namespaces: grants,
  );

  const wide = {'sshnp': 'rw', 'sshrvd': 'rw'};
  const narrow = {
    '$device.sshnp': 'rw',
    '$device.devices.policy.sshnp': 'rw',
    '$device.sessions.relays.sshnp': 'rw',
  };

  late Duration limit;
  late Future<void> Function(Duration) wait;
  late List<Duration> waits;
  setUp(() {
    limit = postQuantumStartUpLimit;
    wait = waitBeforeRefusing;
    waits = [];
    waitBeforeRefusing = (Duration delay) async => waits.add(delay);
  });
  tearDown(() {
    postQuantumStartUpLimit = limit;
    waitBeforeRefusing = wait;
  });

  /// The records logged from now until the test ends, at info and above.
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

  /// The KEMs a signed envelope of keys, a namespace key's advertisement or
  /// an enrollment's key package, offers.
  Set<String> kemsIn(Object? envelope) {
    final Map map = envelope is String ? jsonDecode(envelope) : envelope as Map;
    final String payload = map['payload'];
    final Map decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(payload))),
    );
    return {for (final key in decoded['keys'] as List) key['alg'] as String};
  }

  /// The KEMs [atSign]'s namespace key at [namespace] offers, or null when it
  /// publishes none there.
  Set<String>? publishedAt(
    NoPortsHarness harness,
    String atSign,
    String namespace,
  ) {
    final record = harness.server[atSign].recordAt(
      'public:__nskey.$namespace$atSign',
    );
    return record == null ? null : kemsIn(record.value);
  }

  /// The namespaces [atSign] publishes a post-quantum key at.
  Set<String> namespacesOf(NoPortsHarness harness, String atSign) => {
    for (final w in harness.server[atSign].writes)
      if (RegExp('^public:__nskey\\.(.+)$atSign\$').firstMatch(w) case final m?)
        m.group(1)!,
  };

  /// A client of [atSign] opened with the preference [options] make, from the
  /// keys of [held], its post-quantum start-up complete.
  Future<AtClient> started(
    NoPortsHarness harness,
    String atSign,
    PostQuantumOptions options, {
    FakeEnrollment? held,
    List<String> publishes = const [],
  }) async {
    final atClient = await harness.openClient(
      atSign,
      namespace: DefaultArgs.namespace,
      enrollment: held,
      postQuantum: options,
    );
    await completePostQuantumStartUp(
      atClient,
      program: 'client',
      publishes: publishes,
    );
    return atClient;
  }

  /// A peer offering only an X-Wing key, as a client left at at_client's
  /// own KEM default does.
  Future<AtClient> xWingOnly(NoPortsHarness harness) async {
    final peer = await harness.openClient(
      xWingPeer,
      namespace: DefaultArgs.namespace,
      posture: PqPosture.pqActive,
    );
    await (peer as AtClientImpl).pqBootstrap!.startupComplete;
    expect(publishedAt(harness, xWingPeer, 'sshnp'), {
      'x-wing',
    }, reason: 'the peer offers X-Wing alone');
    return peer;
  }

  /// Sends [to] a notification from [atClient] in `pump.sshnp`.
  Future<NotificationResult> send(AtClient atClient, String to) =>
      atClient.notificationService.notify(
        NotificationParams.forUpdate(
          AtKey()
            ..key = 'message'
            ..namespace = 'pump.sshnp'
            ..sharedBy = atClient.getCurrentAtSign()
            ..sharedWith = to,
          value: 'hello',
        ),
        waitForFinalDeliveryStatus: false,
        checkForFinalDeliveryStatus: false,
      );

  /// What [to]'s atServer has received of [send]'s notifications.
  List<FakeNotification> received(NoPortsHarness harness, String to) => [
    for (final n in harness.server[to].received)
      if (n.key.contains('message.pump.sshnp')) n,
  ];

  /// The crypto provider [from] sealed the content key it shares with [to]
  /// under, from the conveyance record it wrote for [to].
  String? sealedTo(NoPortsHarness harness, String from, String to) {
    final fake = harness.server[from];
    final conveyance = fake.writes.lastWhere(
      (w) => w.startsWith('$to:') && w.contains('.__ck.'),
    );
    return fake.recordAt(conveyance)!.metadata['appMetadata']['providerId'];
  }

  group('Options', () {
    test(
      '1. A program that does not allow legacy sends only post-quantum',
      () async {
        final harness = newHarness();
        final sender = await started(harness, client, PostQuantumOptions(allowLegacyEncryption: false));
        await started(harness, bothPeer, PostQuantumOptions(allowLegacyEncryption: false));

        final refused = await send(sender, legacyPeer);
        expect(
          refused.thrown,
          isA<NamespaceKeyUnavailableException>(),
          reason: 'the peer has no post-quantum key',
        );
        expect(
          received(harness, legacyPeer),
          isEmpty,
          reason: 'nothing reaches the peer with no post-quantum key',
        );

        await send(sender, bothPeer);
        expect(
          received(
            harness,
            bothPeer,
          ).single.metadata!['appMetadata']['providerId'],
          symmetricAesGcmCryptoProviderId,
          reason: 'a peer with a post-quantum key is sent to post-quantum',
        );
      },
      timeout: long,
    );

    test('2. A program that allows legacy sends legacy to a peer with no'
        ' post-quantum key', () async {
      final harness = newHarness();
      final sender = await started(
        harness,
        client,
        PostQuantumOptions(allowLegacyEncryption: true),
      );

      final sent = await send(sender, legacyPeer);
      expect(sent.thrown, isNull);
      final notification = received(harness, legacyPeer).single;
      expect(notification.isEncrypted, isTrue);
      expect(
        notification.metadata!['appMetadata']['providerId'],
        legacyCryptoProviderId,
        reason: 'it is sent with legacy encryption',
      );
    }, timeout: long);

    test('3. A program mints ML-KEM-1024 and X-Wing keys unless told'
        ' otherwise', () async {
      final harness = newHarness();
      final sender = await started(
        harness,
        client,
        PostQuantumOptions(allowLegacyEncryption: false),
        publishes: ['sshnp'],
      );

      final enrolled = harness.server[client].enrollments[sender.enrollmentId]!;
      expect(kemsIn(enrolled.metadata!['keyPackage']), {
        'ml-kem-1024',
        'x-wing',
      }, reason: 'its enrollment holds both');
      final namespaces = namespacesOf(harness, client);
      expect(namespaces, isNotEmpty);
      for (final namespace in namespaces) {
        expect(publishedAt(harness, client, namespace), {
          'ml-kem-1024',
          'x-wing',
        }, reason: 'its namespace key at $namespace holds both');
      }

      await started(harness, bothPeer, PostQuantumOptions(allowLegacyEncryption: false));
      await xWingOnly(harness);
      expect((await send(sender, bothPeer)).thrown, isNull);
      expect(
        sealedTo(harness, client, bothPeer),
        mlKemNskeyCryptoProviderId,
        reason: 'a peer with an ML-KEM-1024 key is sealed to with it',
      );
      expect((await send(sender, xWingPeer)).thrown, isNull);
      expect(
        sealedTo(harness, client, xWingPeer),
        nskeyCryptoProviderId,
        reason: 'a peer with only an X-Wing key is sealed to with that',
      );
    }, timeout: long);

    for (final flag in [false, true]) {
      test('4. A program started with "--kems ml-kem-1024" mints and seals to'
          ' ML-KEM-1024 only, ${flag ? 'allowing' : 'refusing'} legacy encryption', () async {
        final harness = newHarness();
        final sender = await started(
          harness,
          client,
          PostQuantumOptions(
            allowLegacyEncryption: flag,
            kems: PostQuantumOptions.parseKems('ml-kem-1024'),
          ),
          publishes: ['sshnp'],
        );

        final enrolled =
            harness.server[client].enrollments[sender.enrollmentId]!;
        expect(kemsIn(enrolled.metadata!['keyPackage']), {
          'ml-kem-1024',
        }, reason: 'its enrollment holds no X-Wing key');
        final namespaces = namespacesOf(harness, client);
        expect(namespaces, isNotEmpty);
        for (final namespace in namespaces) {
          expect(publishedAt(harness, client, namespace), {
            'ml-kem-1024',
          }, reason: 'its namespace key at $namespace holds no X-Wing key');
        }

        await xWingOnly(harness);
        final refused = await send(sender, xWingPeer);
        expect(
          '${refused.thrown.runtimeType}',
          'SealingSchemeMismatchException',
          reason: 'a peer offering only X-Wing is refused',
        );
        expect(
          received(harness, xWingPeer),
          isEmpty,
          reason: 'nothing is sent to it, legacy or otherwise',
        );
      }, timeout: long);
    }

    for (final flag in [false, true]) {
      test('6. A program says at start what it will send, '
          '${flag ? 'allowing' : 'refusing'} legacy encryption', () async {
        final harness = newHarness();
        final records = logsFromStart();
        await harness.startDaemon(
          permitOpen: ['*:*'],
          enrollment: enrollment(harness, daemon, narrow),
          postQuantum: PostQuantumOptions(allowLegacyEncryption: flag),
        );
        final lines = [
          for (final r in records)
            if (r.message.contains('Post-quantum posture')) r.message,
        ];
        expect(lines, [
          'Post-quantum posture pqActive;'
              ' legacy encryption ${flag ? 'allowed' : 'not allowed'}'
              ' (--[no-]allow-legacy-encryption);'
              ' KEMs ml-kem-1024,x-wing (--kems)',
        ]);
      }, timeout: long);
    }
  });

  group('Start-up', () {
    test(
      '7. A program\'s first v6 start replaces its keyfile\'s enrollment',
      () async {
        final harness = newHarness();
        final v5 = enrollment(harness, daemon, narrow);
        final keys = InMemoryAtKeysIo.holding(daemon, v5.keys);
        expect(
          (await keys.read(daemon)).authenticationAlgorithmFor(v5.id),
          isNull,
          reason: 'the v5 keyfile holds only its flat RSA keys',
        );

        final sshnpd = await harness.startDaemon(
          permitOpen: ['*:*'],
          keys: keys,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );

        final successor = harness.server[daemon].enrollments.values.singleWhere(
          (e) => e.retrofitPredecessor == v5,
        );
        expect(successor.signingAlgo, 'mldsa65');
        expect(successor.namespaces, v5.namespaces, reason: 'the same access');
        expect(
          (await keys.read(daemon)).authenticationAlgorithmFor(successor.id),
          SigningAlgoType.mldsa65,
          reason: 'the keyfile holds the new enrollment with an ML-DSA-65 key',
        );
        expect(
          sshnpd.atClient.enrollmentId,
          successor.id,
          reason: 'the program runs on that enrollment',
        );
        expect(
          harness.server.connections
              .where((c) => c.enrollment == successor)
              .expand((c) => c.commands),
          contains(startsWith('pkam:signingAlgo:mldsa65:')),
        );
      },
      timeout: long,
    );

    test(
      '8. A program\'s first v6 start records its grants in its keyfile',
      () async {
        final harness = newHarness();
        final v5 = enrollment(harness, daemon, narrow);
        expect(v5.keysRecordGrants, isFalse);
        final keys = InMemoryAtKeysIo.holding(daemon, v5.keys);

        final first = await harness.startDaemon(
          permitOpen: ['*:*'],
          keys: keys,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );
        final String id = first.atClient.enrollmentId!;
        expect(
          (await keys.read(daemon)).enrollmentInfo(id)?.namespaces,
          narrow,
          reason: 'the keyfile records the enrollment\'s grants',
        );
        bool fetches(FakeConnection c) =>
            c.commands.any((command) => command.startsWith('enroll:fetch'));
        expect(
          harness.server.connections.where(fetches),
          isNotEmpty,
          reason: 'the first start asked for its enrollment record',
        );

        await first.stop();
        await first.atClient.stop();
        final int before = harness.server.connections.length;
        final second = await harness.startDaemon(
          permitOpen: ['*:*'],
          keys: keys,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );
        expect(second.atClient.enrollmentId, id);
        expect(harness.server.connections.length, greaterThan(before));
        expect(
          harness.server.connections.skip(before).where(fetches),
          isEmpty,
          reason: 'the second start asks for no enrollment record',
        );
      },
      timeout: long,
    );

    group(
      '9. A program publishes the keys its peers seal to before it serves',
      () {
        test('9. A program publishes the keys its peers seal to before it'
            ' serves: daemon for "pump", narrow', () async {
          final harness = newHarness();
          await harness.startDaemon(
            permitOpen: ['*:*'],
            enrollment: enrollment(harness, daemon, narrow),
            postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
          );
          expect(publishedAt(harness, daemon, '$device.sshnp'), isNotNull);
          expect(
            publishedAt(harness, daemon, 'sshnp'),
            isNull,
            reason: 'a narrow daemon has no Atsign-wide key',
          );
        }, timeout: long);

        test('9. A program publishes the keys its peers seal to before it'
            ' serves: daemon for "pump", wide', () async {
          final harness = newHarness();
          final sshnpd = await harness.startDaemon(
            permitOpen: ['*:*'],
            enrollment: enrollment(harness, daemon, wide),
            postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
          );
          expect(sshnpd.postQuantumNamespaces, [
            '$device.sshnp',
            'sshnp',
          ], reason: 'it makes sure of both before it serves');
          expect(publishedAt(harness, daemon, '$device.sshnp'), isNotNull);
          expect(publishedAt(harness, daemon, 'sshnp'), isNotNull);
        }, timeout: long);

        test(
          '9. A program publishes the keys its peers seal to before it'
          ' serves: daemon for "pump", on a keyfile made from primary keys',
          () async {
            final harness = newHarness();
            final sshnpd = await harness.startDaemon(
              permitOpen: ['*:*'],
              enrollment: harness.server[daemon].primaryEnrollment,
              postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
            );
            expect(sshnpd.postQuantumNamespaces, [
              '$device.sshnp',
              'sshnp',
            ], reason: 'it makes sure of both before it serves');
            expect(publishedAt(harness, daemon, '$device.sshnp'), isNotNull);
            expect(publishedAt(harness, daemon, 'sshnp'), isNotNull);
          },
          timeout: long,
        );

        test(
          '9. A program publishes the keys its peers seal to before it'
          ' serves: relay enrolled for "sshrvd" and "relays.sshnp"',
          () async {
            final harness = newHarness();
            final records = logsFromStart();
            await harness.startRelay(
              enrollment: enrollment(harness, relay, {
                Srvd.namespace: 'rw',
                Srvd.sshnpNamespace: 'rw',
              }),
              postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
            );
            expect(
              records.where((r) => r.message.startsWith('Post-quantum')),
              hasLength(1),
              reason: 'the relay completed its post-quantum start-up first',
            );
            expect(publishedAt(harness, relay, Srvd.namespace), isNotNull);
            expect(publishedAt(harness, relay, Srvd.sshnpNamespace), isNotNull);
          },
          timeout: long,
        );

        test('9. A program publishes the keys its peers seal to before it'
            ' serves: client', () async {
          final harness = newHarness();
          await started(
            harness,
            client,
            PostQuantumOptions(allowLegacyEncryption: false),
            held: harness.server[client].primaryEnrollment,
            publishes: clientPostQuantumNamespaces,
          );
          expect(publishedAt(harness, client, 'sshnp'), isNotNull);
          expect(publishedAt(harness, client, Srvd.namespace), isNotNull);
        }, timeout: long);

        test('9. A program publishes the keys its peers seal to before it'
            ' serves: policy service', () async {
          final harness = newHarness();
          await started(
            harness,
            policy,
            PostQuantumOptions(allowLegacyEncryption: false),
            held: harness.server[policy].primaryEnrollment,
            publishes: policyServicePostQuantumNamespaces,
          );
          expect(publishedAt(harness, policy, 'sshnp'), isNotNull);
        }, timeout: long);
      },
    );

    group('10. A program that cannot complete its post-quantum start-up does'
        ' not start', () {
      /// Checks that starting a daemon from [start] fails saying [says],
      /// having waited five seconds after saying it, and that the daemon
      /// does not run.
      Future<void> doesNotStart(
        NoPortsHarness harness,
        Future<void> Function() start,
        Matcher says,
      ) async {
        final records = logsFromStart();
        Object? thrown;
        try {
          await start();
        } catch (e) {
          thrown = e;
        }
        expect(
          thrown,
          isA<SshnpException>().having((e) => '$e', 'says', says),
          reason: 'it does not start, and says why',
        );
        expect(waits, [
          const Duration(seconds: 5),
        ], reason: 'it waits five seconds before it gives up');
        expect(
          records.where((r) => r.level >= Level.SHOUT).map((r) => r.message),
          contains(says),
          reason: 'it says why before it waits',
        );
        expect(harness.daemon!.initialized, isFalse);
        await expectLater(harness.daemon!.run(), throwsStateError);
      }

      test('10. A program that cannot complete its post-quantum start-up does'
          ' not start: post-quantum start-up has not completed after 30'
          ' seconds', () async {
        final harness = newHarness();
        expect(postQuantumStartUpLimit, const Duration(seconds: 30));
        postQuantumStartUpLimit = const Duration(seconds: 1);
        final release = Completer<void>();
        addTearDown(release.complete);
        harness.server[daemon].holdCommand = (command) =>
            command.contains('__nskey.') ? release.future : null;
        await doesNotStart(
          harness,
          () => harness.startDaemon(
            permitOpen: ['*:*'],
            enrollment: enrollment(harness, daemon, narrow),
            postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
          ),
          equals(
            'This daemon did not start: its post-quantum start-up did'
            ' not complete within 1 seconds',
          ),
        );
      }, timeout: long);

      test('10. A program that cannot complete its post-quantum start-up does'
          ' not start: its keyfile cannot be written, so its enrollment is'
          ' not replaced', () async {
        final harness = newHarness();
        final dir = Directory.systemTemp.createTempSync('post_quantum_keys');
        final String path = '${dir.path}/${daemon}_key.atKeys';
        await FileAtKeysIo(
          filePath: (_) => path,
        ).write(daemon, enrollment(harness, daemon, narrow).keys);
        expect(Process.runSync('chmod', ['555', dir.path]).exitCode, 0);
        addTearDown(() {
          Process.runSync('chmod', ['755', dir.path]);
          dir.deleteSync(recursive: true);
        });
        await doesNotStart(
          harness,
          () => harness.startDaemon(
            permitOpen: ['*:*'],
            keys: FileAtKeysIo(filePath: (_) => path),
            postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
          ),
          startsWith(
            'This daemon did not start: it could not write its'
            ' keyfile',
          ),
        );
        expect(
          harness.server[daemon].enrollments.values.where(
            (e) => e.retrofitPredecessor != null,
          ),
          isEmpty,
          reason: 'its enrollment is not replaced',
        );
      }, timeout: long);

      test('10. A program that cannot complete its post-quantum start-up does'
          ' not start: a key of scenario 9 is not published', () async {
        final harness = newHarness();
        await doesNotStart(
          harness,
          () => harness.startDaemon(
            permitOpen: ['*:*'],
            enrollment: enrollment(harness, daemon, {
              '$device.devices.policy.sshnp': 'rw',
              '$device.sessions.relays.sshnp': 'rw',
            }),
            postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
          ),
          startsWith(
            'This daemon did not start: it could not publish its'
            ' post-quantum key at "$device.sshnp"',
          ),
        );
      }, timeout: long);
    });

    group('Two programs of one Atsign starting together', () {
      const clientGrants = {'sshnp': 'rw', 'sshrvd': 'rw'};

      /// Waits until [holds] answers true, checking every 100 milliseconds,
      /// and fails naming [what] when it does not within a minute.
      Future<void> until(bool Function() holds, String what) async {
        final watch = Stopwatch()..start();
        while (!holds()) {
          if (watch.elapsed > const Duration(minutes: 1)) {
            fail('$what did not happen within a minute');
          }
          await Future.delayed(const Duration(milliseconds: 100));
        }
      }

      /// Holds every publish of [client]'s key at "sshnp" until [release]
      /// completes, so that the first program to take the mint lock holds it
      /// without having published.
      void holdPublishUntil(NoPortsHarness harness, Future<void> release) =>
          harness.server[client].holdCommand = (command) =>
              command.startsWith('update') &&
                  command.contains('public:__nskey.sshnp$client')
              ? release
              : null;

      /// How many times [client]'s mint lock at "sshnp" has been asked for.
      int lockAsks(NoPortsHarness harness) => harness.server.connections
          .expand((c) => c.commands)
          .where((c) => c.contains('_nskeylock.sshnp$client'))
          .length;

      test('both start when the one holding the mint lock publishes within'
          ' the limit', () async {
        final harness = newHarness();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        holdPublishUntil(harness, release.future);
        final first = started(
          harness,
          client,
          PostQuantumOptions(allowLegacyEncryption: false),
          held: enrollment(harness, client, clientGrants),
          publishes: const ['sshnp'],
        );
        await until(() => lockAsks(harness) >= 1, 'the first taking the lock');
        final second = started(
          harness,
          client,
          PostQuantumOptions(allowLegacyEncryption: false),
          held: enrollment(harness, client, clientGrants),
          publishes: const ['sshnp'],
        );
        await until(
          () => lockAsks(harness) >= 3,
          'the second being refused the lock at its start and again when it'
          ' makes sure of its key',
        );
        release.complete();

        await Future.wait([first, second]);
        expect(publishedAt(harness, client, 'sshnp'), isNotNull);
        expect(waits, isEmpty, reason: 'neither gave up');
      }, timeout: long);

      test('a program refused a key for another reason does not ask'
          ' again', () async {
        final harness = newHarness();
        postQuantumStartUpLimit = const Duration(seconds: 10);
        final watch = Stopwatch()..start();
        await expectLater(
          started(
            harness,
            client,
            PostQuantumOptions(allowLegacyEncryption: false),
            held: enrollment(harness, client, const {'sshrvd': 'rw'}),
            publishes: const ['sshnp'],
          ),
          throwsA(
            isA<SshnpException>().having(
              (e) => '$e',
              'says',
              'This client did not start: it could not publish its'
                  ' post-quantum key at "sshnp" (failed: Exception: Caller'
                  ' enrollment is not authorised for namespace "sshnp")',
            ),
          ),
        );
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 5)),
          reason: 'it gave up without waiting for the limit',
        );
      }, timeout: long);

      test('the second does not start when the mint lock is held past the'
          ' limit, saying why', () async {
        final harness = newHarness();
        postQuantumStartUpLimit = const Duration(seconds: 4);
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        holdPublishUntil(harness, release.future);
        unawaited(
          started(
            harness,
            client,
            PostQuantumOptions(allowLegacyEncryption: false),
            held: enrollment(harness, client, clientGrants),
            publishes: const ['sshnp'],
          ).then((_) {}, onError: (_) {}),
        );
        await until(() => lockAsks(harness) >= 1, 'the first taking the lock');

        final records = logsFromStart();
        final watch = Stopwatch()..start();
        Object? thrown;
        try {
          await started(
            harness,
            client,
            PostQuantumOptions(allowLegacyEncryption: false),
            held: enrollment(harness, client, clientGrants),
            publishes: const ['sshnp'],
          );
        } catch (e) {
          thrown = e;
        }
        final Duration took = watch.elapsed;
        final says = allOf(
          startsWith(
            'This client did not start: it could not publish its post-quantum'
            ' key at "sshnp" (failed: Bad state: ',
          ),
          matches(RegExp('Bad state: (another|a) client of this atSign holds'
              ' the mint lock for ${RegExp.escape('$client:sshnp')}')),
        );
        expect(thrown, isA<SshnpException>());
        expect('$thrown', says);
        expect(
          records.where((r) => r.level >= Level.SHOUT).map((r) => r.message),
          contains(says),
        );
        expect(
          lockAsks(harness),
          greaterThan(3),
          reason: 'it asked for the lock again while within the limit',
        );
        expect(
          took,
          lessThan(const Duration(seconds: 8)),
          reason: 'it gave up at the limit, plus a try in flight',
        );
      }, timeout: long);
    });
  });
}
