import 'dart:async';
import 'dart:io';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:noports_core/utils.dart';
import 'package:sshnoports/src/create_at_client_cli.dart';

import 'daemon_settings.dart';

/// What reading the configuration record gave.
sealed class ConfigFetch {
  const ConfigFetch();
}

/// The configuration record's text.
final class ConfigText extends ConfigFetch {
  /// The record's value.
  final String text;

  /// Wraps [text].
  const ConfigText(this.text);
}

/// The atServer holds no configuration record.
final class NoConfigRecord extends ConfigFetch {
  /// Creates the outcome.
  const NoConfigRecord();
}

/// The endpoint's atServer, or the atDirectory that names it, could not be
/// reached.
final class AtServerUnreachable extends ConfigFetch {
  /// Why.
  final String reason;

  /// Creates the outcome.
  const AtServerUnreachable(this.reason);
}

/// The endpoint's atServer answered, but could not reach the config Atsign's
/// atServer and held no copy of the record.
final class ConfigAtsignUnreachable extends ConfigFetch {
  /// The config Atsign whose atServer could not be reached.
  final String configAtsign;

  /// Why, as the endpoint's atServer said it.
  final String reason;

  /// Creates the outcome.
  const ConfigAtsignUnreachable(this.configAtsign, this.reason);
}

/// The endpoint's atServer gave no answer within [bound] while the
/// configuration record [configAtsign] shares was read: what atsc saw, which
/// says nothing of whether either atServer is down.
final class NoAnswerInTime extends ConfigFetch {
  /// The endpoint's Atsign.
  final String atsign;

  /// The config Atsign whose configuration record was read.
  final String configAtsign;

  /// How long the read waited.
  final Duration bound;

  /// Creates the outcome.
  const NoAnswerInTime(this.atsign, this.configAtsign, this.bound);

  /// What atsc saw, as one sentence with no full stop.
  String get message => _noAnswer(
        atsign,
        bound,
        'the configuration $configAtsign shares was read',
      );
}

String _noAnswer(String atsign, Duration bound, String during) =>
    "$atsign's atServer gave no answer within ${bound.inSeconds} seconds"
    ' while $during';

/// The record could not be read for another reason, such as the keys, the
/// authentication or the decryption.
final class RecordReadFailed extends ConfigFetch {
  /// What failed.
  final String reason;

  /// Whether the cause was that the endpoint's enrollment does not hold the
  /// key the record is sealed with.
  final bool missingKey;

  /// Creates the outcome.
  const RecordReadFailed(this.reason, {this.missingKey = false});
}

/// The status record was not written.
final class StatusNotWritten implements Exception {
  /// What failed.
  final String message;

  /// Whether the atServer could not be reached.
  final bool unreachable;

  /// Creates the exception.
  const StatusNotWritten(this.message, {required this.unreachable});

  @override
  String toString() => message;
}

/// The configuration record the config Atsign shares with the endpoint, and
/// the status record the endpoint shares with the config Atsign.
abstract interface class RecordStore {
  /// Reads the configuration record [configAtsign] shares with the endpoint
  /// [settings] describe.
  Future<ConfigFetch> readConfig(DaemonSettings settings, String configAtsign);

  /// Shares [text] with [configAtsign] as the status record of the endpoint
  /// [settings] describe, sealed to the most specific namespace key
  /// [configAtsign] publishes for it; throws [StatusNotWritten] when it is
  /// not written, and never writes it under legacy encryption.
  Future<void> writeStatus(
    DaemonSettings settings,
    String configAtsign,
    String text,
  );

  /// Releases what the store holds open.
  Future<void> close();
}

String _namespace(String device) => '$device.fleet.atsc';

AtKey _configKey(String device, String atsign, String configAtsign) => AtKey()
  ..key = 'config'
  ..namespace = _namespace(device)
  ..sharedWith = atsign
  ..sharedBy = configAtsign;

AtKey _statusKey(String device, String atsign, String configAtsign) => AtKey()
  ..key = 'status'
  ..namespace = _namespace(device)
  ..sharedWith = configAtsign
  ..sharedBy = atsign;

/// The records NoPorts reads or writes, by the word for each one's role, as
/// the key of the record of a device on an Atsign with a config Atsign.
const Map<String,
        AtKey Function(String device, String atsign, String configAtsign)>
    _recordKeysByRole = {
  'config': _configKey,
  'status': _statusKey,
};

/// The configuration record [configAtsign] shares with the endpoint
/// [settings] describe.
AtKey configRecordKey(DaemonSettings settings, String configAtsign) =>
    _configKey(settings.device, settings.atsign, configAtsign);

/// The status record the endpoint [settings] describe shares with
/// [configAtsign].
AtKey statusRecordKey(DaemonSettings settings, String configAtsign) =>
    _statusKey(settings.device, settings.atsign, configAtsign);

/// The device placeholder in the lines of [recordLines].
const String devicePlaceholder = '<device>';

/// The Atsign placeholder in the lines of [recordLines].
const String atsignPlaceholder = '<atsign>';

/// The config Atsign placeholder in the lines of [recordLines].
const String configPlaceholder = '<config>';

/// One line, `<role> <key>`, for each record NoPorts reads or writes, with
/// [devicePlaceholder], [atsignPlaceholder] and [configPlaceholder] for the
/// device, the Atsign and the config Atsign.
List<String> recordLines() => [
      for (final MapEntry(key: role, value: keyOf)
          in _recordKeysByRole.entries)
        '$role '
            '${keyOf(devicePlaceholder, atsignPlaceholder, configPlaceholder)}',
    ];

bool _unreachable(Object e) => e is SocketException || isTransportFailure(e);

/// What the endpoint's atServer says, in its answer to a lookup, when it
/// could not reach [configAtsign]'s atServer: on connecting, or on a
/// connection that closed or went silent.
List<String> _configAtsignUnreachableText(String configAtsign) => [
      'Connection failed to $configAtsign :',
      'remote secondary $configAtsign at ',
    ];

bool _configAtsignUnreachable(Object e, String configAtsign) =>
    e is AtException &&
    _configAtsignUnreachableText(configAtsign).any(e.message.contains);

/// Opens a client for the endpoint [settings] describe.
typedef ClientOpener = Future<AtClient> Function(DaemonSettings settings);

/// Creates a client as [createAtClientCli] does.
typedef ClientCreator = Future<AtClient> Function({
  required String atsign,
  required String atKeysFilePath,
  String? passPhrase,
  required AtServiceFactory atServiceFactory,
  required String storagePath,
  required String namespace,
  required String appName,
  required PostQuantumOptions postQuantum,
  String rootDomain,
  Duration onlineBudget,
});

/// The post-quantum options the `atsc services` client opens with: the
/// daemon's options, namespace-key seeding included, but never legacy
/// encryption, whatever the daemon's `allow-legacy-encryption` says, because
/// its only write is the status, sealed to the config Atsign's key.
///
/// Seeding is what lets the client file the status's content key at the
/// device's own namespace; the first key there is the one published before
/// the device was approved, so seeding finds it and mints none there.
PostQuantumOptions recordStorePostQuantum(DaemonSettings settings) {
  final PostQuantumOptions daemon = settings.postQuantum;
  return PostQuantumOptions(
    allowLegacyEncryption: false,
    kems: daemon.kems,
    seedNamespaceKeys: daemon.seedNamespaceKeys,
  );
}

/// The opener of [AtServerRecordStore]: a client of the endpoint's Atsign,
/// with the daemon's keys, atDirectory and KEMs, and with legacy encryption
/// off ([recordStorePostQuantum]), keeping its files under [storagePath],
/// made by [create].
ClientOpener clientOpener(
  String storagePath, {
  ClientCreator create = createAtClientCli,
}) =>
    (settings) => create(
          atsign: settings.atsign,
          atKeysFilePath: settings.keysFile,
          passPhrase: settings.passPhrase ?? '',
          rootDomain: settings.rootServer,
          storagePath: storagePath,
          namespace: DefaultArgs.namespace,
          appName: 'atsc.services',
          postQuantum: recordStorePostQuantum(settings),
          atServiceFactory: ServiceFactoryWithNoOpSyncService(),
        );

/// How long [AtServerRecordStore] waits for the client to open, and for each
/// record it reads or writes.
const Duration defaultRecordTimeout = Duration(seconds: 30);

/// How long [AtServerRecordStore.close] waits for the client's post-quantum
/// start-up to complete before it stops the client anyway.
const Duration defaultStartUpWait = Duration(seconds: 30);

/// The completion of [client]'s post-quantum start-up, or null when it has
/// none to wait for.
typedef StartUpOf = Future<void>? Function(AtClient client);

Future<void>? _startUpOf(AtClient client) =>
    client is AtClientImpl ? client.pqBootstrap?.startupComplete : null;

/// A [RecordStore] on the endpoint's atServer, read and written remotely,
/// with no sync.
final class AtServerRecordStore implements RecordStore {
  final ClientOpener _opener;
  final Duration _timeout;
  final Duration _startUpWait;
  final StartUpOf _startUpOfClient;
  final AtSignLogger _logger = AtSignLogger('atsc services');
  AtClient? _client;

  /// Creates a store whose client keeps its local files under
  /// [storagePath], waiting at most [timeout] for each record and
  /// [startUpWait] for the client's start-up when it closes. Only a test
  /// gives [opener], [startUpWait] or [startUpOf].
  AtServerRecordStore({
    required String storagePath,
    Duration timeout = defaultRecordTimeout,
    Duration startUpWait = defaultStartUpWait,
    ClientOpener? opener,
    StartUpOf startUpOf = _startUpOf,
  })  : _timeout = timeout,
        _startUpWait = startUpWait,
        _startUpOfClient = startUpOf,
        _opener = opener ?? clientOpener(storagePath);

  Future<AtClient> _open(DaemonSettings settings) async =>
      _client ??= await _opener(settings).timeout(_timeout);

  @override
  Future<ConfigFetch> readConfig(
    DaemonSettings settings,
    String configAtsign,
  ) async {
    final AtClient client;
    try {
      client = await _open(settings);
    } catch (e) {
      return _readFailure(e, configAtsign);
    }
    try {
      // NOTE no bypassCache: the atServer's copy is used for as long as the
      // config Atsign's ttr lets it keep one.
      final AtValue value = await client
          .get(
            configRecordKey(settings, configAtsign),
            getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
          )
          .timeout(_timeout);
      final Object? text = value.value;
      return text is String ? ConfigText(text) : const NoConfigRecord();
    } on AtKeyNotFoundException {
      return const NoConfigRecord();
    } on TimeoutException {
      return NoAnswerInTime(settings.atsign, configAtsign, _timeout);
    } catch (e) {
      return _readFailure(e, configAtsign);
    }
  }

  ConfigFetch _readFailure(Object e, String configAtsign) {
    if (_configAtsignUnreachable(e, configAtsign)) {
      return ConfigAtsignUnreachable(configAtsign, '$e');
    }
    return _unreachable(e)
        ? AtServerUnreachable('$e')
        : RecordReadFailed(
            '$e',
            missingKey: e is NskeyPrivateUnavailableException,
          );
  }

  @override
  Future<void> writeStatus(
    DaemonSettings settings,
    String configAtsign,
    String text,
  ) async {
    final AtClient client;
    try {
      client = await _open(settings);
    } catch (e) {
      throw StatusNotWritten('$e', unreachable: _unreachable(e));
    }
    final bool written;
    try {
      written = await client
          .put(
            statusRecordKey(settings, configAtsign),
            text,
            putRequestOptions: PutRequestOptions()
              ..shouldEncrypt = true
              ..useRemoteAtServer = true,
          )
          .timeout(_timeout);
    } on NamespaceKeyUnavailableException {
      throw StatusNotWritten(
        '$configAtsign has published no key for its status',
        unreachable: false,
      );
    } on TimeoutException {
      throw StatusNotWritten(
        _noAnswer(settings.atsign, _timeout, 'the status was shared'),
        unreachable: false,
      );
    } catch (e) {
      throw StatusNotWritten('$e', unreachable: _unreachable(e));
    }
    if (!written) {
      throw const StatusNotWritten(
        'the atServer did not store it',
        unreachable: false,
      );
    }
  }

  @override
  Future<void> close() async {
    final AtClient? client = _client;
    if (client == null) return;
    await _awaitStartUp(client);
    await client.stop();
    _client = null;
  }

  Future<void> _awaitStartUp(AtClient client) async {
    final Future<void>? startUp = _startUpOfClient(client);
    if (startUp == null) return;
    try {
      await startUp.timeout(_startUpWait);
    } on TimeoutException {
      _logger.warning(
        'The post-quantum start-up of the client had not completed within '
        '${_startUpWait.inSeconds} seconds; the client was stopped anyway.',
      );
    }
  }
}
