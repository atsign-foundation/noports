import 'dart:async';

import 'package:at_client/at_client.dart';
import 'package:meta/meta.dart';
import 'package:noports_core/src/common/noports_exception.dart';

/// How long a program waits, when it starts, to learn its own grants. Only a
/// test changes it.
@visibleForTesting
Duration ownGrantsLimit = const Duration(seconds: 10);

/// The grants of the credential [atClient] authenticates with, as its
/// `ownGrants()` gives them, for the [program] named: "daemon", "relay" or
/// "client".
///
/// Throws an [SshnpException] naming the cause when they cannot be learnt,
/// or are not learnt within [ownGrantsLimit].
Future<({bool isPrimary, Map<String, String> namespaces})> learnOwnGrants(
  AtClient atClient, {
  required String program,
}) async {
  final Duration limit = ownGrantsLimit;
  try {
    return await atClient.ownGrants().timeout(limit);
  } on TimeoutException {
    throw SshnpException(
      'Could not learn this $program\'s grants: its atServer gave no answer'
      ' in ${limit.inSeconds} seconds',
    );
  } catch (e) {
    throw SshnpException(
      'Could not learn this $program\'s grants:'
      ' ${e is AtException ? e.message : e}',
      error: e,
    );
  }
}

/// Whether [grants] let their holder write every one of [keyNames], each a
/// key name ending in its namespace: an access holding `w`, as an atServer
/// reads it. [atSign] completes each name into a whole key, which the
/// matching rule needs.
bool writesAll(
  Map<String, String> grants,
  Iterable<String> keyNames, {
  required String atSign,
}) => keyNames.every(
  (name) =>
      grantCovering(grants, '$name$atSign')?.access.contains('w') ?? false,
);

/// Whether [grants] let their holder read every one of [keyNames]: an access
/// holding `r`, as an atServer reads it. [atSign] is as for [writesAll].
bool readsAll(
  Map<String, String> grants,
  Iterable<String> keyNames, {
  required String atSign,
}) => keyNames.every(
  (name) =>
      grantCovering(grants, '$name$atSign')?.access.contains('r') ?? false,
);
