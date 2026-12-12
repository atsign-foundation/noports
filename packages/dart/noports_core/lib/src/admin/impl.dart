import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:at_client/at_client_mixins.dart';
import 'package:noports_core/admin.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show ownAtsignRecordsStartLine, sendOrSayWhy, unaskedSendProvider;
import 'package:noports_core/src/common/unix_socket.dart';
import 'package:noports_core/src/common/validation_utils.dart';
import 'package:noports_core/src/npa/heartbeat_device.dart';

class PolicyServiceWithAtClient extends PolicyServiceInMem
    with AtClientBindings {
  @override
  final logger = AtSignLogger('PolicyServiceWithAtClient');
  @override
  final AtClient atClient;

  PolicyServiceWithAtClient({required this.atClient});

  /// Loads this Atsign's groups and follows their changes, having logged
  /// [ownAtsignRecordsStartLine] at shout, when there is one.
  @override
  Future<void> init() async {
    await super.init();
    final String? startLine = ownAtsignRecordsStartLine(atClient);
    if (startLine != null) logger.shout(startLine);

    subscribe(regex: r'.*\.groups\.policy\.sshnp@', shouldDecrypt: true).listen(
      (n) => _handleNotification(n, 'group change', (n) {
        String groupId = n.key.split(':')[1].split('.').first;
        logger.info(
          'Received ${n.operation} notification for group ${n.key} - ID is $groupId',
        );
        if (n.operation == 'delete') {
          groups.remove(groupId);
        } else {
          UserGroup g = UserGroup.fromJson(jsonDecode(n.value!));
          groups[groupId] = g;
        }
      }),
    );

    subscribe(regex: r'.*\.logs\.policy\.sshnp@', shouldDecrypt: true).listen(
      (n) => _handleNotification(n, 'policy log', (n) async {
        logger.info(
          'Received policy log notification from ${jsonDecode(n.value!)['daemon']}',
        );
        // TODO Make a PolicyLogEvent and use PolicyLogEvent.fromJson()
        await onPolicyLogEvent(n.value!);
      }),
    );

    subscribe(
      regex: r'.*\.devices\.policy\.sshnp@',
      shouldDecrypt: true,
    ).listen((n) async {
      try {
        logger.info('Received device heartbeat from ${n.from}');
        // TODO Make a PolicyLogEvent and use PolicyLogEvent.fromJson()
        final v = jsonDecode(n.value!);
        final e = {};
        e['timestamp'] = n.epochMillis;
        e['daemon'] = n.from;
        e['payload'] = v;
        e['device'] = heartbeatDeviceName(n.key);
        await onDaemonEvent(jsonEncode(e));
      } catch (e) {
        logger.warning(
          'Exception handling device heartbeat ${n.key} from ${n.from}: $e',
        );
      }
    });

    logger.info('Loading groups via AtClient');
    // Fetch all the groups
    List<AtKey> groupKeys = await atClient.getAtKeys(
      regex: '.*.groups.policy.sshnp',
      sharedBy: atClient.getCurrentAtSign(),
    );
    for (final AtKey groupKey in groupKeys) {
      if (!sameAtsign(groupKey.sharedBy, atClient.getCurrentAtSign()) ||
          groupKey.sharedWith != null ||
          groupKey.metadata.isPublic) {
        logger.warning(
          'Not loading $groupKey: only keys the policy atSign owns, unshared,'
          ' are loaded',
        );
        continue;
      }
      logger.info('Loading group from atKey: $groupKey');
      final v = await atClient.get(
        groupKey,
        getRequestOptions: GetRequestOptions()..useRemoteAtServer = true,
      );
      UserGroup g = UserGroup.fromJson(jsonDecode(v.value));
      logger.info('Loaded $groupKey - group name is (${g.name})');
      groups[g.id!] = g;
    }
    logger.shout('Load complete');
  }

  /// shared boilerplate
  Future<void> _handleNotification(
    AtNotification n,
    String kind,
    FutureOr<void> Function(AtNotification) handler,
  ) async {
    if (n.from.toAtsign() != atClient.getCurrentAtSign()!.toAtsign()) {
      logger.shout('Ignoring $kind ${n.key} from ${n.from}');
      return;
    }
    try {
      await handler(n);
    } catch (e) {
      logger.warning('Exception handling $kind ${n.key} from ${n.from}: $e');
    }
  }

  String _groupKey(String id) {
    return '$id.groups.policy.sshnp${atClient.getCurrentAtSign()!}';
  }

  AtKey _groupAtKey(String id) {
    return AtKey.fromString(_groupKey(id));
  }

  @override
  Future<UserGroup> createUserGroup(UserGroup group) async {
    if (group.id != null) {
      throw StateError('New groups must not already have an ID');
    }
    _checkPermitOpens(group);
    group.id = '${_maxGroupId() + 1}';

    await atClient.put(
      _groupAtKey(group.id!),
      jsonEncode(group),
      putRequestOptions: PutRequestOptions()
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    await _notifyGroupChange(
      NotificationParams.forUpdate(
        AtKey.fromString(
          '${atClient.getCurrentAtSign()}:${_groupAtKey(group.id!)}',
        ),
        value: jsonEncode(group),
        cryptoProviderId: unaskedSendProvider(atClient),
      ),
    );
    groups[group.id!] = group;
    return group;
  }

  @override
  Future<void> updateUserGroup(UserGroup group) async {
    if (group.id == null) {
      throw StateError('Existing groups must already have an ID');
    }
    _checkPermitOpens(group);
    await atClient.put(
      _groupAtKey(group.id!),
      jsonEncode(group),
      putRequestOptions: PutRequestOptions()
        ..useRemoteAtServer = true
        ..cryptoProviderId = unaskedSendProvider(atClient),
    );
    AtKey notifKey = AtKey.fromString(
      '${atClient.getCurrentAtSign()}:${_groupAtKey(group.id!)}',
    );
    logger.info('[INFO] updateUserGroup: Sending notification $notifKey');
    await _notifyGroupChange(
      NotificationParams.forUpdate(
        notifKey,
        value: jsonEncode(group),
        cryptoProviderId: unaskedSendProvider(atClient),
      ),
    );
    groups[group.id!] = group;
  }

  @override
  Future<bool> deleteUserGroup(String id) async {
    await atClient.delete(
      _groupAtKey(id),
      deleteRequestOptions: DeleteRequestOptions()..useRemoteAtServer = true,
    );
    await _notifyGroupChange(
      NotificationParams.forDelete(
        AtKey.fromString('${atClient.getCurrentAtSign()}:${_groupAtKey(id)}'),
      ),
    );
    return groups.remove(id) != null;
  }

  /// Tells this Atsign's other programs of a group change, as [params] says,
  /// saying why when it is not sent.
  Future<void> _notifyGroupChange(NotificationParams params) async {
    await sendOrSayWhy(
      logger,
      atClient,
      atClient.notificationService.notify(params),
      what: '${params.atKey}',
      peer: atClient.getCurrentAtSign()!,
    );
  }
}

/// Throws an [ArgumentError] when a permitOpen in [group] could never permit
/// anything (see [UnixSocket.ruleProblem]), so that it is refused when it is
/// written rather than stored and silently granting nothing.
void _checkPermitOpens(UserGroup group) {
  for (final String permitOpen in [
    for (final Device d in group.devices) ...d.permitOpens,
    for (final DeviceGroup dg in group.deviceGroups) ...dg.permitOpens,
  ]) {
    final String? problem = UnixSocket.ruleProblem(permitOpen);
    if (problem != null) {
      throw ArgumentError('Invalid permitOpen $problem');
    }
  }
}

class PolicyServiceInMem implements PolicyService {
  @override
  Future<void> init() async {}

  @override
  final Map<String, UserGroup> groups = {};

  final CanonicalAtsigns _canonical = CanonicalAtsigns();

  /// Whether any group's daemon atSigns list [daemonAtsign].
  bool hasRulesFor(Atsign daemonAtsign) => groups.values.any(
        (group) => group.daemonAtSigns
            .any((atSign) => _canonical.of(atSign) == daemonAtsign),
      );

  @override
  final List<dynamic> logEvents = [];

  int _maxGroupId() {
    int i = 0;
    for (final g in groups.values) {
      int gid = int.parse(g.id!);
      if (gid > i) {
        i = gid;
      }
    }
    return i;
  }

  Future<void> onDaemonEvent(json) async {
    final de = jsonDecode(json);
    final e = {
      'timestamp': de['timestamp'],
      'type': 'DaemonHeartbeat',
      'daemon': de['daemon'],
      'deviceName': de['device'],
      'deviceGroupName': de['payload']['deviceGroupName'],
    };
    esc.add(jsonEncode(e));
  }

  Future<void> onPolicyLogEvent(json) async {
    final pe = jsonDecode(json);
    final e = {
      'timestamp': pe['timestamp'],
      'type': 'PolicyCheck',
      'daemon': pe['daemon'],
      'deviceName': pe['payload']['request']['payload']['daemonDeviceName'],
      'deviceGroupName':
          pe['payload']['request']['payload']['daemonDeviceGroupName'],
      'user': pe['payload']['request']['payload']['clientAtsign'],
      'authorized': pe['payload']['response']['payload']['authorized'],
      'message': pe['payload']['response']['payload']['message'],
      'permitOpen': pe['payload']['response']['payload']['permitOpen'],
    };
    logEvents.add(pe);
    esc.add(jsonEncode(e));
  }

  StreamController<String> esc = StreamController<String>.broadcast();

  @override
  Stream<String> get eventStream {
    return esc.stream;
  }

  @override
  Future<List<dynamic>> getLogEvents({
    required int from,
    required int to,
  }) async {
    return List.from(
      logEvents.where((event) {
        int ts = event['timestamp'];
        return (ts >= from && ts <= to);
      }),
    );
  }

  @override
  Future<UserGroup?> getUserGroup(String id) async {
    return groups[id];
  }

  @override
  Future<List<UserGroup>> getUserGroups() async => List.from(groups.values);

  @override
  Future<UserGroup> createUserGroup(UserGroup group) async {
    if (group.id != null) {
      throw StateError('New groups must not already have an ID');
    }
    _checkPermitOpens(group);
    group.id = '${_maxGroupId() + 1}';

    groups[group.id!] = group;
    return group;
  }

  @override
  Future<void> updateUserGroup(UserGroup group) async {
    if (group.id == null) {
      throw StateError('Existing groups must already have an ID');
    }
    _checkPermitOpens(group);
    groups[group.id!] = group;
  }

  @override
  Future<bool> deleteUserGroup(String id) async {
    return groups.remove(id) != null;
  }

  @override
  Future<List<UserGroup>> getGroupsForUser(String atSign) async {
    List<UserGroup> l = [];
    final asked = canonicalAtsign(atSign);

    for (String groupId in groups.keys) {
      UserGroup g = groups[groupId]!;
      if (asked != null && g.userAtSigns.any((user) => _canonical.of(user) == asked)) {
        l.add(g);
      }
    }
    return l;
  }
}
