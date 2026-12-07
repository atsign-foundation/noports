import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:noports_core/src/common/default_args.dart';
import 'package:noports_core/src/common/post_quantum.dart'
    show unaskedSendProvider;

/// The record on its own Atsign in which a policy service says it is
/// running, `heartbeat.sshnp`.
AtKey policyHeartbeatKey(String policyAtsign) => AtKey()
  ..key = 'heartbeat'
  ..sharedBy = policyAtsign
  ..namespace = DefaultArgs.namespace;

/// Writes [atClient]'s [policyHeartbeatKey] to its atServer, holding [at] and
/// [interval], encrypted as [unaskedSendProvider] says; returns whether it was
/// written, and throws as `AtClient.put` does.
Future<bool> writePolicyHeartbeat(
  AtClient atClient, {
  required DateTime at,
  required Duration interval,
}) => atClient.put(
  policyHeartbeatKey(atClient.getCurrentAtSign()!),
  jsonEncode({
    'timestamp': at.toUtc().toIso8601String(),
    'interval': interval.inSeconds,
  }),
  putRequestOptions: PutRequestOptions()
    ..shouldEncrypt = true
    ..useRemoteAtServer = true
    ..cryptoProviderId = unaskedSendProvider(atClient),
);
