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

/// The config Atsign has shared no configuration with the endpoint.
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

/// The configuration record the config Atsign shares with the endpoint and the
/// notifications that it was written, the status record the endpoint shares
/// with the config Atsign, and the heartbeat the endpoint sends it.
abstract interface class RecordStore {
  /// Reads the configuration record of the endpoint [settings] describe. With
  /// [fresh] it asks the config Atsign's atServer for the record, instead of
  /// taking a copy the endpoint's atServer keeps.
  Future<ConfigFetch> readConfig(DaemonSettings settings, {bool fresh = false});

  /// Shares [text] as the status record of the endpoint [settings] describe,
  /// sealed to the most specific namespace key the config Atsign publishes for
  /// it, and never under legacy encryption. Answers why it was not shared, or
  /// null when it was.
  Future<String?> writeStatus(DaemonSettings settings, String text);

  /// Sends the config Atsign the heartbeat of the endpoint [settings]
  /// describe, an unencrypted, ephemeral notification whose value is
  /// [statusId], with no value when that is null; it sends nothing when that is
  /// no status id. Answers why it was not sent, or null when the endpoint's
  /// atServer took it.
  Future<String?> sendHeartbeat(DaemonSettings settings, String? statusId);

  /// Calls [onChange] each time the config Atsign's atServer says that the
  /// configuration record of the endpoint [settings] describe was written,
  /// until the store is closed; a run calls this once at most. [onChange] is
  /// a prompt to read the record, and is told nothing of what was written.
  /// Answers why the record is not watched, or null when it is.
  Future<String?> watchConfig(
    DaemonSettings settings,
    void Function() onChange,
  );

  /// Releases what the store holds open. A closed store is not used again.
  Future<void> close();
}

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
/// Seeding must stay on: without it at_client files the status's content key
/// at the level of the config Atsign's key, such as `fleet.atsc`, where the
/// atServer refuses an enrollment whose grant there is `<device>.fleet.atsc`.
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

/// How long [AtServerRecordStore] waits for the client to open, for each
/// record it reads or writes, and for the heartbeat it sends.
const Duration defaultRecordTimeout = Duration(seconds: 30);

/// How long [AtServerRecordStore.close] waits for the client's post-quantum
/// start-up to complete before it stops the client anyway.
const Duration defaultStartUpWait = Duration(seconds: 30);

/// A [RecordStore] that reads and watches the configuration record the config
/// Atsign shares, writes the status record shared with it and sends it the
/// heartbeat through the endpoint's atServer, remotely, with no sync.
final class AtServerRecordStore implements RecordStore {
  final ClientOpener _opener;
  final AtSignLogger _logger = AtSignLogger('atsc services');
  Future<AtClient>? _opening;
  AtClient? _client;
  StreamSubscription<AtNotification>? _watching;

  /// Creates a store whose client keeps its local files under
  /// [storagePath], waiting at most [defaultRecordTimeout] for each record
  /// and for the heartbeat, and [defaultStartUpWait] for the client's start-up
  /// when it closes. Only a test gives [opener].
  AtServerRecordStore({required String storagePath, ClientOpener? opener})
      : _opener = opener ?? clientOpener(storagePath);

  /// The store's client, whose open the first call starts and every call
  /// waits for with a bound of its own; an open that failed fails each call.
  Future<AtClient> _open(DaemonSettings settings) async =>
      _client = await _bounded<AtClient>(_opening ??= _opener(settings));

  @override
  Future<ConfigFetch> readConfig(
    DaemonSettings settings, {
    bool fresh = false,
  }) async {
    try {
      final AtClient client = await _open(settings);
      // NOTE no bypassCache unless fresh: the atServer's copy is used for as
      // long as the config Atsign's ttr lets it keep one. A notification can
      // arrive before that copy is replaced.
      final AtValue value = await _bounded(client.get(
        _configKey(settings),
        getRequestOptions: GetRequestOptions()
          ..useRemoteAtServer = true
          ..bypassCache = fresh,
      ));
      return switch (value.value) {
        final String text => ConfigText(text),
        null => const NoConfigRecord(),
        _ => const RecordReadFailed("the record's value is not text"),
      };
    } on AtKeyNotFoundException {
      return const NoConfigRecord();
    } catch (e) {
      return RecordReadFailed(
        '$e',
        missingKey: e is NskeyPrivateUnavailableException,
      );
    }
  }

  AtKey _configKey(DaemonSettings settings) => configRecordKey(
        device: settings.device,
        atsign: settings.atsign,
        configAtsign: settings.configAtsign,
      );

  Future<T> _bounded<T>(Future<T> work) => work.timeout(
        defaultRecordTimeout,
        onTimeout: () => throw TimeoutException(
          'no answer came within ${defaultRecordTimeout.inSeconds} seconds',
        ),
      );

  @override
  Future<String?> writeStatus(DaemonSettings settings, String text) async {
    try {
      final AtClient client = await _open(settings);
      final bool written = await _bounded(client.put(
        statusRecordKey(
          device: settings.device,
          atsign: settings.atsign,
          configAtsign: settings.configAtsign,
        ),
        text,
        putRequestOptions: PutRequestOptions()
          ..shouldEncrypt = true
          ..useRemoteAtServer = true,
      ));
      return written ? null : 'the atServer did not store it';
    } catch (e) {
      return '$e';
    }
  }

  @override
  Future<String?> sendHeartbeat(
    DaemonSettings settings,
    String? statusId,
  ) async {
    // NOTE both atServers can read the value: nothing but an id goes into it.
    if (statusId != null && !isStatusId(statusId)) {
      return 'the status has no well-formed id';
    }
    try {
      final AtClient client = await _open(settings);
      await _bounded(client.notificationService.send(
        to: settings.configAtsign.toAtsign(),
        idAndNamespace: heartbeatName(settings.device),
        body: statusId ?? '',
        shouldEncrypt: false,
        ephemeral: true,
        expiration: const Duration(minutes: 2),
      ));
      return null;
    } catch (e) {
      return '$e';
    }
  }

  @override
  Future<String?> watchConfig(
    DaemonSettings settings,
    void Function() onChange,
  ) async {
    final String name = _configKey(settings).toString();
    try {
      final AtClient client = await _open(settings);
      _watching = client.notificationService
          .subscribe(
        regex: '^${RegExp.escape(name)}\$',
        shouldDecrypt: false,
      )
          .listen((AtNotification n) {
        // NOTE the regex is matched against the key alone, so the sender is
        // checked here, and the key whole.
        if (n.key.toLowerCase() == name &&
            sameAtsign(n.from, settings.configAtsign)) {
          onChange();
        }
      });
      return null;
    } catch (e) {
      return '$e';
    }
  }

  /// Stops watching the configuration record, then stops the client once its
  /// start-up completes or the wait for that runs out. A client still opening
  /// when the last wait for it ran out is left to the exit that ends every
  /// `atsc services apply`.
  @override
  Future<void> close() async {
    await _watching?.cancel();
    final AtClient? client = _client;
    if (client == null) return;
    await _awaitStartUp(client);
    await client.stop();
  }

  Future<void> _awaitStartUp(AtClient client) async {
    if (client is! AtClientImpl) return;
    try {
      await client.pqBootstrap?.startupComplete.timeout(defaultStartUpWait);
    } on TimeoutException {
      _logger.warning(
        'The post-quantum start-up of the client had not completed within '
        '${defaultStartUpWait.inSeconds} seconds; the client was stopped anyway.',
      );
    }
  }
}
