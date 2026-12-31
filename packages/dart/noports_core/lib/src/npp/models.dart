import 'package:json_annotation/json_annotation.dart';

part 'models.g.dart';

class PolicyEntry {
  // All PolicyEntries in the server cache should have an id
  // Server generated id
  String? id;  // Nullable and mutable - server-generated

  /// Text describing the entry, for people.
  @JsonKey(includeIfNull: false)
  String? label;

  /// Short words to filter entries by, or null when there are none.
  @JsonKey(includeIfNull: false)
  List<String>? tags;

  /// An empty [tags] list is held as null.
  PolicyEntry({this.id, this.label, List<String>? tags})
      : tags = tags == null || tags.isEmpty ? null : tags;
}

// represents an individual client (e.g. "@alice", "Alice")
// each Client should have a unqiue atSign
@JsonSerializable()
class Client extends PolicyEntry {
  final String name;
  final String atSign; // unique

  Client({
    super.id,
    super.label,
    super.tags,
    required this.name,
    required this.atSign});

  factory Client.fromJson(Map<String, dynamic> json) => _$ClientFromJson(json);
  Map<String, dynamic> toJson() => _$ClientToJson(this);
}

// represents a group of clients (e.g. "Atsign Engineers")
@JsonSerializable()
class ClientGroup extends PolicyEntry {
  /// An opaque value for the program that owns this entry, set when the entry
  /// is made.
  @JsonKey(includeIfNull: false)
  final String? ref;

  final String name;

  ClientGroup({
    super.id,
    super.label,
    super.tags,
    this.ref,
    required this.name});

  factory ClientGroup.fromJson(Map<String, dynamic> json) => _$ClientGroupFromJson(json);
  Map<String, dynamic> toJson() => _$ClientGroupToJson(this);
}

// maps a client (e.g. @alice, "Alice") to a client group (e.g. "Atsign Engineers")
@JsonSerializable()
class ClientGroupMember extends PolicyEntry {
  final String clientId;
  final String clientGroupId;

  ClientGroupMember({
    super.id,
    super.label,
    super.tags,
    required this.clientId,
    required this.clientGroupId});

  factory ClientGroupMember.fromJson(Map<String, dynamic> json) => _$ClientGroupMemberFromJson(json);
  Map<String, dynamic> toJson() => _$ClientGroupMemberToJson(this);
}

// represents a daemon atSign (e.g. "@daemon")
// each Daemon should have a unique atSign
@JsonSerializable()
class Daemon extends PolicyEntry {
  final String atSign;

  Daemon({
    super.id,
    super.label,
    super.tags,
    required this.atSign});

  factory Daemon.fromJson(Map<String, dynamic> json) => _$DaemonFromJson(json);
  Map<String, dynamic> toJson() => _$DaemonToJson(this);
}

// maps daemon (e.g. "@dameon") to a device name (e.g. "macos")
// each Service should have a unique daemonId+deviceName+deviceGroupName 
@JsonSerializable()
class Service extends PolicyEntry {
  final String daemonId;
  final String deviceName; // can be `default`
  final String deviceGroupName; // can be `__none__`

  Service({
    super.id,
    super.label,
    super.tags,
    required this.daemonId,
    required this.deviceName,
    required this.deviceGroupName});

  factory Service.fromJson(Map<String, dynamic> json) => _$ServiceFromJson(json);
  Map<String, dynamic> toJson() => _$ServiceToJson(this);
}

// maps a service (e.g. "@daemon", "macos") to a client group (e.g. "Atsign Engineers") and ACL permitOpen (e.g. "localhost:22")
// each ServiceACL should have a unique serviceId+clientGroupId+permitOpen
@JsonSerializable()
class ServiceACL extends PolicyEntry {
  /// An opaque value for the program that owns this entry, set when the entry
  /// is made.
  @JsonKey(includeIfNull: false)
  final String? ref;

  final String serviceId;
  final String clientGroupId;
  final String permitOpen;

  ServiceACL({
    super.id,
    super.label,
    super.tags,
    this.ref,
    required this.serviceId,
    required this.clientGroupId,
    required this.permitOpen});

  factory ServiceACL.fromJson(Map<String, dynamic> json) => _$ServiceACLFromJson(json);
  Map<String, dynamic> toJson() => _$ServiceACLToJson(this);
}

