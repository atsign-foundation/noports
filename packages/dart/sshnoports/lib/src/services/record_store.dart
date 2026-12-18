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
  /// describe; throws [StatusNotWritten] when it is not written.
  Future<void> writeStatus(DaemonSettings settings, String text);

  /// Releases what the store holds open.
  Future<void> close();
}

/// The configuration record of the endpoint [settings] describe.
AtKey configRecordKey(DaemonSettings settings) => AtKey()
  ..key = 'config'
  ..namespace = '${settings.device}.dev.fleet.atsc'
  ..sharedBy = settings.atsign;

String _statusNamespace(DaemonSettings settings) =>
    '${settings.device}.ctl.fleet.atsc';

/// The status record of the endpoint [settings] describe.
AtKey statusRecordKey(DaemonSettings settings) => AtKey()
  ..key = 'status'
  ..namespace = _statusNamespace(settings)
  ..sharedBy = settings.atsign;

bool _unreachable(Object e) =>
    e is SocketException ||
    e is TimeoutException ||
    e is AtTimeoutException ||
    e is ConnectionInvalidException ||
    e is SecondaryServerConnectivityException ||
    e is RootServerConnectivityException ||
    e is SecondaryNotFoundException;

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

/// The opener of [AtServerRecordStore]: a client of the endpoint's Atsign,
/// with the daemon's keys, atDirectory and post-quantum options, keeping its
/// files under [storagePath], made by [create].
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
          postQuantum: settings.postQuantum,
          atServiceFactory: ServiceFactoryWithNoOpSyncService(),
        );

/// How long [AtServerRecordStore] waits for the client to open, and for each
/// record it reads or writes.
const Duration defaultRecordTimeout = Duration(seconds: 30);

/// A [RecordStore] on the endpoint's atServer, read and written remotely,
/// with no sync.
final class AtServerRecordStore implements RecordStore {
  final ClientOpener _opener;
  final Duration _timeout;
  AtClient? _client;

  /// Creates a store whose client keeps its local files under
  /// [storagePath], waiting at most [timeout] for each record. Only a test
  /// gives [opener].
  AtServerRecordStore({
    required String storagePath,
    Duration timeout = defaultRecordTimeout,
    ClientOpener? opener,
  })  : _timeout = timeout,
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
              ..sealToNamespace = _statusNamespace(settings),
          )
          .timeout(_timeout);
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
    await _client?.stop();
    _client = null;
  }
}
