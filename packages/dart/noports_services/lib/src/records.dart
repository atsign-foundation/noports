import 'package:at_commons/at_commons.dart';

/// The namespace every endpoint's device namespace sits under.
const String fleetNamespace = 'fleet.atsc';

/// The namespace of the configuration and status records of [device].
String deviceNamespace(String device) => '$device.$fleetNamespace';

/// The configuration record [configAtsign] shares with the endpoint that is
/// [device] on [atsign].
AtKey configRecordKey({
  required String device,
  required String atsign,
  required String configAtsign,
}) => AtKey()
  ..key = 'config'
  ..namespace = deviceNamespace(device)
  ..sharedWith = atsign
  ..sharedBy = configAtsign;

/// The status record the endpoint that is [device] on [atsign] shares with
/// [configAtsign].
AtKey statusRecordKey({
  required String device,
  required String atsign,
  required String configAtsign,
}) => AtKey()
  ..key = 'status'
  ..namespace = deviceNamespace(device)
  ..sharedWith = configAtsign
  ..sharedBy = atsign;

/// The grant the enrollment of the endpoint [device] needs for its own
/// records, as a map from namespace to access.
Map<String, String> deviceRecordsGrant(String device) => {
  deviceNamespace(device): 'rw',
};

/// The device placeholder in the lines of [recordLines].
const String devicePlaceholder = '<device>';

/// The Atsign placeholder in the lines of [recordLines].
const String atsignPlaceholder = '<atsign>';

/// The config Atsign placeholder in the lines of [recordLines].
const String configPlaceholder = '<config>';

const Map<
  String,
  AtKey Function({
    required String device,
    required String atsign,
    required String configAtsign,
  })
>
_recordKeysByRole = {'config': configRecordKey, 'status': statusRecordKey};

/// One line, `<role> <key>`, for each record NoPorts reads or writes, with
/// [devicePlaceholder], [atsignPlaceholder] and [configPlaceholder] for the
/// device, the Atsign and the config Atsign.
List<String> recordLines() => [
  for (final MapEntry(key: role, value: keyOf) in _recordKeysByRole.entries)
    '$role '
        '${keyOf(device: devicePlaceholder, atsign: atsignPlaceholder, configAtsign: configPlaceholder)}',
];
