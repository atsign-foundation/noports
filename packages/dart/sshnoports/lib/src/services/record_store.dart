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

/// The atServer, or the atDirectory that names it, could not be reached.
final class AtServerUnreachable extends ConfigFetch {
  /// Why.
  final String reason;

  /// Creates the outcome.
  const AtServerUnreachable(this.reason);
}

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

/// The endpoint's configuration and status records on its own atServer.
abstract interface class RecordStore {
  /// Reads the configuration record of the endpoint [settings] describe.
  Future<ConfigFetch> readConfig(DaemonSettings settings);

  /// Writes [text] as the status record of the endpoint [settings]
  /// describe, sealed to the namespace key published at
  /// `<device>.ctl.fleet.atsc`; throws [StatusNotWritten] when it is not
  /// written, and never writes it under legacy encryption.
  Future<void> writeStatus(DaemonSettings settings, String text);

  /// Releases what the store holds open.
  Future<void> close();
}

AtKey _configKey(String device, String atsign) => AtKey()
  ..key = 'config'
  ..namespace = '$device.dev.fleet.atsc'
  ..sharedBy = atsign;

String _statusNamespace(String device) => '$device.ctl.fleet.atsc';

AtKey _statusKey(String device, String atsign) => AtKey()
  ..key = 'status'
  ..namespace = _statusNamespace(device)
  ..sharedBy = atsign;

/// The records NoPorts reads or writes, by the word for each one's role, as
/// the key of the record of a device on an Atsign.
const Map<String, AtKey Function(String device, String atsign)>
    _recordKeysByRole = {
  'config': _configKey,
  'status': _statusKey,
};

/// The configuration record of the endpoint [settings] describe.
AtKey configRecordKey(DaemonSettings settings) =>
    _configKey(settings.device, settings.atsign);

/// The status record of the endpoint [settings] describe.
AtKey statusRecordKey(DaemonSettings settings) =>
    _statusKey(settings.device, settings.atsign);

/// The device placeholder in the lines of [recordLines].
const String devicePlaceholder = '<device>';

/// The Atsign placeholder in the lines of [recordLines].
const String atsignPlaceholder = '<atsign>';

/// One line, `<role> <key>`, for each record NoPorts reads or writes, with
/// [devicePlaceholder] and [atsignPlaceholder] for the device and Atsign.
List<String> recordLines() => [
      for (final MapEntry<String, AtKey Function(String, String)> record
          in _recordKeysByRole.entries)
        '${record.key} ${record.value(devicePlaceholder, atsignPlaceholder)}',
    ];

bool _unreachable(Object e) => e is SocketException || isTransportFailure(e);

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
/// daemon's KEMs, and never legacy encryption, whatever the daemon's
/// `allow-legacy-encryption` says, because its only write is sealed to the
/// status namespace's key, and no namespace-key seeding, so that a missing
/// status key fails the write at once instead of being minted here.
PostQuantumOptions recordStorePostQuantum(DaemonSettings settings) =>
    PostQuantumOptions(
      allowLegacyEncryption: false,
      kems: settings.kems,
      seedNamespaceKeys: false,
    );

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
  Future<ConfigFetch> readConfig(DaemonSettings settings) async {
    try {
      final AtClient client = await _open(settings);
      final AtValue value = await client
          .get(
            configRecordKey(settings),
            getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
          )
          .timeout(_timeout);
      final Object? text = value.value;
      return text is String ? ConfigText(text) : const NoConfigRecord();
    } on AtKeyNotFoundException {
      return const NoConfigRecord();
    } catch (e) {
      return _unreachable(e)
          ? AtServerUnreachable('$e')
          : RecordReadFailed(
              '$e',
              missingKey: e is NskeyPrivateUnavailableException,
            );
    }
  }

  @override
  Future<void> writeStatus(DaemonSettings settings, String text) async {
    final bool written;
    try {
      final AtClient client = await _open(settings);
      written = await client
          .put(
            statusRecordKey(settings),
            text,
            putRequestOptions: PutRequestOptions()
              ..shouldEncrypt = true
              ..useRemoteAtServer = true
              ..sealToNamespace = _statusNamespace(settings.device),
          )
          .timeout(_timeout);
    } on NamespaceKeyUnavailableException {
      throw StatusNotWritten(
        'there is no key at ${_statusNamespace(settings.device)}, and Control'
        ' Center publishes it when it approves the device',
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
