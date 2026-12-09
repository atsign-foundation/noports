import 'dart:async';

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

/// The atServer could not be reached, or the record could not be read.
final class AtServerUnreachable extends ConfigFetch {
  /// Why.
  final String reason;

  /// Creates the outcome.
  const AtServerUnreachable(this.reason);
}

/// The endpoint's configuration and status records on its own atServer.
abstract interface class RecordStore {
  /// Reads the configuration record of the endpoint [settings] describe.
  Future<ConfigFetch> readConfig(DaemonSettings settings);

  /// Writes [text] as the status record of the endpoint [settings]
  /// describe; throws when it is not written.
  Future<void> writeStatus(DaemonSettings settings, String text);

  /// Releases what the store holds open.
  Future<void> close();
}

/// The configuration record of the endpoint [settings] describe.
AtKey configRecordKey(DaemonSettings settings) =>
    _selfKey('services_config', settings);

/// The status record of the endpoint [settings] describe.
AtKey statusRecordKey(DaemonSettings settings) =>
    _selfKey('services_status', settings);

AtKey _selfKey(String prefix, DaemonSettings settings) => AtKey()
  ..key = '$prefix.${settings.device}'
  ..namespace = DefaultArgs.namespace
  ..sharedBy = settings.atsign;

/// A [RecordStore] on the endpoint's atServer, read and written remotely,
/// with no sync.
final class AtServerRecordStore implements RecordStore {
  final String _storagePath;
  final Duration _timeout;
  AtClient? _client;

  /// Creates a store whose client keeps its local files under
  /// [storagePath], waiting at most [timeout] for each record.
  AtServerRecordStore({
    required String storagePath,
    Duration timeout = const Duration(seconds: 30),
  })  : _storagePath = storagePath,
        _timeout = timeout;

  Future<AtClient> _open(DaemonSettings settings) async =>
      _client ??= await createAtClientCli(
        atsign: settings.atsign,
        atKeysFilePath: settings.keysFile,
        passPhrase: settings.passPhrase ?? '',
        rootDomain: settings.rootServer,
        storagePath: _storagePath,
        namespace: DefaultArgs.namespace,
        appName: 'atsc.services',
        postQuantum: PostQuantumOptions(),
        atServiceFactory: ServiceFactoryWithNoOpSyncService(),
      );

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
      return AtServerUnreachable('$e');
    }
  }

  @override
  Future<void> writeStatus(DaemonSettings settings, String text) async {
    final AtClient client = await _open(settings);
    final bool written = await client
        .put(
          statusRecordKey(settings),
          text,
          putRequestOptions: PutRequestOptions()
            ..shouldEncrypt = true
            ..useRemoteAtServer = true,
        )
        .timeout(_timeout);
    if (!written) {
      throw StateError('the atServer did not store the status record');
    }
  }

  @override
  Future<void> close() async {
    await _client?.stop();
    _client = null;
  }
}
