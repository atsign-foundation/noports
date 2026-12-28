import 'dart:convert';

import 'package:at_commons/at_commons.dart';
import 'package:crypto/crypto.dart';

import 'checker.dart' show nameRule;

/// The namespace every endpoint's device namespace sits under.
const String fleetNamespace = 'fleet.atsc';

/// The namespace of the configuration and status records of [device], the
/// device's name as the endpoint uses it, in lower case as record names are.
String deviceNamespace(String device) =>
    '${device.toLowerCase()}.$fleetNamespace';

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
///
/// Its metadata, a ttr of -1 and ccd, has [configAtsign]'s atServer keep a
/// copy of the last status that reached it, so that a status can be read there.
AtKey statusRecordKey({
  required String device,
  required String atsign,
  required String configAtsign,
}) => AtKey()
  ..key = 'status'
  ..namespace = deviceNamespace(device)
  ..sharedWith = configAtsign
  ..sharedBy = atsign
  ..metadata = (Metadata()
    ..ttr = -1
    ..ccd = true);

/// The device a status record's [name] is for, in lower case, or null when
/// [name] is not the whole name of a status record with a valid device name:
/// `@<sharedWith>:status.<device>.fleet.atsc@<sharedBy>` in any case, with or
/// without a leading `cached:`.
///
/// The two Atsigns are not validated, and the name says nothing about who
/// wrote the record. A device name is unique only within its Atsign, so pair
/// the device with the record's owner.
String? statusRecordDevice(String name) =>
    _statusRecordName.firstMatch(name.toLowerCase())?[1];

/// The id and namespace of the heartbeat notification of the endpoint that is
/// [device]: `heartbeat.<device>.fleet.atsc`, with [device] in lower case.
String heartbeatName(String device) => 'heartbeat.${deviceNamespace(device)}';

/// The device a heartbeat notification's key [name] is for, in lower case, or
/// null when [name] is not the whole name of a heartbeat with a valid device
/// name: `@<to>:heartbeat.<device>.fleet.atsc@<from>` in any case.
///
/// The two Atsigns are not validated, and the name says nothing about who sent
/// the notification. A device name is unique only within its Atsign, so pair
/// the device with the notification's sender.
String? heartbeatDevice(String name) =>
    _heartbeatName.firstMatch(name.toLowerCase())?[1];

/// The lower-case hex SHA-256 of the UTF-8 bytes of [statusText], which a
/// heartbeat carries to say which status its endpoint keeps.
String statusHash(String statusText) =>
    sha256.convert(utf8.encode(statusText)).toString();

/// The grant the enrollment of the endpoint [device] needs for its own
/// records, as a map from namespace to access, for whoever approves that
/// enrollment, such as Control Center.
Map<String, String> deviceRecordsGrant(String device) => {
  deviceNamespace(device): 'rw',
};

/// One line, `<role> <key>`, for each record NoPorts reads or writes, with
/// `<device>`, `<atsign>` and `<config>` for the device, the Atsign and the
/// config Atsign.
List<String> recordLines() => [
  'config ${configRecordKey(device: _device, atsign: _atsign, configAtsign: _config)}',
  'status ${statusRecordKey(device: _device, atsign: _atsign, configAtsign: _config)}',
];

const String _device = '<device>';
const String _atsign = '<atsign>';
const String _config = '<config>';

final RegExp _statusRecordName = RegExp(
  '^(?:cached:)?@[^@:]+:status\\.($nameRule)\\.fleet\\.atsc@[^@:]+\$',
);

final RegExp _heartbeatName = RegExp(
  '^@[^@:]+:heartbeat\\.($nameRule)\\.fleet\\.atsc@[^@:]+\$',
);
