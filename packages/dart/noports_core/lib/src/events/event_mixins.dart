import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:at_base2e15/at_base2e15.dart';
import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:noports_core/events.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show sayIfSentLegacy, sentOrSaidWhy, unaskedSendProvider;
import 'package:noports_core/src/common/validation_utils.dart'
    show sshnpDeviceNameRegex;
import 'package:archive/archive.dart';

final GetRequestOptions _gro = GetRequestOptions()..useRemoteAtServer = true;
final PutRequestOptions _pro = PutRequestOptions()..useRemoteAtServer = true;

mixin AtEventListener on AtClientBindings {
  Atsign get myAtsign => atClient.getCurrentAtSign()!.toAtsign();

  Future<AtEventConfig> _getConfig(AtKey key) async {
    logger.info('Fetching EventLoggingConfig from $key');
    AtValue v = await atClient.get(key, getRequestOptions: _gro);
    final elc = AtEventConfig.fromJson(jsonDecode(v.value));
    logger.info('Fetched EventLoggingConfig $elc');
    return elc;
  }

  /// namespace like `events.logging.sshnp` will result in the config being
  /// stored at `config.events.logging.sshnp`, and an EventLoggingConfig with a
  /// topic something like `abc123def4.events.logging.sshnp`
  Future<AtEventConfig> getOrCreateConfig({
    required String namespace,
    required int ttln,
  }) async {
    final configKey = AtKey.fromString('config.$namespace$myAtsign')
      ..metadata.immutable = true;

    try {
      return await _getConfig(configKey);
    } catch (e) {
      if (e is! AtKeyNotFoundException) {
        rethrow;
      }
    }

    try {
      final elc = AtEventConfig(
        atSign: myAtsign,
        topic: '${_generateRandomString(8)}.$namespace',
        ttln: ttln,
      );
      logger.info('Creating new EventLoggingConfig at $configKey');
      await atClient.put(
        configKey,
        jsonEncode(elc.toJson()),
        putRequestOptions: _pro,
      );
      logger.info('Created new EventLoggingConfig $elc');
      return elc;
    } catch (err) {
      if (err.toString().toLowerCase().contains('immutable')) {
        logger.info(
          'EventLoggingConfig has been created by another program - will try to fetch again',
        );
        return await _getConfig(configKey);
      } else {
        rethrow;
      }
    }
  }

  /// namespace like `events.logging.sshnp` will result in the config being
  /// shared as `@bob:config.events.logging.sshnp@alice` etc, expiring after
  /// [ttl] when given, and the recipient's cached copy with it, encrypted as
  /// [unaskedSendProvider] says.
  Future<void> shareEventLoggingConfigWithAtsigns({
    required AtEventConfig config,
    required List<Atsign> atSigns,
    required String namespace,
    Duration? ttl,
  }) async {
    for (final theirAtsign in atSigns) {
      logger.info('Sharing EventLoggingConfig $config with $theirAtsign');
      AtKey key = AtKey.fromString('$theirAtsign:config.$namespace$myAtsign')
        ..metadata.ttr = -1
        ..metadata.ccd = true;
      if (ttl != null) key.metadata.ttl = ttl.inMilliseconds;
      await atClient.put(
        key,
        jsonEncode(config.toJson()),
        putRequestOptions: PutRequestOptions()
          ..useRemoteAtServer = true
          ..cryptoProviderId = unaskedSendProvider(atClient),
      );
    }
  }

  /// Each event on [elc]'s topic, or on the topic a device names itself in,
  /// as a JSON object, with a `sender` field naming the atSign that sent it
  /// and, for a device-named topic, a `device` field naming the device,
  /// folded, in place of any the payload carried. On [elc]'s own topic a
  /// payload's `device` is passed on as its sender wrote it. Payloads that
  /// aren't JSON objects are skipped.
  Stream<String> getJsonStream(AtEventConfig elc) async* {
    final RegExp topics = eventTopicsPattern(elc);
    logger.info('Subscribing to ${topics.pattern}');
    Stream<AtNotification> stream = subscribe(
      regex: topics.pattern,
      shouldDecrypt: true,
    );
    await for (final n in stream) {
      if (n.value == null) {
        continue;
      }
      final RegExpMatch? match = topics.firstMatch(n.key.toLowerCase());
      final String? device =
          match != null && match.groupCount > 0 ? match.group(1) : null;
      try {
        final event = AtEventEnvelope.fromJson(
          jsonDecode(n.value!),
        ).atEventPayload;
        yield jsonEncode({
          ...event,
          'sender': n.from.toAtsign(),
          if (device != null) 'device': device,
        });
      } catch (e) {
        logger.shout('Skipping event from ${n.from}: $e');
      }
    }
  }
}

mixin AtEventLogger on AtClientBindings {
  Atsign get myAtsign => atClient.getCurrentAtSign()!.toAtsign();

  final StreamController<(AtEventConfig, AtEventEnvelope)>
  eventStreamController = StreamController<(AtEventConfig, AtEventEnvelope)>();
  bool eventLoggerRunning = false;
  Future<void>? _eventLoggerDone;

  /// When the event logger may next say that it did not send an event: it
  /// says so at most once a minute, however many events it drops.
  DateTime _sayDroppedEventFrom = DateTime.fromMillisecondsSinceEpoch(0);

  /// [atSign] `@alice` and [namespace] `events.logging.sshnp` and our atSign
  /// being `@bob` will result in the config being fetched from
  /// `@bob:config.events.logging.sshnp@alice`. Throws
  /// [AtKeyNotFoundException] when [atSign] has shared none there.
  Future<AtEventConfig> getEventLoggingConfig({
    required Atsign atSign,
    required String namespace,
  }) async {
    Atsign myAtsign = atClient.getCurrentAtSign()!.toAtsign();
    AtKey key = AtKey.fromString('$myAtsign:config.$namespace$atSign');
    AtValue v = await atClient.get(key, getRequestOptions: _gro);
    if (v.value == null) throw AtKeyNotFoundException('$key has no value');
    return AtEventConfig.fromJson(jsonDecode(v.value));
  }

  Future<void> logEvent(
    AtEventConfig config,
    Map<String, dynamic> json, {
    CompressionScheme compressionScheme = CompressionScheme.zlib,
    EncodingScheme encodingScheme = EncodingScheme.base2e15,
  }) async {
    eventStreamController.add((
      config,
      AtEventEnvelope(
        payload: jsonEncode(json),
        compressionScheme: compressionScheme,
        encodingScheme: encodingScheme,
      ),
    ));
    if (!eventLoggerRunning) {
      _eventLoggerDone = startEventLogger();
    }
  }

  Future<void> startEventLogger() async {
    eventLoggerRunning = true;
    await for (final tuple in eventStreamController.stream) {
      final AtEventConfig config = tuple.$1;
      final AtEventEnvelope envelope = tuple.$2;

      try {
        logger.finer(
          'Sending log to ${config.atSign} on ${config.topic}: ${envelope.payload}',
        );
        logger.info(
          'bytes: json: ${envelope.payload.length},'
          ' compressed and encoded: ${envelope.encodedCompressed.length}',
        );
        final AtKey key = AtKey.fromString(
          '${config.atSign}:${config.topic}${atClient.getCurrentAtSign()!}',
        )..metadata.namespaceAware = false;
        final NotificationResult sent = await notify(
          key,
          jsonEncode(envelope.toJson()),
          ttln: Duration(milliseconds: config.ttln),
          waitForFinalDeliveryStatus: false,
          checkForFinalDeliveryStatus: false,
        );
        sayIfSentLegacy(
          atClient,
          sent,
          peer: 'Events receiver ${config.atSign}',
        );
        final DateTime now = DateTime.now();
        if (sent.atClientException != null &&
            !now.isBefore(_sayDroppedEventFrom)) {
          _sayDroppedEventFrom = now.add(const Duration(minutes: 1));
          sentOrSaidWhy(
            logger,
            atClient,
            sent,
            what: 'event $key',
            peer: '${config.atSign}',
          );
        }
      } catch (e) {
        logger.severe('Error while sending ${envelope.payload} to $config');
      }
    }
  }

  /// Sends every event already logged, then stops the event logger, which
  /// takes no more events: [logEvent] throws after this.
  Future<void> closeEventLogger() async {
    unawaited(eventStreamController.close());
    await _eventLoggerDone;
  }
}

String _generateRandomString(int length) {
  const charset = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return List.generate(
    length,
    (_) => charset[Random().nextInt(charset.length)],
  ).join().toLowerCase();
}

class AtEventEnvelope {
  static final ZLibEncoder zlibEncoder = ZLibEncoder();
  static final ZLibDecoder zlibDecoder = ZLibDecoder();
  final String payload;
  final CompressionScheme compressionScheme;
  final EncodingScheme encodingScheme;

  AtEventEnvelope({
    required this.payload,
    required this.compressionScheme,
    required this.encodingScheme,
  });

  Map<String, dynamic> get atEventPayload => jsonDecode(payload);

  List<int>? _compressed;

  List<int> get compressed {
    if (_compressed != null) {
      return _compressed!;
    }
    switch (compressionScheme) {
      case CompressionScheme.zlib:
        return _compressed = zlibEncoder.encodeBytes(payload.codeUnits);
      case CompressionScheme.none:
        return _compressed = payload.codeUnits;
    }
  }

  String? _encodedCompressed;

  String get encodedCompressed {
    if (_encodedCompressed != null) {
      return _encodedCompressed!;
    }
    switch (encodingScheme) {
      case EncodingScheme.base2e15:
        return _encodedCompressed = Base2e15.encode(compressed);
      case EncodingScheme.base64:
        return _encodedCompressed = base64Encode(compressed);
    }
  }

  static List<int> decode({
    required String encodedCompressedPayload,
    required String encodingSchemeName,
  }) {
    final EncodingScheme encodingScheme;
    try {
      encodingScheme = EncodingScheme.values.byName(encodingSchemeName);
    } catch (e) {
      throw UnimplementedError(
        'Cannot decode - unknown encodingScheme "$encodingSchemeName"',
      );
    }
    switch (encodingScheme) {
      case EncodingScheme.base2e15:
        return Base2e15.decode(encodedCompressedPayload);
      case EncodingScheme.base64:
        return base64Decode(encodedCompressedPayload);
    }
  }

  static String decompress({
    required List<int> compressedPayload,
    required String compressionSchemeName,
  }) {
    final CompressionScheme compressionScheme;
    try {
      compressionScheme = CompressionScheme.values.byName(
        compressionSchemeName,
      );
    } catch (e) {
      throw UnimplementedError(
        'Unknown compressionScheme "$compressionSchemeName"',
      );
    }
    switch (compressionScheme) {
      case CompressionScheme.zlib:
        return String.fromCharCodes(zlibDecoder.decodeBytes(compressedPayload));
      case CompressionScheme.none:
        return String.fromCharCodes(compressedPayload);
    }
  }

  Map<String, dynamic> toJson() => {
    'cs': compressionScheme.name,
    'es': encodingScheme.name,
    'ecp': encodedCompressed,
  };

  factory AtEventEnvelope.fromJson(Map<String, dynamic> json) {
    String stringFromJson(String k) {
      try {
        return json[k] as String;
      } catch (e) {
        throw ArgumentError('Invalid event payload value for $k');
      }
    }

    final String compressionSchemeName = stringFromJson('cs');
    final String encodingSchemeName = stringFromJson('es');
    final String encodedCompressedPayload = stringFromJson('ecp');

    return AtEventEnvelope(
      payload: decompress(
        compressedPayload: decode(
          encodedCompressedPayload: encodedCompressedPayload,
          encodingSchemeName: encodingSchemeName,
        ),
        compressionSchemeName: compressionSchemeName,
      ),
      compressionScheme: CompressionScheme.values.byName(compressionSchemeName),
      encodingScheme: EncodingScheme.values.byName(encodingSchemeName),
    );
  }
}

enum CompressionScheme { none, zlib }

enum EncodingScheme { base64, base2e15 }

/// The topic [device] names itself in: [topic] with the device's name before
/// its last label, as `<rand>.events.logging.<device>.sshnp`. A topic of one
/// label has no device-named form and is returned as it is.
String deviceEventTopic(String topic, String device) {
  final int lastDot = topic.lastIndexOf('.');
  if (lastDot < 1) return topic;
  return '${topic.substring(0, lastDot)}.$device${topic.substring(lastDot)}';
}

/// The pattern an event key matches, in any case, when it is sent on [elc]'s
/// topic, or on the topic a device names itself in, the topic with the
/// device's name before its last label, as
/// `<rand>.events.logging.<device>.sshnp`; group 1 is that device's name as
/// sent. A topic of one label has no device-named form.
RegExp eventTopicsPattern(AtEventConfig elc) {
  final String topic = elc.topic;
  final int lastDot = topic.lastIndexOf('.');
  if (lastDot < 1) return RegExp('${_caseless(topic)}@');
  return RegExp(
    '${_caseless(topic.substring(0, lastDot))}'
    '\\.(?:($_deviceNameInAnyCase)\\.)?'
    '${_caseless(topic.substring(lastDot + 1))}@',
  );
}

/// [sshnpDeviceNameRegex] matching in any case.
final String _deviceNameInAnyCase =
    sshnpDeviceNameRegex.replaceAll('a-z', 'a-zA-Z');

/// [literal] as a pattern matching it in any case: each character, escaped,
/// or any of its forms as written, lower case and upper case.
String _caseless(String literal) => [
      for (final rune in literal.runes)
        _anyCaseOf(String.fromCharCode(rune)),
    ].join();

String _anyCaseOf(String char) {
  final forms = {char, char.toLowerCase(), char.toUpperCase()};
  return forms.length == 1
      ? RegExp.escape(char)
      : '(?:${forms.map(RegExp.escape).join('|')})';
}
