import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:noports_core/events.dart';
import 'package:test/test.dart';
import 'package:uuid/uuid.dart';

import '../sshnp/sshnp_mocks.dart';

void main() {
  group('Given npevents listening on its event topic', () {
    late StreamController<AtNotification> notifications;
    late AtEventListenerService events;
    late List<String> subscribedTo;
    final config = AtEventConfig(
      atSign: '@events'.toAtsign(),
      topic: 'abcd1234.events.logging.sshnp',
      ttln: 60000,
    );

    setUp(() {
      notifications = StreamController<AtNotification>.broadcast();
      subscribedTo = [];
      final notificationService = MockNotificationService();
      when(
        () => notificationService.subscribe(
          regex: any(named: 'regex'),
          shouldDecrypt: any(named: 'shouldDecrypt'),
        ),
      ).thenAnswer((i) {
        final regex = i.namedArguments[#regex] as String;
        subscribedTo.add(regex);
        return notifications.stream.where((n) => RegExp(regex).hasMatch(n.key));
      });
      final atClient = MockAtClient();
      when(() => atClient.notificationService).thenReturn(notificationService);
      events = AtEventListenerService(atClient: atClient);
    });

    tearDown(() => notifications.close());

    AtNotification event(String from, Object? payload, {String? topic}) =>
        AtNotification(
          Uuid().v4(),
          '@events:${topic ?? config.topic}$from',
          from,
          '@events',
          1,
          'key',
          true,
          value: jsonEncode(
            AtEventEnvelope(
              payload: jsonEncode(payload),
              compressionScheme: CompressionScheme.zlib,
              encodingScheme: EncodingScheme.base2e15,
            ).toJson(),
          ),
        );

    test(
        "when @daemon sends a session event, then npevents prints the event"
        ' with an added "sender": "@daemon" field, and the event\'s own fields'
        ' unchanged', () async {
      final printed = events.getJsonStream(config).first;
      await pumpEventQueue();

      notifications.add(event('@daemon', {'sessionId': 's1', 'state': 'done'}));

      expect(
        jsonDecode(await printed),
        {'sessionId': 's1', 'state': 'done', 'sender': '@daemon'},
      );
    });

    test(
        "when an event's payload carries a sender naming another atSign, then"
        ' npevents prints the atSign the notification came from as its sender',
        () async {
      final printed = events.getJsonStream(config).first;
      await pumpEventQueue();

      notifications.add(event(
          '@daemon', {'sessionId': 's3', 'state': 'done', 'sender': '@other'}));

      expect(jsonDecode(await printed)['sender'], '@daemon');
    });

    test(
        "when an event on a device-named topic carries a device of its own,"
        " then npevents prints the topic's device", () async {
      final printed = events.getJsonStream(config).first;
      await pumpEventQueue();

      notifications.add(event('@daemon', {'sessionId': 's4', 'device': 'valve'},
          topic: 'abcd1234.events.logging.pump.sshnp'));

      expect(jsonDecode(await printed)['device'], 'pump');
    });

    test('24 The events receiver records events under both key names',
        () async {
      final printed = events.getJsonStream(config).take(3).toList();
      await pumpEventQueue();

      notifications
        ..add(event('@daemon', {'sessionId': 's1'}))
        ..add(event('@daemon', {'sessionId': 's2'},
            topic: 'abcd1234.events.logging.pump.sshnp'))
        ..add(event('@daemon', {'sessionId': 's3'},
            topic: 'ABCD1234.Events.logging.Valve.SSHNP'));
      await notifications.close();

      expect([for (final p in await printed) jsonDecode(p)], [
        {'sessionId': 's1', 'sender': '@daemon'},
        {'sessionId': 's2', 'sender': '@daemon', 'device': 'pump'},
        {'sessionId': 's3', 'sender': '@daemon', 'device': 'valve'},
      ]);
      final pattern = RegExp(subscribedTo.single);
      expect(
        eventTopicsPattern(AtEventConfig(
          atSign: '@events'.toAtsign(),
          topic: 'ABCD1234.events.logging.sshnp',
          ttln: 60000,
        )).hasMatch('@events:abcd1234.events.logging.pump.sshnp@daemon'),
        isTrue,
        reason: 'a topic is matched folded',
      );
      for (final key in [
        '@events:abcd1234.events.logging.sshnp@daemon',
        '@events:abcd1234.events.logging.pump.sshnp@daemon',
      ]) {
        expect(pattern.hasMatch(key), isTrue, reason: key);
      }
      for (final key in [
        '@events:abcd1234.events.logging.ab.cd.sshnp@daemon',
        '@events:abcd1234.events.logging.${'a' * 37}.sshnp@daemon',
        '@events:other123.events.logging.sshnp@daemon',
        '@events:abcd1234xevents.logging.sshnp@daemon',
        '@events:abcd1234.events.logging.pump.sshnpx@daemon',
        '@events:abcd1234.events.logging.sshnp.pump@daemon',
      ]) {
        expect(pattern.hasMatch(key), isFalse, reason: key);
      }
    });

    test('a topic whose only dot comes first has no device-named form', () {
      expect(deviceEventTopic('.sshnp', 'pump'), '.sshnp');
      final pattern = eventTopicsPattern(AtEventConfig(
        atSign: '@events'.toAtsign(),
        topic: '.sshnp',
        ttln: 60000,
      ));
      expect(pattern.hasMatch('@events:.sshnp@daemon'), isTrue);
      expect(
        pattern.firstMatch('@events:.pump.sshnp@daemon')?.groupCount,
        0,
        reason: 'no group names a device',
      );
    });

    test('a topic of one label has no device-named form', () async {
      final oneLabel = AtEventConfig(
        atSign: '@events'.toAtsign(),
        topic: 'abcd1234',
        ttln: 60000,
      );
      final pattern = eventTopicsPattern(oneLabel);

      expect(pattern.firstMatch('@events:abcd1234@daemon')?.groupCount, 0);
      expect(pattern.hasMatch('@events:abcd1234.pump@daemon'), isFalse);
      expect(pattern.hasMatch('@events:ABCD1234@daemon'), isTrue);

      final printed = events.getJsonStream(oneLabel).first;
      await pumpEventQueue();
      notifications.add(
        event('@daemon', {'sessionId': 's1'}, topic: 'abcd1234'),
      );

      expect(
        jsonDecode(await printed),
        {'sessionId': 's1', 'sender': '@daemon'},
      );
    });

    test(
        "when an event's payload isn't a JSON object, then npevents skips it,"
        ' logs why, and keeps printing later events', () async {
      final printed = events.getJsonStream(config).first;
      await pumpEventQueue();

      notifications
        ..add(event('@daemon', ['not', 'an', 'object']))
        ..add(event('@relay', {'sessionId': 's2', 'state': 'connected'}));

      expect(
        jsonDecode(await printed),
        {'sessionId': 's2', 'state': 'connected', 'sender': '@relay'},
      );
    });
  });
}
