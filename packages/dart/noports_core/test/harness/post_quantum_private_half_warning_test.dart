import 'package:at_client/at_client.dart' show AtClient;
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/srvd.dart';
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
  const client = NoPortsHarness.clientAtSign;
  const relay = NoPortsHarness.relayAtSign;
  const policy = '@policy';
  const long = Timeout(Duration(seconds: 90));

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

  /// Publishes [atSign]'s key at [namespace] from a client on its first
  /// enrollment, which then stops.
  Future<void> publishedElsewhere(
    NoPortsHarness harness,
    String atSign,
    String namespace,
  ) async {
    final first = await harness.openClient(
      atSign,
      namespace: namespace,
      postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
    );
    await completePostQuantumStartUp(
      first,
      program: 'client',
      publishes: [namespace],
    );
    await first.stop();
  }

  /// A client of [atSign] on a new enrollment granted [grants], which holds
  /// no private half yet.
  Future<AtClient> newKeyfile(
    NoPortsHarness harness,
    String atSign,
    Map<String, String> grants,
  ) => harness.openClient(
    atSign,
    namespace: grants.keys.first,
    enrollment: harness.server[atSign].enroll(
      appName: 'noports',
      deviceName: 'second',
      namespaces: grants,
    ),
    postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
  );

  /// The warnings in [records] that a keyfile does not hold a private half.
  List<LogRecord> privateHalfWarnings(List<LogRecord> records) => [
    for (final r in records)
      if (r.message.contains('whose private half')) r,
  ];

  String warning(String atSign, String namespace, String program) =>
      '$atSign publishes a post-quantum key at "$namespace" whose private half'
      ' this $program\'s keyfile does not hold, so this $program cannot open'
      ' what peers seal there until a program on a keyfile of $atSign that'
      ' holds the key shares it, for example "at_activate conveyor" on such'
      ' a keyfile; start one, then restart this $program; see the v6 upgrade'
      ' guide';

  /// Checks that [records] hold [expected] once, at SHOUT, which every
  /// program shows without -v.
  void warnedAtShout(List<LogRecord> records, String expected) {
    expect(
      records.any((r) => r.message.startsWith('Post-quantum posture')),
      isTrue,
      reason: 'the program\'s start was captured',
    );
    final warnings = privateHalfWarnings(records);
    expect(warnings.map((r) => r.message), [expected]);
    expect(warnings.single.level, Level.SHOUT);
  }

  group('A program whose keyfile does not hold a published key\'s private'
      ' half warns at SHOUT', () {
    test('a relay', () async {
      final harness = NoPortsHarness.create();
      await publishedElsewhere(harness, relay, Srvd.namespace);

      final records = logsFromStart();
      await harness.startRelay(
        enrollment: harness.server[relay].enroll(
          appName: 'noports',
          deviceName: 'second',
          namespaces: const {Srvd.namespace: 'rw', Srvd.sshnpNamespace: 'rw'},
        ),
        postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
      );

      warnedAtShout(records, warning(relay, Srvd.namespace, 'relay'));
    }, timeout: long);

    test('a client', () async {
      final harness = NoPortsHarness.create();
      await publishedElsewhere(harness, client, DefaultArgs.namespace);
      final second = await newKeyfile(harness, client, const {
        'sshnp': 'rw',
        'sshrvd': 'rw',
      });

      final records = logsFromStart();
      await completePostQuantumStartUp(
        second,
        program: 'client',
        publishes: clientPostQuantumNamespaces,
      );

      warnedAtShout(records, warning(client, DefaultArgs.namespace, 'client'));
    }, timeout: long);

    test('a policy service', () async {
      final harness = NoPortsHarness.create(atSigns: {policy});
      await publishedElsewhere(harness, policy, DefaultArgs.namespace);
      final second = await newKeyfile(harness, policy, const {'sshnp': 'rw'});

      final records = logsFromStart();
      await completePostQuantumStartUp(
        second,
        program: 'policy service',
        publishes: policyServicePostQuantumNamespaces,
      );

      warnedAtShout(
        records,
        warning(policy, DefaultArgs.namespace, 'policy service'),
      );
    }, timeout: long);
  });
}
