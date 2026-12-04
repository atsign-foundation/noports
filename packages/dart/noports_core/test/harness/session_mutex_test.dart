import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:noports_core/src/sshnpd/sshnpd_impl.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'noports_harness.dart';

void main() {
  AtKey lockFor(String sessionId) => AtKey.fromString(
    '$sessionId.session_mutexes.${DefaultArgs.namespace}'
    '${NoPortsHarness.daemonAtSign}',
  );

  AtNotification nptRequest(String sessionId) => AtNotification(
    'notification-1',
    '${NoPortsHarness.daemonAtSign}:npt_request.${NoPortsHarness.device}'
        '.sshnp${NoPortsHarness.clientAtSign}',
    NoPortsHarness.clientAtSign,
    NoPortsHarness.daemonAtSign,
    DateTime.now().millisecondsSinceEpoch,
    'key',
    true,
    value: jsonEncode({
      'payload': {'sessionId': sessionId, 'direct': true},
      'signature': 'test-signature',
      'hashingAlgo': 'sha256',
      'signingAlgo': 'rsa2048',
    }),
  );

  group('Given sshnpd on the fake atServer', () {
    late NoPortsHarness harness;
    late SshnpdImpl daemon;
    late AtClient otherInstance;

    setUp(() async {
      harness = NoPortsHarness.create();
      daemon = await harness.startDaemon(permitOpen: ['localhost:*']);
      otherInstance = await harness.openClient(
        NoPortsHarness.daemonAtSign,
        namespace: DefaultArgs.namespace,
        enrollment: harness.server[NoPortsHarness.daemonAtSign].enroll(
          appName: 'noports',
          deviceName: 'another_instance',
          namespaces: const {'sshnp': 'rw'},
        ),
      );
    });

    /// Takes the lock the way sshnpd did before at_client's server mutex.
    Future<void> olderInstanceLocks(String sessionId) => otherInstance.put(
      lockFor(sessionId)
        ..metadata = (Metadata()
          ..immutable = true
          ..ttl = 30000),
      'lock',
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = false
        ..useRemoteAtServer = true,
    );

    test('when sshnpd takes a session lock, then the atServer holds an'
        ' immutable record with a 30 s ttl, written with :nc', () async {
      final sessionId = Uuid().v4();

      expect(
        await daemon.tryAcquireSessionMutex(
          nptRequest(sessionId),
          'npt_request',
        ),
        isTrue,
      );

      final key = lockFor(sessionId).toString();
      final record = harness.server[NoPortsHarness.daemonAtSign].recordAt(key);
      expect(record, isNotNull);
      expect(record!.metadata['immutable'], isTrue);
      expect(record.metadata['ttl'], 30000);
      expect(
        harness.server.connections
            .expand((c) => c.commands)
            .where((c) => c.startsWith('update:nc:') && c.contains(key)),
        hasLength(1),
      );
    });

    test('when another instance already holds the session lock, then sshnpd'
        ' does not handle the request', () async {
      final sessionId = Uuid().v4();
      expect(
        await otherInstance.tryAcquireServerMutex(
          lockFor(sessionId),
          ttl: DefaultArgs.sessionMutexTtl,
        ),
        isNotNull,
      );

      expect(
        await daemon.tryAcquireSessionMutex(
          nptRequest(sessionId),
          'npt_request',
        ),
        isFalse,
      );
    });

    test('when an older instance already holds the session lock as a plain'
        ' immutable record, then sshnpd does not handle the request', () async {
      final sessionId = Uuid().v4();
      await olderInstanceLocks(sessionId);

      expect(
        await daemon.tryAcquireSessionMutex(
          nptRequest(sessionId),
          'npt_request',
        ),
        isFalse,
      );
    });

    test('when sshnpd holds the session lock, then an older instance taking'
        ' it the old way is refused as an immutable record', () async {
      final sessionId = Uuid().v4();
      expect(
        await daemon.tryAcquireSessionMutex(
          nptRequest(sessionId),
          'npt_request',
        ),
        isTrue,
      );

      await expectLater(
        olderInstanceLocks(sessionId),
        throwsA(
          predicate(
            (e) => e.toString().toLowerCase().contains('immutable'),
            "an error naming the immutable record, which the older"
            " instance reads as 'held'",
          ),
        ),
      );
    });
  });

  AtKey deviceLockFor(String sessionId) => AtKey.fromString(
    '$sessionId.session_mutexes.${NoPortsHarness.device}'
    '.${DefaultArgs.namespace}${NoPortsHarness.daemonAtSign}',
  );

  /// A daemon for the harness device on [atClient], not started, so that a
  /// test can take its session locks.
  SshnpdImpl daemonOn(AtClient atClient) => SshnpdImpl(
    atClient: atClient,
    username: 'harness',
    homeDirectory: '/nonexistent',
    device: NoPortsHarness.device,
    managerAtsigns: const [NoPortsHarness.clientAtSign],
    sshClient: SupportedSshClient.openssh,
    ephemeralPermissions: '',
    sshAlgorithm: SupportedSshAlgorithm.ed25519,
    deviceGroup: 'default',
    version: '1.0.0',
    permitOpen: const ['*:*'],
    strict: false,
    clientKeyCheckInterval: Duration.zero,
    requireEnrollmentSignature: false,
  );

  const narrow = {
    '${NoPortsHarness.device}.sshnp': 'rw',
    '${NoPortsHarness.device}.devices.policy.sshnp': 'rw',
    '${NoPortsHarness.device}.sessions.relays.sshnp': 'rw',
  };

  /// A client for the daemon's atSign, enrolled for [deviceName] with
  /// [namespaces].
  Future<AtClient> enrolledAs(
    NoPortsHarness harness,
    String deviceName,
    Map<String, String> namespaces,
  ) => harness.openClient(
    NoPortsHarness.daemonAtSign,
    namespace: DefaultArgs.namespace,
    enrollment: harness.server[NoPortsHarness.daemonAtSign].enroll(
      appName: 'noports',
      deviceName: deviceName,
      namespaces: namespaces,
    ),
  );

  group('Given two daemons for "${NoPortsHarness.device}" on the new release,'
      ' one wide and one narrow', () {
    late NoPortsHarness harness;
    late SshnpdImpl wide;
    late SshnpdImpl narrowDaemon;

    setUp(() async {
      harness = NoPortsHarness.create();
      wide = daemonOn(
        await enrolledAs(harness, 'wide', const {'sshnp': 'rw', 'sshrvd': 'rw'}),
      );
      narrowDaemon = daemonOn(await enrolledAs(harness, 'narrow', narrow));
    });

    test(
      '11 Two daemons for one device, one wide and one narrow, handle a'
      ' session once',
      () async {
        for (final order in [
          [wide, narrowDaemon],
          [narrowDaemon, wide],
        ]) {
          final sessionId = Uuid().v4();
          final handled = [
            for (final d in order)
              await d.tryAcquireSessionMutex(
                nptRequest(sessionId),
                'npt_request',
              ),
          ];
          expect(handled.where((h) => h), hasLength(1), reason: '$order');
          expect(handled.first, isTrue, reason: 'the first to ask handles it');
        }

        final sessionId = Uuid().v4();
        final together = await Future.wait([
          wide.tryAcquireSessionMutex(nptRequest(sessionId), 'npt_request'),
          narrowDaemon.tryAcquireSessionMutex(
            nptRequest(sessionId),
            'npt_request',
          ),
        ]);
        expect(together.where((h) => h), hasLength(1));
      },
    );
  });

  group('Given two wide daemons for "${NoPortsHarness.device}", one on the new'
      ' release and one on a release before it that takes session locks', () {
    late NoPortsHarness harness;
    late SshnpdImpl newer;
    late AtClient older;

    setUp(() async {
      harness = NoPortsHarness.create();
      newer = daemonOn(
        await enrolledAs(harness, 'newer', const {'sshnp': 'rw', 'sshrvd': 'rw'}),
      );
      older = await enrolledAs(harness, 'older', const {
        'sshnp': 'rw',
        'sshrvd': 'rw',
      });
    });

    /// Takes the lock the way a release before device-named locks does.
    Future<bool> olderHandles(String sessionId) async =>
        await older.tryAcquireServerMutex(
          lockFor(sessionId),
          ttl: DefaultArgs.sessionMutexTtl,
        ) !=
        null;

    test(
      '30 Two wide daemons for one device, one on an older release, handle a'
      ' session once',
      () async {
        final first = Uuid().v4();
        expect(
          await newer.tryAcquireSessionMutex(nptRequest(first), 'npt_request'),
          isTrue,
        );
        expect(await olderHandles(first), isFalse);

        final second = Uuid().v4();
        expect(await olderHandles(second), isTrue);
        expect(
          await newer.tryAcquireSessionMutex(
            nptRequest(second),
            'npt_request',
          ),
          isFalse,
        );
      },
    );
  });

  group('Given a daemon for "${NoPortsHarness.device}" whose enrollment cannot'
      ' write its device\'s session lock', () {
    test(
      '12 A daemon whose enrollment cannot write its device\'s lock declines'
      ' the session',
      () async {
        final harness = NoPortsHarness.create();
        final daemon = daemonOn(
          await enrolledAs(harness, 'elsewhere', const {
            'elsewhere.sshnp': 'rw',
            'sshrvd': 'rw',
          }),
        );
        final records = <LogRecord>[];
        daemon.logger.logger.level = Level.ALL;
        final sub = daemon.logger.logger.onRecord.listen(records.add);
        addTearDown(sub.cancel);
        final sessionId = Uuid().v4();

        expect(
          await daemon.tryAcquireSessionMutex(
            nptRequest(sessionId),
            'npt_request',
          ),
          isFalse,
        );
        expect(
          records.where(
            (r) =>
                r.level == Level.SHOUT &&
                r.message.contains(
                  'the atServer refused its session mutex'
                  ' ${deviceLockFor(sessionId)} as unauthorized',
                ),
          ),
          hasLength(1),
        );
        expect(
          harness.server[NoPortsHarness.daemonAtSign].recordAt(
            lockFor(sessionId).toString(),
          ),
          isNull,
          reason: 'it takes no other lock',
        );
      },
    );
  });

  group('Given "${NoPortsHarness.device}" enrolled narrow', () {
    test(
      '31 A narrow daemon handles a session under its device\'s lock alone',
      () async {
        final harness = NoPortsHarness.create();
        final daemon = daemonOn(await enrolledAs(harness, 'narrow', narrow));
        final records = <LogRecord>[];
        daemon.logger.logger.level = Level.ALL;
        final sub = daemon.logger.logger.onRecord.listen(records.add);
        addTearDown(sub.cancel);

        final List<String> sessionIds = [];
        for (var i = 0; i < 3; i++) {
          final sessionId = Uuid().v4();
          sessionIds.add(sessionId);
          expect(
            await daemon.tryAcquireSessionMutex(
              nptRequest(sessionId),
              'npt_request',
            ),
            isTrue,
          );
          final server = harness.server[NoPortsHarness.daemonAtSign];
          expect(
            server.recordAt(deviceLockFor(sessionId).toString()),
            isNotNull,
          );
          expect(server.recordAt(lockFor(sessionId).toString()), isNull);
        }
        List<String> asked(String Function(String) lock) => [
          for (final c in harness.server.connections)
            for (final command in c.commands)
              for (final sessionId in sessionIds)
                if (command.startsWith('update:') &&
                    command.contains(lock(sessionId)))
                  sessionId,
        ];
        expect(
          asked((id) => deviceLockFor(id).toString()),
          sessionIds,
          reason: 'it asks for its device\'s lock for every session',
        );
        expect(
          asked((id) => lockFor(id).toString()),
          [sessionIds.first],
          reason:
              'after the first refusal it sends no write for the lock every'
              ' device shares',
        );
        expect(
          records.where(
            (r) =>
                r.level == Level.INFO &&
                r.message.contains(
                  'Taking the session mutex for device'
                  ' ${NoPortsHarness.device} alone',
                ),
          ),
          hasLength(1),
          reason: 'once for each run of the daemon',
        );
      },
    );
  });
}
