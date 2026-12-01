import 'package:at_client/at_client.dart';

/// The grants the enrollment [atClient] authenticates as holds, read from its
/// own enrollment record, or null when it authenticates as the atSign's
/// primary credential, whose grants limit nothing.
///
/// Throws when the record can't be read.
Future<Map<String, String>?> ownGrants(AtClient atClient) async {
  final id = atClient.enrollmentId;
  if (id == null ||
      id.isEmpty ||
      id == EnrollmentConstants.primaryEnrollmentId) {
    return null;
  }
  final mine = (await atClient.enrollmentService!.fetchEnrollmentRequests())
      .where((e) => e.enrollmentId == id)
      .toList();
  if (mine.isEmpty) {
    throw StateError('the atServer listed no record for enrollment $id');
  }
  return {
    for (final MapEntry(:key, :value) in (mine.first.namespace ?? {}).entries)
      key: '$value',
  };
}

/// The access [grants] give to [key], a key name ending in its namespace,
/// with no atSigns, or null when they give none; null [grants] give `rw`.
///
/// Decided as an atServer decides it: a grant equal to the key's last label,
/// else the first grant, in the order [grants] lists them, that the key ends
/// with after a dot, else `*`.
String? accessTo(Map<String, String>? grants, String key) {
  if (grants == null) return 'rw';
  if (!key.contains('.')) return grants[EnrollmentConstants.allNamespaces];
  final lastLabel = key.substring(key.lastIndexOf('.') + 1);
  final onLastLabel = grants[lastLabel];
  if (onLastLabel != null) return onLastLabel;
  for (final MapEntry(key: granted, value: access) in grants.entries) {
    if (key.endsWith('.$granted')) return access;
  }
  return grants[EnrollmentConstants.allNamespaces];
}

/// Whether [grants] let their holder write every one of [keys]: an access
/// holding `w`, as an atServer reads it.
bool writesAll(Map<String, String>? grants, Iterable<String> keys) =>
    keys.every((key) => accessTo(grants, key)?.contains('w') ?? false);

/// Whether [grants] let their holder read every one of [keys]: an access
/// holding `r`, as an atServer reads it.
bool readsAll(Map<String, String>? grants, Iterable<String> keys) =>
    keys.every((key) => accessTo(grants, key)?.contains('r') ?? false);
