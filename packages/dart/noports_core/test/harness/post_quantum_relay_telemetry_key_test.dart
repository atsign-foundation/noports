import 'dart:async';

import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/srvd.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show postQuantumStartUpLimit;
import 'package:noports_core/src/srvd/srvd_impl.dart';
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
  const relay = NoPortsHarness.relayAtSign;
  const collector = '@collector';
  const telemetry = 'at_telemetry';
  const long = Timeout(Duration(seconds: 90));
  const served = {Srvd.namespace: 'rw', Srvd.sshnpNamespace: 'rw'};
  const follows =
      'what peers send it there is sent with legacy encryption, or not at all'
      ' by a peer that does not allow legacy encryption';
  const unpublished =
      'This relay started, but it could not publish its post-quantum key at'
      ' "$telemetry"';

  late Duration limit;
  setUp(() => limit = postQuantumStartUpLimit);
  tearDown(() => postQuantumStartUpLimit = limit);

  NoPortsHarness newHarness() =>
      NoPortsHarness.create(atSigns: {relay, collector});

  PostQuantumOptions postQuantum() =>
      PostQuantumOptions(allowLegacyEncryption: false);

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

  bool publishes(NoPortsHarness harness, String namespace) =>
      harness.server[relay].recordAt('public:__nskey.$namespace$relay') != null;

  /// The SHOUT lines in [records] about the relay's key for its telemetry.
  List<String> telemetryKeyLines(List<LogRecord> records) => [
    for (final r in records)
      if (r.level >= Level.SHOUT &&
          r.message.contains('post-quantum key at "$telemetry"'))
        r.message,
  ];

  test('1. A relay started with a collector Atsign and a post-quantum posture'
      ' also publishes a post-quantum key for at_telemetry', () async {
    final harness = newHarness();
    final records = logsFromStart();

    await harness.startRelay(
      postQuantum: postQuantum(),
      telemetryCollector: collector,
    );

    expect(publishes(harness, telemetry), isTrue);
    expect(publishes(harness, Srvd.namespace), isTrue);
    expect(telemetryKeyLines(records), isEmpty);
  }, timeout: long);

  test('2. A relay with access to every namespace, started without a'
      ' collector Atsign, publishes nothing for at_telemetry', () async {
    final harness = newHarness();

    await harness.startRelay(postQuantum: postQuantum());

    expect(publishes(harness, Srvd.namespace), isTrue);
    expect(publishes(harness, telemetry), isFalse);
  }, timeout: long);

  test('3. A relay whose posture configures no post-quantum providers, with a'
      ' collector Atsign, publishes no post-quantum key', () async {
    final harness = newHarness();
    final records = logsFromStart();

    await harness.startRelay(telemetryCollector: collector);

    expect(publishes(harness, telemetry), isFalse);
    expect(publishes(harness, Srvd.namespace), isFalse);
    expect(telemetryKeyLines(records), isEmpty);
  }, timeout: long);

  test('4. A relay whose keyfile does not hold the private half of a published'
      ' at_telemetry key logs so at SHOUT and carries on', () async {
    final harness = newHarness();
    final first = await harness.openClient(
      relay,
      namespace: telemetry,
      postQuantum: postQuantum(),
    );
    await completePostQuantumStartUp(
      first,
      program: 'client',
      publishes: [telemetry],
    );
    await first.stop();
    final records = logsFromStart();

    final srvd = await harness.startRelay(
      enrollment: harness.server[relay].enroll(
        appName: 'noports',
        deviceName: 'second',
        namespaces: const {...served, telemetry: 'rw'},
      ),
      postQuantum: postQuantum(),
      telemetryCollector: collector,
    );

    expect(srvd.initialized, isTrue);
    expect(telemetryKeyLines(records), [
      '$relay publishes a post-quantum key at "$telemetry" whose private half'
          ' this relay\'s keyfile does not hold, so this relay cannot open'
          ' what peers seal there until a program on a keyfile of $relay that'
          ' holds the key shares it, for example "at_activate conveyor" on'
          ' such a keyfile; start one, then restart this relay; see the v6'
          ' upgrade guide',
    ]);
  }, timeout: long);

  group('5. A relay with telemetry on that cannot publish the at_telemetry key'
      ' starts anyway and logs one SHOUT line', () {
    void startedWithout(
      NoPortsHarness harness,
      SrvdImpl srvd,
      List<LogRecord> records,
      String why,
    ) {
      expect(srvd.initialized, isTrue);
      final lines = telemetryKeyLines(records);
      expect(lines, hasLength(1));
      expect(lines.single, startsWith('$unpublished ($why'));
      expect(lines.single, endsWith('), so $follows'));
      expect(publishes(harness, telemetry), isFalse);
      expect(publishes(harness, Srvd.namespace), isTrue);
      expect(publishes(harness, Srvd.sshnpNamespace), isTrue);
    }

    test('5. its enrollment has no grant there', () async {
      final harness = newHarness();
      final records = logsFromStart();

      final srvd = await harness.startRelay(
        enrollment: harness.server[relay].enroll(
          appName: 'noports',
          deviceName: 'narrow',
          namespaces: served,
        ),
        postQuantum: postQuantum(),
        telemetryCollector: collector,
      );

      startedWithout(harness, srvd, records, 'failed: ');
    }, timeout: long);

    test('5. the time limit passes', () async {
      final harness = newHarness();
      postQuantumStartUpLimit = const Duration(seconds: 5);
      final release = Completer<void>();
      addTearDown(release.complete);
      harness.server[relay].holdCommand = (command) =>
          command.contains('public:__nskey.$telemetry$relay')
          ? release.future
          : null;
      final records = logsFromStart();

      final srvd = await harness.startRelay(
        postQuantum: postQuantum(),
        telemetryCollector: collector,
      );

      startedWithout(harness, srvd, records, 'timedOut');
    }, timeout: long);
  });
}
