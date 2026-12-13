import 'package:at_client/at_client.dart' hide StringBuffer;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/admin.dart' show PolicyServiceWithAtClient;
import 'package:noports_core/npp.dart' show nppCacheFromAtServer;
import 'package:noports_core/src/npp/npp_persistence.dart'
    show nppPersistenceLogger;
import 'package:noports_core/utils.dart';
import 'package:test/test.dart';

import 'noports_harness.dart';

/// Keeps every log record it is handed.
class _Capturing implements LoggingHandler {
  _Capturing(this.records);

  final List<LogRecord> records;

  @override
  void call(LogRecord record) => records.add(record);
}

void main() {
  const policy = '@policy';
  const long = Timeout(Duration(seconds: 90));

  const said =
      'This program does not allow legacy encryption'
      ' (--no-allow-legacy-encryption). Records this program writes'
      ' on @policy are sealed post-quantum: another keyfile of @policy cannot'
      ' read them until the key is conveyed to it (at_activate conveyor). This'
      ' keyfile reads them whichever way the option is set.';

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

  /// A client of [policy] with the preference [postQuantum] makes, or at the
  /// legacy posture without it, its post-quantum start-up complete.
  Future<AtClient> policyClient(
    NoPortsHarness harness, {
    PostQuantumOptions? postQuantum,
  }) async {
    final atClient = await harness.openClient(
      policy,
      namespace: DefaultArgs.namespace,
      enrollment: harness.server[policy].enroll(
        appName: 'npa',
        deviceName: 'npa',
        namespaces: {'sshnp': 'rw'},
      ),
      postQuantum: postQuantum,
    );
    await completePostQuantumStartUp(
      atClient,
      program: 'policy service',
      publishes: policyServicePostQuantumNamespaces,
    );
    return atClient;
  }

  /// What [logger] logs while [body] runs, at every level.
  Future<List<LogRecord>> loggedBy(
    Logger logger,
    Future<void> Function() body,
  ) async {
    final level = logger.level;
    logger.level = Level.ALL;
    final records = <LogRecord>[];
    final subscription = logger.onRecord.listen(records.add);
    try {
      await body();
    } finally {
      await subscription.cancel();
      logger.level = level;
    }
    return records;
  }

  /// What logging the own-Atsign records start line, as each command does
  /// before it loads its records, logs for [atClient].
  Future<List<LogRecord>> commandStart(AtClient atClient) {
    final logger = AtSignLogger('a policy command');
    return loggedBy(
      logger.logger,
      () async => shoutOwnAtsignRecordsStartLine(logger, atClient),
    );
  }

  final libraryStarts =
      <String, Future<List<LogRecord>> Function(AtClient)>{
    'a policy Atsign\'s groups (np_admin, npp_atserver)': (atClient) {
      final groups = PolicyServiceWithAtClient(atClient: atClient);
      return loggedBy(groups.logger.logger, groups.init);
    },
    'npp\'s rules kept on the atServer': (atClient) => loggedBy(
      nppPersistenceLogger.logger,
      () => nppCacheFromAtServer(
        atClient: atClient,
        baseNamespace: DefaultArgs.namespace,
        domainNamespace: 'policy_v2',
      ),
    ),
  };

  group('The own-Atsign records start line of a policy command', () {
    test(
      'started with --no-allow-legacy-encryption says once, at shout, after its'
      ' posture, that another keyfile of its'
      ' Atsign cannot read what it writes until the key is conveyed',
      () async {
        final harness = NoPortsHarness.create(atSigns: {policy});
        final records = logsFromStart();
        final atClient = await policyClient(
          harness,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );

        final logged = await commandStart(atClient);

        expect(
          [
            for (final r in logged)
              if (r.message == said) r.level,
          ],
          [Level.SHOUT],
          reason: 'one line, at shout',
        );
        final posture = records.lastWhere(
          (r) => r.message.startsWith('Post-quantum posture'),
        );
        expect(
          logged
              .firstWhere((r) => r.message == said)
              .time
              .isBefore(posture.time),
          isFalse,
          reason: 'after the line naming its posture',
        );
      },
      timeout: long,
    );

    test('started by default says nothing of it', () async {
      final harness = NoPortsHarness.create(atSigns: {policy});
      final records = logsFromStart();
      final atClient = await policyClient(
        harness,
        postQuantum: PostQuantumOptions(allowLegacyEncryption: true),
      );

      final logged = await commandStart(atClient);

      expect(logged, isEmpty);
      expect(
        records.where((r) => r.message.startsWith('Post-quantum posture')),
        isNotEmpty,
        reason: 'its start-up was logged',
      );
    }, timeout: long);

    test('started at the legacy posture says nothing of it', () async {
      final harness = NoPortsHarness.create(atSigns: {policy});
      logsFromStart();
      final atClient = await policyClient(harness);

      expect(await commandStart(atClient), isEmpty);
    }, timeout: long);
  });

  for (final MapEntry(key: reader, value: start) in libraryStarts.entries) {
    group('A host that builds a strict client and runs $reader', () {
      test('logs no start line of its own', () async {
        final harness = NoPortsHarness.create(atSigns: {policy});
        logsFromStart();
        final atClient = await policyClient(
          harness,
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );

        final logged = await start(atClient);

        expect(
          logged.where((r) => r.message.startsWith('Started with')),
          isEmpty,
        );
        expect(logged, isNotEmpty, reason: 'what it logs is captured');
      }, timeout: long);
    });
  }
}
