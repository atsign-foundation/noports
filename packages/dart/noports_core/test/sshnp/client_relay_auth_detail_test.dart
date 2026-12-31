import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_utils/at_logger.dart';
import 'package:logging/logging.dart';
import 'package:noports_core/src/common/features.dart';
import 'package:noports_core/src/sshnp/util/sshnpd_channel/daemon_ping_record.dart';
import 'package:noports_core/sshnp_foundation.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import 'client_session_rig.dart';

/// A world with no live ping answer left from an earlier session.
ClientWorld newWorld() {
  SshnpdChannel.forgetLiveAnswers();
  return ClientWorld();
}

/// The daemon channel of a session from [client] to [daemon]'s [device].
SshnpdDefaultChannel channelIn(
  ClientWorld world, {
  String client = clientAtSign,
  String daemon = daemonAtSign,
  String device = deviceName,
  bool verbose = false,
}) => SshnpdDefaultChannel(
  atClient: world.atClient,
  params: NptParams(
    clientAtSign: client,
    sshnpdAtSign: daemon,
    srvdAtSign: relayAtSign,
    remoteHost: 'localhost',
    remotePort: 22,
    device: device,
    inline: true,
    timeout: const Duration(minutes: 1),
    verbose: verbose,
  ),
  sessionId: const Uuid().v4(),
  namespace: '$device.sshnp',
);

/// A daemon channel seen as a session, so the rig can answer its ping.
class _ChannelSession implements ClientDriver {
  _ChannelSession(this.channel);

  final SshnpdChannel channel;

  @override
  String get name => 'the daemon channel';

  @override
  String get sessionId => channel.sessionId;

  @override
  String get daemon => channel.params.sshnpdAtSign;

  @override
  String get device => channel.params.device;

  @override
  String get relayNamespace => channel.params.relayNamespace;

  @override
  String get daemonRequestKey => 'no daemon request';

  @override
  List<String> get progress => const [];

  @override
  Future<Object?> start() => throw UnimplementedError();
}

/// Pings [channel]'s daemon, which answers with [response].
Future<void> pingAnswered(
  ClientWorld world,
  SshnpdChannel channel,
  Map<String, dynamic> response,
) async {
  final check = channel.featureCheck([DaemonFeature.srAuth]);
  await world.answerPing(_ChannelSession(channel), response);
  await check;
}

class _CapturedLog implements LoggingHandler {
  final List<LogRecord> records = [];

  @override
  void call(LogRecord record) => records.add(record);

  /// The warnings logged that name [key].
  Iterable<String> warningsNaming(String key) => [
    for (final r in records)
      if (r.level == Level.WARNING && r.message.contains(key)) r.message,
  ];
}

/// Captures what every logger made from now on logs, until the test ends.
_CapturedLog _captureLog() {
  final captured = _CapturedLog();
  final previous = AtSignLogger.defaultLoggingHandler;
  AtSignLogger.defaultLoggingHandler = captured;
  addTearDown(() => AtSignLogger.defaultLoggingHandler = previous);
  return captured;
}

/// A gate on ping record reads that knows whether a read has reached it.
class _ReadGate implements Completer<void> {
  final Completer<void> _released = Completer<void>();

  /// Whether a ping record read has reached the gate.
  bool reached = false;

  @override
  Future<void> get future {
    reached = true;
    return _released.future;
  }

  @override
  bool get isCompleted => _released.isCompleted;

  @override
  void complete([FutureOr<void>? value]) => _released.complete(value);

  @override
  void completeError(Object error, [StackTrace? stackTrace]) =>
      _released.completeError(error, stackTrace);
}

const DaemonRelayAuthSupport escrWithKey = DaemonRelayAuthSupport(
  supportsRamEscr: true,
  publicSigningKeyUri: daemonSigningKeyUri,
);

void main() {
  group(
    'A ping response says the daemon supports ESCR only when it says so',
    () {
      for (final (String response, Map<String, dynamic> ping, bool escr) in [
        ('no supportedFeatures', {}, false),
        (
          'supportedFeatures that is not a map',
          {
            'supportedFeatures': [DaemonFeature.supportsRamEscr.name],
          },
          false,
        ),
        ('features without supportsRamEscr', {'supportedFeatures': {}}, false),
        (
          'supportsRamEscr false',
          {
            'supportedFeatures': {DaemonFeature.supportsRamEscr.name: false},
          },
          false,
        ),
        (
          'supportsRamEscr as text',
          {
            'supportedFeatures': {DaemonFeature.supportsRamEscr.name: 'true'},
          },
          false,
        ),
        (
          'supportsRamEscr true',
          {
            'supportedFeatures': {DaemonFeature.supportsRamEscr.name: true},
          },
          true,
        ),
      ]) {
        test(response, () {
          expect(
            DaemonRelayAuthSupport.fromPingResponse(ping).supportsRamEscr,
            escr,
            reason: 'a daemon supports ESCR only when its ping says true',
          );
        });
      }

      test('a publicSigningKeyUri that is not text is not used', () {
        expect(
          DaemonRelayAuthSupport.fromPingResponse({
            'publicSigningKeyUri': 7,
          }).publicSigningKeyUri,
          isNull,
          reason: 'only a text URI is handed to the relay to prefetch',
        );
      });
    },
  );

  group('A ping record decodes only from its own shape', () {
    final String now = DateTime.now().toUtc().toIso8601String();
    for (final (String shape, Object? value) in [
      ('a value that is not JSON', 'not a ping record'),
      ('JSON that is not a map', '[]'),
      ('no value at all', null),
      (
        'supportsRamEscr as text',
        jsonEncode({
          'storedAt': now,
          'supportsRamEscr': 'true',
          'publicSigningKeyUri': null,
        }),
      ),
      (
        'storedAt that is not a time',
        jsonEncode({
          'storedAt': 'yesterday',
          'supportsRamEscr': true,
          'publicSigningKeyUri': null,
        }),
      ),
      (
        'no storedAt',
        jsonEncode({'supportsRamEscr': true, 'publicSigningKeyUri': null}),
      ),
      (
        'a publicSigningKeyUri that is not text',
        jsonEncode({
          'storedAt': now,
          'supportsRamEscr': true,
          'publicSigningKeyUri': 7,
        }),
      ),
    ]) {
      test(shape, () {
        expect(
          () => DaemonPingRecord.decode(value),
          throwsA(anything),
          reason: '$shape is not a ping record',
        );
      });
    }

    test('a record is stored with its time in UTC', () {
      final String encoded = DaemonPingRecord(
        storedAt: DateTime.now(),
        support: escrWithKey,
      ).encode();
      expect(
        (jsonDecode(encoded) as Map)['storedAt'],
        endsWith('Z'),
        reason: 'installations in other time zones read the same instant',
      );
    });

    test('a record decodes to what was encoded', () {
      final stored = DateTime.utc(2026, 11, 19, 12);
      final DaemonPingRecord decoded = DaemonPingRecord.decode(
        DaemonPingRecord(storedAt: stored, support: escrWithKey).encode(),
      );
      expect(decoded.storedAt, stored, reason: 'storedAt survives');
      expect(decoded.support, escrWithKey, reason: 'the answer survives');
    });
  });

  test(
    "the record's key names the daemon and the client in canonical form",
    () {
      final channel = channelIn(
        newWorld(),
        client: 'Al.ice',
        daemon: '@B.ob',
        device: 'dev',
      );
      expect(
        channel.pingRecordKey.toString(),
        'cached.ping.bob.dev.sshnp@alice',
        reason: 'Atsigns in the key are canonical, and the daemon has no @',
      );
    },
  );

  group('A ping answer is taken only from this device of this daemon', () {
    const String thisDevice = 'ab';
    for (final (String sender, String key, String from, bool taken) in [
      (
        'this device of this daemon',
        '$clientAtSign:heartbeat.$thisDevice.sshnp$daemonAtSign',
        daemonAtSign,
        true,
      ),
      (
        "another device of this daemon whose name ends in this one's",
        '$clientAtSign:heartbeat.heartbeat_$thisDevice.sshnp$daemonAtSign',
        daemonAtSign,
        false,
      ),
      (
        "another daemon whose Atsign begins with this one's",
        '$clientAtSign:heartbeat.$thisDevice.sshnp${daemonAtSign}by',
        '${daemonAtSign}by',
        false,
      ),
    ]) {
      test(sender, () async {
        final w = newWorld();
        final channel = channelIn(w, device: thisDevice);
        final Future<Object?> check = channel
            .featureCheck([
              DaemonFeature.srAuth,
            ], timeout: const Duration(milliseconds: 500))
            .then((_) => null, onError: (Object e) => e);

        w.deliverAs(
          key,
          from: from,
          value: jsonEncode(pingResponse(escr: true)),
        );

        expect(
          await check,
          taken ? isNull : isA<TimeoutException>(),
          reason: taken
              ? 'the ping takes an answer from $sender'
              : 'the ping takes no answer from $sender',
        );
      });
    }

    test("a key that runs on past this daemon's Atsign does not reach the "
        'ping', () {
      final w = newWorld();
      final channel = channelIn(w, device: thisDevice);
      channel.featureCheck([
        DaemonFeature.srAuth,
      ], timeout: const Duration(milliseconds: 100)).ignore();

      expect(
        w.subscriptionsReached(
          '$clientAtSign:heartbeat.$thisDevice.sshnp$daemonAtSign',
        ),
        1,
        reason: "this daemon's heartbeat reaches the ping",
      );
      expect(
        w.subscriptionsReached(
          '$clientAtSign:heartbeat.$thisDevice.sshnp${daemonAtSign}by',
        ),
        0,
        reason:
            "only a key that ends with this daemon's Atsign reaches the "
            'ping',
      );
    });
  });

  group('The live answer kept for the process is keyed by client, daemon and '
      'device together', () {
    for (final (String other, String client, String daemon, String device) in [
      ('another client Atsign', '@dave', daemonAtSign, deviceName),
      ('another daemon Atsign', clientAtSign, '@carol', deviceName),
      ('another device', clientAtSign, daemonAtSign, 'other_dev'),
    ]) {
      test('an answer for $other is not used', () async {
        final w = newWorld();
        await pingAnswered(
          w,
          channelIn(w, client: client, daemon: daemon, device: device),
          pingResponse(escr: true),
        );

        expect(
          await channelIn(w).knownRelayAuthSupport(),
          isNull,
          reason: 'an answer for $other decides nothing for this device',
        );
      });
    }

    test('an answer for the same client, daemon and device is used, whatever '
        'their Atsigns\' case', () async {
      final w = newWorld();
      await pingAnswered(
        w,
        channelIn(w, client: '@Alice', daemon: '@BOB'),
        pingResponse(escr: true),
      );

      expect(
        await channelIn(w).knownRelayAuthSupport(),
        escrWithKey,
        reason: 'the live answer is kept by canonical Atsigns',
      );
    });
  });

  test('a record read that never answers counts as a failed read once its wait '
      'is over', () async {
    final w = newWorld()..readHangs = true;
    final channel = channelIn(w)
      ..pingRecordTimeout = const Duration(milliseconds: 200);
    final watch = Stopwatch()..start();

    expect(
      await channel.knownRelayAuthSupport().timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            fail('the client was still reading after five seconds'),
      ),
      isNull,
      reason: 'a read that never answers gives no answer',
    );
    expect(
      watch.elapsed,
      lessThan(const Duration(seconds: 2)),
      reason: 'the client waits for the read no longer than its bound',
    );
    await pingAnswered(w, channel, pingResponse(escr: true));
    await channel.refreshPingRecord();
    expect(w.writes, isEmpty, reason: 'nothing is written after a failed read');
  });

  test('with a live answer held, the client asks the relay while its record '
      'read is still outstanding', () async {
    for (final make in clients) {
      final w = newWorld();
      await pingAnswered(w, channelIn(w), pingResponse(escr: true));
      final read = _ReadGate();
      w.readGate = read;
      final c = make(w);
      final outcome = c.start();

      final bool asked = await w
          .relayRequest(c)
          .then((_) => true)
          .onError<TestFailure>((_, _) => false);
      final bool readHeld = read.reached;
      read.complete();
      await w.finish(c, outcome, within: const Duration(seconds: 10));

      expect(
        asked,
        isTrue,
        reason:
            '${c.name} asks the relay without waiting for its record '
            'read',
      );
      expect(
        readHeld,
        isTrue,
        reason: '${c.name} had started its record read when it asked',
      );
      expect(
        w.reads.where((r) => r.key == pingRecordKeyOf()),
        isNotEmpty,
        reason: '${c.name} still reads the record',
      );
    }
  });

  test('a ping answer that arrives while the record is being read outranks '
      'the record', () async {
    final w = newWorld()..readGate = Completer<void>();
    w.records[pingRecordKeyOf()] = pingRecord(escr: true);
    final channel = channelIn(w);

    final Future<DaemonRelayAuthSupport?> known = channel
        .knownRelayAuthSupport();
    await pingAnswered(w, channel, pingResponse(escr: false));
    w.readGate!.complete();

    expect(
      (await known)?.supportsRamEscr,
      isFalse,
      reason: 'the live answer outranks the record',
    );
  });

  test('with a live answer held, the record is rewritten from a read still '
      'outstanding when the client comes to rewrite it', () async {
    final w = newWorld();
    w.records[pingRecordKeyOf()] = pingRecord(escr: true);
    final channel = channelIn(w);
    await pingAnswered(w, channel, pingResponse(escr: false));

    final Future<DaemonRelayAuthSupport?> known = channel
        .knownRelayAuthSupport();
    final Future<void> refreshed = channel.refreshPingRecord();

    expect(
      (await known)?.supportsRamEscr,
      isFalse,
      reason: 'the live answer decides at once',
    );
    await refreshed;
    expect(
      w.writes,
      hasLength(1),
      reason:
          'the client waits for its record read before deciding whether '
          'to rewrite the record',
    );
  });

  test(
    'a record write that never answers is given up once its wait is over',
    () async {
      final w = newWorld()..writeHangs = true;
      final channel = channelIn(w)
        ..pingRecordTimeout = const Duration(milliseconds: 200);
      await channel.knownRelayAuthSupport();
      await pingAnswered(w, channel, pingResponse(escr: true));

      await channel.refreshPingRecord().timeout(
        const Duration(seconds: 2),
        onTimeout: () =>
            fail('the client waits for the write no longer than its bound'),
      );
      expect(w.writes, hasLength(1), reason: 'the client tried to write');
    },
  );

  group('A record stored ahead of this clock', () {
    for (final (String how, Duration ahead, bool rewritten) in [
      ('by a day is rewritten', const Duration(days: 1), true),
      ('by a minute is not rewritten', const Duration(minutes: 1), false),
    ]) {
      test(how, () async {
        final w = newWorld();
        w.records[pingRecordKeyOf()] = pingRecord(escr: true, age: -ahead);
        final channel = channelIn(w);

        await channel.knownRelayAuthSupport();
        await pingAnswered(w, channel, pingResponse(escr: true));
        await channel.refreshPingRecord();

        expect(
          w.writes,
          hasLength(rewritten ? 1 : 0),
          reason: rewritten
              ? 'a record stored beyond the clock skew allowance is rewritten'
              : 'a record stored within the clock skew allowance is kept',
        );
      });
    }
  });

  test(
    'a record that cannot be decoded is rewritten from the live ping',
    () async {
      final w = newWorld();
      w.records[pingRecordKeyOf()] = 'not a ping record';
      final channel = channelIn(w);

      expect(
        await channel.knownRelayAuthSupport(),
        isNull,
        reason: 'a record that cannot be decoded gives no answer',
      );
      await pingAnswered(w, channel, pingResponse(escr: true));
      await channel.refreshPingRecord();

      expect(
        w.writes,
        hasLength(1),
        reason: 'the client rewrites a record that cannot be decoded',
      );
      expect(
        DaemonPingRecord.decode(w.records[pingRecordKeyOf()]).support,
        escrWithKey,
        reason: 'the live answer replaces a record that cannot be decoded',
      );
    },
  );

  group('A ping record the client cannot use or keep is logged at warning, '
      'naming the record', () {
    for (final (String what, void Function(ClientWorld) give, bool live) in [
      (
        'a read that fails',
        (ClientWorld w) =>
            w.readFailure = AtClientException.message('the read failed'),
        false,
      ),
      (
        'a value that cannot be decoded',
        (ClientWorld w) => w.records[pingRecordKeyOf()] = 'not a ping record',
        false,
      ),
      (
        'a write that fails',
        (ClientWorld w) =>
            w.writeFailure = AtClientException.message('the write failed'),
        true,
      ),
      (
        'a write the atServer does not make',
        (ClientWorld w) => w.writeAnswer = false,
        true,
      ),
    ]) {
      test(what, () async {
        final log = _captureLog();
        final w = newWorld();
        give(w);
        final channel = channelIn(w, verbose: true);

        await channel.knownRelayAuthSupport();
        if (live) {
          await pingAnswered(w, channel, pingResponse(escr: true));
          await channel.refreshPingRecord();
        }

        expect(
          log.warningsNaming(pingRecordKeyOf()),
          isNotEmpty,
          reason: '$what is logged at warning, naming the record',
        );
      });
    }
  });

  test('a write that fails leaves the session going on', () async {
    for (final make in clients) {
      final w = newWorld();
      w.writeFailure = AtClientException.message('the write failed');
      final c = make(w);
      final outcome = c.start();

      await w.answerPing(c, pingResponse(escr: true));
      await w.answerRelay(c);
      await w.daemonRequest(c);

      expect(w.writes, hasLength(1), reason: '${c.name} tried to write');
      await w.finish(c, outcome);
    }
  });

  test('a relay that applied relayAuthModes has each side use the mode named, '
      'even when it does not auto-detect', () async {
    for (final make in clients) {
      final w = newWorld();
      w.records[pingRecordKeyOf()] = pingRecord(escr: true);
      final relayPort = await RelayPortA.open();
      final c = make(w);
      final outcome = c.start();

      await w.answerRelay(
        c,
        applied: true,
        autoDetects: false,
        portA: relayPort.port,
      );
      await w.answerPing(c, pingResponse(escr: true));
      final daemonRequest = await w.daemonRequest(c);
      await w.acceptSession(c);
      await relayPort.connected;
      await Future.delayed(const Duration(milliseconds: 500));

      expect(
        daemonRequest['relayAuthMode'],
        'escr',
        reason: '${c.name} tells the daemon the side B mode the relay applied',
      );
      expect(
        relayPort.received.toString(),
        isEmpty,
        reason:
            '${c.name} waits for the challenge on its ESCR socket, '
            'sending no legacy envelope',
      );
      unawaited(outcome);
    }
  });

  test('a daemon that lost both ESCR and a required feature is refused for the '
      'feature', () async {
    for (final make in clients) {
      final w = newWorld();
      w.records[pingRecordKeyOf()] = pingRecord(escr: true);
      final c = make(w);
      final outcome = c.start();

      await w.answerRelay(c, applied: true);
      await w.answerPing(c, pingResponse(escr: false, features: false));
      final Object? thrown = await outcome.timeout(
        const Duration(seconds: 10),
        onTimeout: () => fail('${c.name} did not end the attempt'),
      );

      expect(
        '$thrown',
        contains('This device daemon does not'),
        reason:
            '${c.name} names the missing feature, not the relay auth '
            'change',
      );
    }
  });

  group('The client says once that it is waiting for the daemon', () {
    for (final (String how, bool recorded) in [
      ('with no record', false),
      ('with a record', true),
    ]) {
      test(how, () async {
        for (final make in clients) {
          final w = newWorld();
          if (recorded) w.records[pingRecordKeyOf()] = pingRecord(escr: true);
          final c = make(w);
          final outcome = c.start();

          await w.answerPing(c, pingResponse(escr: true));
          await w.finish(c, outcome);

          expect(
            c.progress.where(
              (m) => m == 'Waiting for daemon feature check response',
            ),
            hasLength(1),
            reason: '${c.name} reports the wait for the ping once',
          );
        }
      });
    }
  });

  group('An attempt the live ping ends says whether the record of the device '
      'is up to date', () {
    for (final (
          String how,
          void Function(ClientWorld) given,
          bool heldEscr,
          bool updated,
        )
        in [
          (
            'when the record is rewritten',
            (ClientWorld w) =>
                w.records[pingRecordKeyOf()] = pingRecord(escr: true),
            false,
            true,
          ),
          (
            'when the record already says what the live ping says',
            (ClientWorld w) =>
                w.records[pingRecordKeyOf()] = pingRecord(escr: false),
            true,
            true,
          ),
          (
            'when the rewrite fails',
            (ClientWorld w) => w
              ..records[pingRecordKeyOf()] = pingRecord(escr: true)
              ..writeFailure = AtClientException.message('the write failed'),
            false,
            false,
          ),
          (
            'when the atServer does not make the rewrite',
            (ClientWorld w) => w
              ..records[pingRecordKeyOf()] = pingRecord(escr: true)
              ..writeAnswer = false,
            false,
            false,
          ),
          (
            'when the record cannot be read',
            (ClientWorld w) =>
                w.readFailure = AtClientException.message('the read failed'),
            true,
            false,
          ),
        ]) {
      test(how, () async {
        for (final make in clients) {
          final w = newWorld();
          if (heldEscr) {
            await pingAnswered(w, channelIn(w), pingResponse(escr: true));
          }
          given(w);
          final c = make(w);
          final outcome = c.start();

          await w.answerRelay(c, applied: true);
          await w.answerPing(c, pingResponse(escr: false));
          final Object? thrown = await outcome.timeout(
            const Duration(seconds: 10),
          );

          expect(
            thrown,
            isA<SshnpError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('device $deviceName of $daemonAtSign no longer'),
                contains(
                  updated
                      ? 'record of the device is now up to date, so the next '
                            'attempt '
                            'will work'
                      : 'record of the device could not be updated',
                ),
              ),
            ),
            reason: updated
                ? '${c.name} says the next attempt will work'
                : '${c.name} says the record could not be updated',
          );
        }
      });
    }
  });

  test('a daemon that does not authenticate to the relay never has the attempt '
      'end over its relay auth support', () async {
    for (final make in clients) {
      final w = newWorld();
      w.records[pingRecordKeyOf()] = pingRecord(escr: true);
      final c = make(w, authenticateDeviceToRvd: false);
      final outcome = c.start();

      await w.answerRelay(c, applied: true);
      await w.answerPing(c, pingResponse(escr: false));
      final Object? thrown = await w.finish(c, outcome);

      expect(
        '$thrown',
        isNot(contains('relay auth support changed')),
        reason:
            '${c.name} ignores the relay auth support of a daemon that '
            'does not authenticate to the relay',
      );
      expect(
        w.sentTo(c.daemonRequestKey),
        isNotEmpty,
        reason: '${c.name} asks the daemon',
      );
    }
  });

  test('a relay that neither applied relayAuthModes nor auto-detects is sent '
      'no auth_modes notification', () async {
    for (final make in clients) {
      final w = newWorld();
      w.records[pingRecordKeyOf()] = pingRecord(escr: true);
      final c = make(w);
      final outcome = c.start();

      await w.answerRelay(c, applied: false, autoDetects: false);
      await w.answerPing(c, pingResponse(escr: true));
      await w.daemonRequest(c);

      expect(
        w.authModesSentBy(c),
        isNull,
        reason: '${c.name} sends auth_modes only to a relay that auto-detects',
      );
      await w.finish(c, outcome);
    }
  });

  group('An sshnp that needs no daemon feature sends no ping', () {
    ClientDriver sshnpNeedingNoFeature(ClientWorld w) =>
        clients[1](w, authenticateDeviceToRvd: false, encryptRvdTraffic: false);

    test(
      'and with a record, names its mode for the daemon and writes none',
      () async {
        final w = newWorld();
        w.records[pingRecordKeyOf()] = pingRecord(escr: true);
        final c = sshnpNeedingNoFeature(w);
        final outcome = c.start();

        final request = await w.relayRequest(c);
        await w.answerRelay(c, applied: true);
        final Object? error = await outcome.timeout(
          const Duration(seconds: 20),
        );

        expect(w.sentTo('ping.'), isEmpty, reason: 'sshnp sent no ping');
        expect(
          (request['relayAuthModes'] as Map)['sideB'],
          'escr',
          reason: 'the record decides the daemon side',
        );
        expect(w.writes, isEmpty, reason: 'there is no live answer to write');
        expect(
          '$error',
          isNot(contains('changed since it was last seen')),
          reason: 'with no live answer nothing contradicts the record',
        );
      },
    );

    test('and with no record, names legacy for the daemon', () async {
      final w = newWorld();
      final c = sshnpNeedingNoFeature(w);
      final outcome = c.start();

      final request = await w.relayRequest(c);
      await w.answerRelay(c, applied: true);
      await outcome.timeout(const Duration(seconds: 20));

      expect(
        (request['relayAuthModes'] as Map)['sideB'],
        'payload',
        reason: 'with no answer at all the daemon is taken not to do ESCR',
      );
      expect(w.writes, isEmpty, reason: 'there is no live answer to write');
    });
  });
}
