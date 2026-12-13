import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/utils.dart' show PostQuantumOptions;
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

  /// The records in [records] that say a device name cannot name a key.
  List<LogRecord> deviceNameWarnings(List<LogRecord> records) => [
    for (final r in records)
      if (r.message.contains('cannot name a post-quantum key')) r,
  ];

  /// Whether [records] hold the daemon's post-quantum start line.
  bool saidPosture(List<LogRecord> records) =>
      records.any((r) => r.message.startsWith('Post-quantum posture'));

  group('A daemon whose device name cannot name a post-quantum key', () {
    test(
      'warns at start, at a level shown without -v, and still starts',
      () async {
        final harness = NoPortsHarness.create();
        final records = logsFromStart();
        final daemon = await harness.startDaemon(
          permitOpen: ['*:*'],
          device: 'policy',
          postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
        );

        final warnings = deviceNameWarnings(records);
        expect(warnings.map((r) => r.message), [
          'This daemon\'s device name "policy" cannot name a post-quantum key'
              ' (a device name may not be "policy", a label NoPorts keys use),'
              ' so v6 clients reach it only while this daemon allows legacy'
              ' encryption (--no-allow-legacy-encryption turns that off) and'
              ' they are not started with --no-allow-legacy-encryption;'
              ' re-enrol it under another device name; see the v6 upgrade'
              ' guide',
        ]);
        expect(
          warnings.single.level,
          greaterThanOrEqualTo(Level.SEVERE),
          reason: 'a daemon run without -v shows SEVERE and above',
        );
        expect(daemon.initialized, isTrue, reason: 'it still starts');
      },
      timeout: long,
    );

    test('says nothing for a device name that can name one', () async {
      final harness = NoPortsHarness.create();
      final records = logsFromStart();
      await harness.startDaemon(
        permitOpen: ['*:*'],
        postQuantum: PostQuantumOptions(allowLegacyEncryption: false),
      );

      expect(saidPosture(records), isTrue, reason: 'its start was captured');
      expect(deviceNameWarnings(records), isEmpty);
    }, timeout: long);

    test('says nothing at a posture with no post-quantum providers', () async {
      final harness = NoPortsHarness.create();
      final records = logsFromStart();
      final daemon = await harness.startDaemon(
        permitOpen: ['*:*'],
        device: 'policy',
      );

      expect(daemon.deviceNamed, isFalse);
      expect(
        records.where((r) => r.loggerName == daemon.logger.logger.name),
        isNotEmpty,
        reason: 'its start was captured',
      );
      expect(deviceNameWarnings(records), isEmpty);
    }, timeout: long);
  });
}
