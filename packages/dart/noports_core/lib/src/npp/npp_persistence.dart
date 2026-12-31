import 'dart:convert';
import 'dart:io';

import 'package:at_client/at_client.dart';
import 'package:meta/meta.dart';

import 'package:noports_core/src/common/post_quantum.dart'
    show unaskedSendProvider;
import 'package:noports_core/src/common/validation_utils.dart';

import './models.dart';
import './npp_cache.dart';
import './npp_operation_hooks.dart';

final AtSignLogger _logger = AtSignLogger('npp');

/// The logger the rule loaders and hooks write to.
@visibleForTesting
AtSignLogger get nppPersistenceLogger => _logger;

/// Thrown by [nppCacheFromAtServer] and [nppCacheFromFiles] when a stored
/// rule could not be read, so that npp does not start on part of its policy.
class NppRulesUnreadableException implements Exception {
  /// Each rule not read: its stored name (the full atKey a delete takes, or
  /// the file's path) and the read's own error as cause, or null when it had
  /// no value.
  final List<({String storedName, Object? cause})> unread;

  /// An exception for the rules in [unread].
  NppRulesUnreadableException(this.unread);

  @override
  String toString() => [
    for (final (:storedName, :cause) in unread)
      '$storedName: ${cause == null ? 'no value' : _messageOf(cause)}',
  ].join('\n');
}

/// Why a stored rule will never load as it is.
enum NppNotLoadedReason {
  /// The stored value is not JSON, not a rule of its kind, or is stored
  /// under a name other than its id.
  notParsed,

  /// The rule clashes with one already loaded.
  duplicate,

  /// The rule names a rule that is not loaded.
  namesMissing,
}

/// A stored rule a load found but will never load as it is.
class NppRuleNotLoaded {
  /// The full atKey a delete takes, or the rule's file path.
  final String storedName;

  /// Why the rule did not load.
  final NppNotLoadedReason reason;

  /// What failed, for people: what did not parse, which rule it duplicates,
  /// or what it names that is not loaded.
  final String why;

  /// The rule's id when it parsed; null for a rule that did not parse. A
  /// manager deletes a [NppNotLoadedReason.namesMissing] rule by it. A
  /// [NppNotLoadedReason.duplicate] is not in the cache, so a manager's delete
  /// by id does not reach it; it is removed by its [storedName].
  final String? id;

  /// A rule at [storedName] that did not load, for [reason].
  NppRuleNotLoaded({
    required this.storedName,
    required this.reason,
    required this.why,
    this.id,
  });

  @override
  String toString() => '$storedName: $why';
}

/// What a load returns: the cache, and what it found but did not load.
class NppLoad {
  /// Every stored rule npp can use.
  final NppCache cache;

  /// Each stored rule the load found that will never load as it is.
  final List<NppRuleNotLoaded> notLoaded;

  /// A load of [cache] that did not load [notLoaded].
  NppLoad({required this.cache, required List<NppRuleNotLoaded> notLoaded})
    : notLoaded = List.unmodifiable(notLoaded);
}

/// The text of [error]: an at_client exception's message, else its string
/// without a leading `Exception: `.
String _messageOf(Object error) {
  if (error is AtException) return error.message;
  final String text = '$error';
  return text.startsWith('Exception: ') ? text.substring(11) : text;
}

/// A stored value that is not a rule of its kind.
class _NotParsed implements Exception {
  final String why;

  _NotParsed(this.why);
}

/// How each kind of rule is read from its JSON, by the kind its key or file
/// name ends with.
final Map<String, PolicyEntry Function(Map<String, dynamic>)> _parsers = {
  'client': Client.fromJson,
  'client_group': ClientGroup.fromJson,
  'client_group_member': ClientGroupMember.fromJson,
  'daemon': Daemon.fromJson,
  'service': Service.fromJson,
  'service_acl': ServiceACL.fromJson,
};

/// Whether [name], the part of a stored rule's key or file name before its
/// kind, is the id in [json]. [folded] compares them folded, as atServer
/// keys are; file names are compared as they are, as the delete hook names
/// the file.
bool _carriesId(
  String name,
  Map<String, dynamic> json, {
  required bool folded,
}) {
  final Object? id = json['id'];
  if (id is! String) {
    return false;
  }
  return folded ? id.toLowerCase() == name.toLowerCase() : id == name;
}

/// The rule of [kind] in [text], which is stored under [name].
///
/// Throws [_NotParsed] when [text] is not JSON, is not a rule of [kind], or
/// does not carry [name] as its id.
PolicyEntry _parseRule(
  String kind,
  String name,
  String text, {
  required bool folded,
}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException catch (e) {
    throw _NotParsed('it is not JSON: ${e.message}');
  }
  if (decoded is! Map<String, dynamic>) {
    throw _NotParsed('it is not a JSON object');
  }
  if (!_carriesId(name, decoded, folded: folded)) {
    throw _NotParsed(
      'its ${folded ? 'key' : 'name'} does not carry its id ${decoded['id']}',
    );
  }
  try {
    return _parsers[kind]!(decoded);
  } catch (e) {
    throw _NotParsed(
      'it is not a $kind: ${e is FormatException ? e.message : e}',
    );
  }
}

/// Puts [rule] into [cache], which throws when it clashes with one there.
void _putRule(NppCache cache, PolicyEntry rule) {
  switch (rule) {
    case ClientGroupMember():
      cache.putClientGroupMember(rule);
      _logger.finer(
        'Loaded ClientGroupMember into cache: id=${rule.id}, clientId=${rule.clientId}, clientGroupId=${rule.clientGroupId}',
      );
    case ClientGroup():
      cache.putClientGroup(rule);
      _logger.finer(
        'Loaded ClientGroup into cache: id=${rule.id}, name=${rule.name}',
      );
    case Client():
      cache.putClient(rule);
      _logger.finer(
        'Loaded Client into cache: id=${rule.id}, atSign=${rule.atSign}, name=${rule.name}',
      );
    case Daemon():
      cache.putDaemon(rule);
      _logger.finer(
        'Loaded Daemon into cache: id=${rule.id}, atSign=${rule.atSign}',
      );
    case ServiceACL():
      cache.putServiceACL(rule);
      _logger.finer(
        'Loaded ServiceACL into cache: id=${rule.id}, serviceId=${rule.serviceId}, clientGroupId=${rule.clientGroupId}, permitOpen=${rule.permitOpen}',
      );
    case Service():
      cache.putService(rule);
      _logger.finer(
        'Loaded Service into cache: id=${rule.id}, daemonId=${rule.daemonId}, deviceName=${rule.deviceName}, deviceGroupName=${rule.deviceGroupName}',
      );
    default:
      throw StateError('Not a rule of a known kind: ${rule.runtimeType}');
  }
}

/// The parse and put steps of loading one fetched rule, shared by both
/// loaders: puts the rule of [kind] in [text], stored as [storedName] under
/// [name], into [cache] and notes its stored name in [storedNames], or adds
/// it to [notLoaded].
void _load(
  NppCache cache,
  List<NppRuleNotLoaded> notLoaded,
  Map<PolicyEntry, String> storedNames, {
  required String kind,
  required String name,
  required String storedName,
  required String text,
  required bool folded,
}) {
  final PolicyEntry rule;
  try {
    rule = _parseRule(kind, name, text, folded: folded);
  } on _NotParsed catch (e) {
    _logger.warning('Not loading $storedName: ${e.why}');
    notLoaded.add(
      NppRuleNotLoaded(
        storedName: storedName,
        reason: NppNotLoadedReason.notParsed,
        why: e.why,
      ),
    );
    return;
  }
  try {
    _putRule(cache, rule);
    storedNames[rule] = storedName;
  } catch (e) {
    final String why = _messageOf(e);
    _logger.warning('Not loading $storedName: $why');
    notLoaded.add(
      NppRuleNotLoaded(
        storedName: storedName,
        reason: NppNotLoadedReason.duplicate,
        why: why,
        id: rule.id,
      ),
    );
  }
}

/// Throws [NppRulesUnreadableException] for [unread] when it holds a rule,
/// after logging each at severe.
void _throwIfUnread(List<({String storedName, Object? cause})> unread) {
  if (unread.isEmpty) return;
  for (final (:storedName, :cause) in unread) {
    _logger.severe(
      'Could not read $storedName: '
      '${cause == null ? 'no value' : _messageOf(cause)}',
    );
  }
  throw NppRulesUnreadableException(unread);
}

/// Removes from [nppCache] each rule naming a rule it doesn't hold, with a
/// warning for each naming the [noun] (`key` or `file`) that [storedNames]
/// gives for it: the one its pre-delete hook removes. Returns each rule
/// removed.
List<NppRuleNotLoaded> _removeRulesNamingMissing(
  NppCache nppCache,
  String noun,
  Map<PolicyEntry, String> storedNames,
) {
  final List<NppRuleNotLoaded> removed = [];
  for (final (kind, rule, missing) in nppCache.removeRulesNamingMissing()) {
    final String place = storedNames[rule]!;
    _logger.warning(
      'Not loading $kind with id ${rule.id}: it names '
      '${missing.join(' and ')}, which is not loaded. It is still stored, as '
      "the $noun $place; delete it through npp's manager RPC, or delete that "
      '$noun, to stop this warning.',
    );
    removed.add(
      NppRuleNotLoaded(
        storedName: place,
        reason: NppNotLoadedReason.namesMissing,
        why: 'it names ${missing.join(' and ')}, which is not loaded',
        id: rule.id,
      ),
    );
  }
  return removed;
}

/// Whether the atServer holds no record under [atKey]. A read of a record that
/// is held but cannot be opened also throws [AtKeyNotFoundException] when a
/// key needed to open it is missing, so only the atServer's own miss on the
/// metadata, which opens nothing, counts.
Future<bool> _goneFromAtServer(AtClient atClient, AtKey atKey) async {
  try {
    await atClient.getMeta(
      atKey,
      getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
    );
    return false;
  } on AtKeyNotFoundException {
    return true;
  } catch (_) {
    return false;
  }
}

/// Generate policy cache by fetching AtKeys from the atServer.
/// 1) *.client.policy_v2.sshnp --> a client (e.g. "@alice", "Alice")
/// 2) *.client_group.policy_v2.sshnp --> a client group (e.g. client.id, "Atsign Engineers")
/// 3) *.client_group_member.policy_v2.sshnp --> maps client to a client group (e.g. client.id, client_group.id)
/// 4) *.daemon.policy_v2.sshnp --> a daemon (e.g. "@device")
/// 5) *.service.policy_v2.sshnp --> a device (e.g. daemon.id, "deviceName")
/// 6) *.service_acl.policy_v2.sshnp --> a service ACL (e.g. service.id, client_group.id, "localhost:22")
///
/// Returns the cache with each stored rule it found but will never load.
/// Throws [NppRulesUnreadableException], with no cache, when any stored rule
/// could not be read; a rule deleted after the listing is not one. Walks the
/// listing sorted by stored name, so which of two rules that clash loads does
/// not depend on the order the atServer lists them in.
Future<NppLoad> nppCacheFromAtServer({
  // assuming that this is an authenticated atClient which has AtKeys that we need to go out and fetch.
  required final AtClient atClient,
  required final String baseNamespace,
  required final String domainNamespace,
}) async {
  if (atClient.getCurrentAtSign() == null) {
    throw Exception(
      'atClient.getCurrentAtSign() is null. '
      'Be sure to authenticate atClient before passing it into this '
      'function.',
    );
  }

  final NppCache nppCache = NppCache();
  final List<NppRuleNotLoaded> notLoaded = [];
  final List<({String storedName, Object? cause})> unread = [];
  final Map<PolicyEntry, String> storedNames = {};
  // Fetch all policy-related AtKeys in a single call
  final String allPolicyRegex =
      r'.*\.'
      '$domainNamespace'
      r'\.'
      '$baseNamespace';

  final List<AtKey> allPolicyAtKeys = [
    ...await atClient.getAtKeys(
      sharedBy: atClient.getCurrentAtSign(),
      useRemoteAtServer: true,
      regex: allPolicyRegex,
    ),
  ]..sort((a, b) => a.toString().compareTo(b.toString()));

  _logger.info('Found ${allPolicyAtKeys.length} policy AtKeys from atServer');

  for (final AtKey atKey in allPolicyAtKeys) {
    final String storedName = atKey.toString();
    if (!sameAtsign(atKey.sharedBy, atClient.getCurrentAtSign()) ||
        atKey.sharedWith != null ||
        atKey.metadata.isPublic) {
      _logger.warning(
        'Not loading $storedName: npp loads only keys the policy '
        'atSign owns, unshared',
      );
      continue;
    }
    final String keyValue = atKey.key;
    if (keyValue.isEmpty) {
      _logger.warning('AtKey has null or empty key: $storedName');
      continue;
    }

    final List<String> keyParts = keyValue.split('.');
    if (keyParts.length < 2) {
      _logger.warning('AtKey has unexpected key format: $storedName');
      continue;
    }

    final String entityType = keyParts[keyParts.length - 2]; // e.g. "client"
    if (!_parsers.containsKey(entityType)) {
      _logger.warning(
        'Skipping atKey with unrecognized entity type: $entityType (atKey: $storedName)',
      );
      continue;
    }

    _logger.finer('Processing AtKey: $storedName, entityType: $entityType');

    final AtValue atValue;
    try {
      atValue = await atClient.get(
        atKey,
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      );
    } on AtKeyNotFoundException catch (e) {
      if (await _goneFromAtServer(atClient, atKey)) {
        _logger.info('Not loading $storedName: it was deleted after listing');
      } else {
        unread.add((storedName: storedName, cause: e));
      }
      continue;
    } catch (e) {
      unread.add((storedName: storedName, cause: e));
      continue;
    }

    final Object? value = atValue.value;
    if (value == null || value == '') {
      unread.add((storedName: storedName, cause: null));
      continue;
    }

    _load(
      nppCache,
      notLoaded,
      storedNames,
      kind: entityType,
      name: keyParts.sublist(0, keyParts.length - 2).join('.'),
      storedName: storedName,
      text: '$value',
      folded: true,
    );
  }

  _throwIfUnread(unread);

  notLoaded.addAll(
    _removeRulesNamingMissing(nppCache, 'key', storedNames),
  );
  _logger.info('Loaded ${nppCache.clients.length} Clients into cache');
  _logger.info(
    'Loaded ${nppCache.clientGroups.length} ClientGroups into cache',
  );
  _logger.info(
    'Loaded ${nppCache.clientGroupMembers.length} ClientGroupMembers into cache',
  );
  _logger.info('Loaded ${nppCache.daemons.length} Daemons into cache');
  _logger.info('Loaded ${nppCache.services.length} Services into cache');
  _logger.info('Loaded ${nppCache.serviceACLs.length} ServiceACLs into cache');

  return NppLoad(cache: nppCache, notLoaded: notLoaded);
}

/// Generate policy cache by fetching JSON files from a directory.
/// directoryPath ideally should be ~/.atsign/npp/<@atsign>/*.json
/// 1) *_client.json
/// 2) *_client_group.json
/// 3) *_client_group_member.json
/// 4) *_daemon.json
/// 5) *_service.json
/// 6) *_service_acl.json
///
/// Returns the cache with each rule file it found but will never load.
/// Throws [NppRulesUnreadableException], with no cache, when any rule file
/// could not be read; a file deleted after the listing is not one. Walks the
/// listing sorted by path, so which of two rules that clash loads does not
/// depend on the order the file system lists them in.
Future<NppLoad> nppCacheFromFiles({
  required Directory
  policyDirectory, // directory path where JSON files are stored e.g. "~/.atsign/npp/@jeremy"
}) async {
  final NppCache nppCache = NppCache();
  final List<NppRuleNotLoaded> notLoaded = [];
  final List<({String storedName, Object? cause})> unread = [];
  final Map<PolicyEntry, String> storedNames = {};
  if (!(await policyDirectory.exists())) {
    _logger.info(
      'Directory $policyDirectory does not exist. Returning an empty NppCache()',
    );
    return NppLoad(cache: nppCache, notLoaded: notLoaded);
  }

  final List<FileSystemEntity> files = [...policyDirectory.listSync()]
    ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isEmpty) {
    _logger.info(
      'No files found in directory $policyDirectory. Starting with empty NppCache()',
    );
  } else {
    _logger.info('Found ${files.length} files in directory $policyDirectory');
  }
  for (final FileSystemEntity file in files) {
    _logger.finer('Processing file: ${file.path}');
    _logger.finer('File type: ${file.runtimeType}');
    if (file is! File) {
      _logger.finer('Skipping non-file entity: ${file.path}');
      continue;
    }
    if (!file.path.endsWith('.json')) {
      _logger.finer('Skipping non-JSON file: ${file.path}');
      continue;
    }
    final String fileName = file.uri.pathSegments.last;

    final String? kind = _parsers.keys
        .where((kind) => fileName.endsWith('_$kind.json'))
        .firstOrNull;
    if (kind == null) {
      _logger.finer('Skipping file with unrecognized suffix: $fileName');
      continue;
    }

    _logger.finer('Reading JSON file: $fileName');
    final List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } on PathNotFoundException {
      _logger.info('Not loading ${file.path}: it was deleted after listing');
      continue;
    } catch (e) {
      unread.add((storedName: file.path, cause: e));
      continue;
    }

    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException catch (e) {
      final String why = 'it is not UTF-8 text: ${e.message}';
      _logger.warning('Not loading ${file.path}: $why');
      notLoaded.add(
        NppRuleNotLoaded(
          storedName: file.path,
          reason: NppNotLoadedReason.notParsed,
          why: why,
        ),
      );
      continue;
    }

    _load(
      nppCache,
      notLoaded,
      storedNames,
      kind: kind,
      name: fileName.substring(0, fileName.length - '_$kind.json'.length),
      storedName: file.path,
      text: text,
      folded: false,
    );
  }

  _throwIfUnread(unread);

  notLoaded.addAll(
    _removeRulesNamingMissing(nppCache, 'file', storedNames),
  );
  _logger.info(
    'Finished populating NppCache from files in ${policyDirectory.path}',
  );
  _logger.info('Loaded ${nppCache.clients.length} Clients into cache');
  _logger.info(
    'Loaded ${nppCache.clientGroups.length} ClientGroups into cache',
  );
  _logger.info(
    'Loaded ${nppCache.clientGroupMembers.length} ClientGroupMembers into cache',
  );
  _logger.info('Loaded ${nppCache.daemons.length} Daemons into cache');
  _logger.info('Loaded ${nppCache.services.length} Services into cache');
  _logger.info('Loaded ${nppCache.serviceACLs.length} ServiceACLs into cache');

  return NppLoad(cache: nppCache, notLoaded: notLoaded);
}

NppOperationHooks nppOperationHooksForAtServer({
  required final AtClient atClient,
  required final String domainNamespace, // e.g. 'policy_v2'
  required final String baseNamespace, // e.g 'sshnp'
}) {
  NppOperationHooks nppOperationHooks = NppOperationHooks();

  nppOperationHooks.prePutClient = (Client client) async {
    final bool success = await atClient.put(
      AtKey()
        ..key =
            '${client.id}' // assigned before pre-hook is called
        ..namespace =
            'client.$domainNamespace.$baseNamespace' // client.policy_v2.sshnp
        ..sharedBy = atClient.getCurrentAtSign(), // e.g. '@policy'
      jsonEncode(client.toJson()),
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    if (!success) {
      // this would avoid putting it into the policy cache because persistence failed
      throw Exception('Failed to put Client into atServer: ${client.toJson()}');
    }
    _logger.info(
      'Pre-put hook for Client: ${client.toJson()}, success: $success',
    );
  };

  nppOperationHooks.prePutClientGroup = (ClientGroup clientGroup) async {
    final bool success = await atClient.put(
      AtKey()
        ..key =
            '${clientGroup.id}' // assigned before pre-hook is called
        ..namespace =
            'client_group.$domainNamespace.$baseNamespace' // client_group.policy_v2.sshnp
        ..sharedBy = atClient.getCurrentAtSign(), // e.g. '@policy'
      jsonEncode(clientGroup.toJson()),
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    if (!success) {
      throw Exception(
        'Failed to put ClientGroup into atServer: ${clientGroup.toJson()}',
      );
    }
    _logger.info(
      'Pre-put hook for ClientGroup: ${clientGroup.toJson()}, success: $success',
    );
  };

  nppOperationHooks
      .prePutClientGroupMember = (ClientGroupMember clientGroupMember) async {
    final bool success = await atClient.put(
      AtKey()
        ..key =
            '${clientGroupMember.id}' // assigned before pre-hook is called
        ..namespace =
            'client_group_member.$domainNamespace.$baseNamespace' // client_group_member.policy_v2.sshnp
        ..sharedBy = atClient.getCurrentAtSign(), // e.g. '@policy'
      jsonEncode(clientGroupMember.toJson()),
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    if (!success) {
      throw Exception(
        'Failed to put ClientGroupMember into atServer: ${clientGroupMember.toJson()}',
      );
    }
    _logger.info(
      'Pre-put hook for ClientGroupMember: ${clientGroupMember.toJson()}, success: $success',
    );
  };

  nppOperationHooks.prePutDaemon = (Daemon daemon) async {
    final bool success = await atClient.put(
      AtKey()
        ..key =
            '${daemon.id}' // assigned before pre-hook is called
        ..namespace =
            'daemon.$domainNamespace.$baseNamespace' // daemon.policy_v2.sshnp
        ..sharedBy = atClient.getCurrentAtSign(), // e.g. '@policy'
      jsonEncode(daemon.toJson()),
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    if (!success) {
      throw Exception('Failed to put Daemon into atServer: ${daemon.toJson()}');
    }
    _logger.info(
      'Pre-put hook for Daemon: ${daemon.toJson()}, success: $success',
    );
  };

  nppOperationHooks.prePutService = (Service service) async {
    final bool success = await atClient.put(
      AtKey()
        ..key =
            '${service.id}' // assigned before pre-hook is called
        ..namespace =
            'service.$domainNamespace.$baseNamespace' // service.policy_v2.sshnp
        ..sharedBy = atClient.getCurrentAtSign(), // e.g. '@policy'
      jsonEncode(service.toJson()),
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    if (!success) {
      throw Exception(
        'Failed to put Service into atServer: ${service.toJson()}',
      );
    }
    _logger.info(
      'Pre-put hook for Service: ${service.toJson()}, success: $success',
    );
  };

  nppOperationHooks.prePutServiceACL = (ServiceACL serviceACL) async {
    final bool success = await atClient.put(
      AtKey()
        ..key =
            '${serviceACL.id}' // assigned before pre-hook is called
        ..namespace =
            'service_acl.$domainNamespace.$baseNamespace' // service_acl.policy_v2.sshnp
        ..sharedBy = atClient.getCurrentAtSign(), // e.g. '@policy'
      jsonEncode(serviceACL.toJson()),
      putRequestOptions: PutRequestOptions()
        ..shouldEncrypt = true
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    if (!success) {
      throw Exception(
        'Failed to put ServiceACL into atServer: ${serviceACL.toJson()}',
      );
    }
    _logger.info(
      'Pre-put hook for ServiceACL: ${serviceACL.toJson()}, success: $success',
    );
  };

  /// Deletes the atServer copy of the [kind] rule [id] (e.g. `client`), the
  /// key its pre-put hook wrote, so a deleted rule isn't loaded again.
  Future<void> deleteKey(String kind, String? id) async {
    final bool success = await atClient.delete(
      AtKey()
        ..key = '$id'
        ..namespace = '$kind.$domainNamespace.$baseNamespace'
        ..sharedBy = atClient.getCurrentAtSign(),
      deleteRequestOptions: DeleteRequestOptions()..useRemoteAtServer = true,
    );
    if (!success) {
      throw Exception('Failed to delete $kind $id from atServer');
    }
    _logger.info('Pre-delete hook for $kind $id, success: $success');
  }

  nppOperationHooks.preDeleteClient = (Client client) =>
      deleteKey('client', client.id);
  nppOperationHooks.preDeleteClientGroup = (ClientGroup clientGroup) =>
      deleteKey('client_group', clientGroup.id);
  nppOperationHooks.preDeleteClientGroupMember =
      (ClientGroupMember clientGroupMember) =>
          deleteKey('client_group_member', clientGroupMember.id);
  nppOperationHooks.preDeleteDaemon = (Daemon daemon) =>
      deleteKey('daemon', daemon.id);
  nppOperationHooks.preDeleteService = (Service service) =>
      deleteKey('service', service.id);
  nppOperationHooks.preDeleteServiceACL = (ServiceACL serviceACL) =>
      deleteKey('service_acl', serviceACL.id);
  return nppOperationHooks;
}

/// Writes [text] to [file] through a sibling file renamed over it, so a write
/// that fails leaves the file as it was and, where it can be deleted, no
/// sibling behind.
Future<void> _replaceFile(File file, String text) async {
  final File incoming = File('${file.path}.incoming');
  try {
    await incoming.writeAsString(text, flush: true);
    await incoming.rename(file.path);
  } catch (_) {
    try {
      if (await incoming.exists()) {
        await incoming.delete();
      }
    } on FileSystemException catch (e) {
      _logger.warning('Could not delete ${incoming.path}: $e');
    }
    rethrow;
  }
}

NppOperationHooks nppOperationHooksForFiles({
  required Directory policyDirectory,
}) {
  if (!(policyDirectory.existsSync())) {
    throw FileSystemException('Directory was not found', policyDirectory.path);
  }

  final String directoryPath = policyDirectory.path;

  NppOperationHooks nppOperationHooks = NppOperationHooks();

  nppOperationHooks.prePutClient = (Client client) async {
    final file = File('$directoryPath/${client.id}_client.json');
    await file.parent.create(recursive: true);
    await _replaceFile(file, jsonEncode(client.toJson()));
    _logger.info('Pre-put hook for Client: wrote to ${file.path}');
  };

  nppOperationHooks.prePutClientGroup = (ClientGroup clientGroup) async {
    final file = File('$directoryPath/${clientGroup.id}_client_group.json');
    await file.parent.create(recursive: true);
    await _replaceFile(file, jsonEncode(clientGroup.toJson()));
    _logger.info('Pre-put hook for ClientGroup: wrote to ${file.path}');
  };

  nppOperationHooks
      .prePutClientGroupMember = (ClientGroupMember clientGroupMember) async {
    final file = File(
      '$directoryPath/${clientGroupMember.id}_client_group_member.json',
    );
    await file.parent.create(recursive: true);
    await _replaceFile(file, jsonEncode(clientGroupMember.toJson()));
    _logger.info('Pre-put hook for ClientGroupMember: wrote to ${file.path}');
  };

  nppOperationHooks.prePutDaemon = (Daemon daemon) async {
    final file = File('$directoryPath/${daemon.id}_daemon.json');
    await file.parent.create(recursive: true);
    await _replaceFile(file, jsonEncode(daemon.toJson()));
    _logger.info('Pre-put hook for Daemon: wrote to ${file.path}');
  };

  nppOperationHooks.prePutService = (Service service) async {
    final file = File('$directoryPath/${service.id}_service.json');
    await file.parent.create(recursive: true);
    await _replaceFile(file, jsonEncode(service.toJson()));
    _logger.info('Pre-put hook for Service: wrote to ${file.path}');
  };

  nppOperationHooks.prePutServiceACL = (ServiceACL serviceACL) async {
    final file = File('$directoryPath/${serviceACL.id}_service_acl.json');
    await file.parent.create(recursive: true);
    await _replaceFile(file, jsonEncode(serviceACL.toJson()));
    _logger.info('Pre-put hook for ServiceACL: wrote to ${file.path}');
  };

  /// Deletes [fileName] from the policy directory. A file already gone is
  /// fine, so a failed delete can be retried.
  Future<void> deleteFile(String fileName) async {
    final file = File('$directoryPath/$fileName');
    if (await file.exists()) {
      await file.delete();
    }
    _logger.info('Pre-delete hook: removed ${file.path}');
  }

  nppOperationHooks.preDeleteClient = (Client client) =>
      deleteFile('${client.id}_client.json');
  nppOperationHooks.preDeleteClientGroup = (ClientGroup clientGroup) =>
      deleteFile('${clientGroup.id}_client_group.json');
  nppOperationHooks.preDeleteClientGroupMember =
      (ClientGroupMember clientGroupMember) =>
          deleteFile('${clientGroupMember.id}_client_group_member.json');
  nppOperationHooks.preDeleteDaemon = (Daemon daemon) =>
      deleteFile('${daemon.id}_daemon.json');
  nppOperationHooks.preDeleteService = (Service service) =>
      deleteFile('${service.id}_service.json');
  nppOperationHooks.preDeleteServiceACL = (ServiceACL serviceACL) =>
      deleteFile('${serviceACL.id}_service_acl.json');
  return nppOperationHooks;
}
