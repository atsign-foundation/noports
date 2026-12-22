import 'dart:async';

import 'package:at_client_cli/at_client_cli.dart';
import 'package:noports_core/utils.dart';
import 'package:noports_services/noports_services.dart';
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

/// The record could not be read in this run.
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

  /// Creates the exception.
  const StatusNotWritten(this.message);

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

/// The configuration record [configAtsign] shares with the endpoint
/// [settings] describe.
AtKey configRecordKeyOf(DaemonSettings settings, String configAtsign) =>
    configRecordKey(
      device: settings.device,
      atsign: settings.atsign,
      configAtsign: configAtsign,
    );

/// The status record the endpoint [settings] describe shares with
/// [configAtsign].
AtKey statusRecordKeyOf(DaemonSettings settings, String configAtsign) =>
    statusRecordKey(
      device: settings.device,
      atsign: settings.atsign,
      configAtsign: configAtsign,
    );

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
/// daemon's KEMs, namespace-key seeding on, and never legacy encryption,
/// whatever the daemon's `allow-legacy-encryption` says, because its only
/// write is the status, sealed to the config Atsign's key.
///
/// sshnpd always seeds, so atsc seeds with the same settings, never under
/// legacy encryption.
PostQuantumOptions recordStorePostQuantum(DaemonSettings settings) =>
    PostQuantumOptions(
      allowLegacyEncryption: false,
      kems: settings.kems,
      seedNamespaceKeys: true,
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

/// A [RecordStore] that reads the configuration record the config Atsign
/// shares and writes the status record shared with it through the
/// endpoint's atServer, remotely, with no sync.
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
      _client ??= await _bounded<AtClient>(_opener(settings));

  @override
  Future<ConfigFetch> readConfig(
    DaemonSettings settings,
    String configAtsign,
  ) async {
    try {
      final AtClient client = await _open(settings);
      // NOTE no bypassCache: the atServer's copy is used for as long as the
      // config Atsign's ttr lets it keep one.
      final AtValue value = await _bounded(client.get(
        configRecordKeyOf(settings, configAtsign),
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      ));
      final Object? text = value.value;
      return text is String ? ConfigText(text) : const NoConfigRecord();
    } on AtKeyNotFoundException {
      return const NoConfigRecord();
    } catch (e) {
      return RecordReadFailed(
        '$e',
        missingKey: e is NskeyPrivateUnavailableException,
      );
    }
  }

  Future<T> _bounded<T>(Future<T> work) => work.timeout(
        _timeout,
        onTimeout: () => throw TimeoutException(
          'no answer came within ${_timeout.inSeconds} seconds',
        ),
      );

  @override
  Future<void> writeStatus(
    DaemonSettings settings,
    String configAtsign,
    String text,
  ) async {
    final bool written;
    try {
      final AtClient client = await _open(settings);
      written = await _bounded(client.put(
        statusRecordKeyOf(settings, configAtsign),
        text,
        putRequestOptions: PutRequestOptions()
          ..shouldEncrypt = true
          ..useRemoteAtServer = true,
      ));
    } on NamespaceKeyUnavailableException catch (e) {
      throw StatusNotWritten('${e.atSign} has published no key for its status');
    } catch (e) {
      throw StatusNotWritten('$e');
    }
    if (!written) {
      throw const StatusNotWritten('the atServer did not store it');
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
