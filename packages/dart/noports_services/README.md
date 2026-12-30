# noports_services

The two JSON records that a NoPorts endpoint and its management service
exchange, and the one set of rules that checks them. It also exports the names
of the settings in which an endpoint's settings file names its config Atsign and
says whether a run of `atsc services apply` stays.
It is pure Dart: no file, network or Atsign client access.

- `ServicesConfig`: the configuration an endpoint should run: the daemon on or
  off, and a list of tunnels.
- `ServicesStatus`: what the endpoint reports back: the configuration schemas
  it reads, the version of the NoPorts package installed and when it was
  installed, the configuration version in force with the state of the daemon
  and each tunnel, a configuration that was turned down, and whether the
  stored configuration could not be read.

Both read from JSON text with `parse`, which on the Dart VM and in native
builds never throws on bad input (it is not tested compiled to JavaScript) and
returns `Parsed` holding the value or `Refused` holding a list of
`ConfigProblem`s; read it by matching on the two. Each problem has a stable
`code`, the `path` of the field (for example `tunnels[0].remotePort`) and a
message a person can act on. A caller that already holds a decoded JSON value
reads it with `read`, which gives the same problems and the same `version` as
`parse` for the same tree, with no size limit; the value must be shaped as
`jsonDecode` returns it, and in a field that is read, anything but null, a
bool, a number, a `String`, a `List` or a `Map` keyed by `String`, such as a
`DateTime`, is refused. A configuration built from a form checks with
`check()`, which gives the same answers as reading the map `toJson()`
returns. Any configuration `check()` accepts encodes within the
limit `parse` applies. Publishers store what `encode()` returns. The 256 KiB
limit is judged on the text `parse` is given, whitespace included, and on
nothing else.

A refused configuration still reports its `version` when one could be read, so
a status can say which version was turned down.

A JSON key given twice takes its last value; a reader in another language must
do the same.

A configuration is refused whole for an unknown field, a wrong type, a missing
field or a schema it does not read. A status ignores unknown fields and refuses
the rest. The text `parse` is given is at most 256 KiB.

## Where the records are stored

Each endpoint has its own device namespace, `<device>.fleet.atsc`, and both
records are shared between its Atsign and one config Atsign, which the
endpoint's `/etc/noports/sshnpd.yaml` names under `services:` as
`config-atsign: <config>`:

- the configuration is `@<atsign>:config.<device>.fleet.atsc@<config>`, shared
  with the endpoint by the config Atsign, which writes it on its own atServer;
- the status is `@<config>:status.<device>.fleet.atsc@<atsign>`, shared with the
  config Atsign by the endpoint, which writes it. The config Atsign's atServer
  keeps a copy of the last status that reached it, and answers a management
  service's read of the status from that copy.

A status that is read may be older than the endpoint's last run, or belong to
an endpoint that no longer runs: its `at` says when it was made.
`atsc services` writes a status when something other than `at` has
changed, when its last write was not accepted, or when the accepted one is four
hours old. A run that stays holds back one in which only totals of restarts have
risen until its next heartbeat. So an `at` some hours old does not say that the
endpoint has stopped, nor a recent one that it still runs; the heartbeat, below,
says that. The copy of an endpoint that is gone stays until the status is
deleted on the endpoint's atServer and that delete reaches the config Atsign's.
The config Atsign can
delete the copy itself, with `metadata.isCached` set to true on the key and
with `useRemoteAtServer`; while the endpoint's atServer still holds the status,
the next read that is not marked cached brings the copy back.

A read that bypasses the cache (`bypassCache` in at_client's
`GetRequestOptions`), or one made when there is no copy, goes to the endpoint's
atServer for the current record and waits on it. A read with
`metadata.isCached` set to true on the key and with `useRemoteAtServer` looks
for the copy, and fails at once when there is no copy of the status. It still
goes to the endpoint's atServer, and waits on it, when the config Atsign's
atServer has no copy of the status's content key.

The package builds these names: `configRecordKey`, `statusRecordKey`,
`deviceNamespace` and `fleetNamespace`, `deviceRecordsGrant` for the
enrollment grant on the device namespace, and `recordLines` for the lines
`atsc services records` prints.
`statusRecordDevice` gives the device that the name of a status record is for;
a device name is unique only within its Atsign, so pair it with the record's
owner.
For the heartbeat notification, which is not a record, `heartbeatName` gives
its name and `heartbeatDevice` the device a name is for; `isStatusId` says
whether a text is a well-formed status id, which is its value.

`configAtsignSetting`, `/services/config-atsign`, is the JSON Pointer
(RFC 6901) at which `atsc services` reads the config Atsign in an endpoint's
`/etc/noports/sshnpd.yaml`: the key `config-atsign` under `services:`.
`staySetting`, `/services/stay`, is where it reads whether a run stays: `true`,
the default, or `false`.

What `atsc services` does with the settings, and everything the endpoint's
enrollment must and must not hold, are in the
[systemd.nfpm README](../sshnoports/bundles/shell/systemd.nfpm/README.md).

Whoever manages the endpoint publishes its namespace key at
`<device>.fleet.atsc` before approving the device, and publishes, as the config
Atsign, a key that covers the status, such as one at `fleet.atsc`. The endpoint
seals its status to the most specific key the config Atsign has published, files
the content key under `<device>.fleet.atsc`, writes no status when none is
published, and never writes it under legacy encryption. An endpoint managed
this way must not enroll with `--key-exchange legacy` or `--posture legacy`: it
would then never be given the key to its configuration.

`atsc services records` on an endpoint prints one line per record NoPorts reads
or writes, as `<role> <key>` with `<device>`, `<atsign>` and `<config>` left as
placeholders:

```text
config @<atsign>:config.<device>.fleet.atsc@<config>
status @<config>:status.<device>.fleet.atsc@<atsign>
```

A role word is stable and lines may be added, so an installer matches each line
it depends on exactly, and checks them before it enrolls an endpoint: a NoPorts
that uses other names, or has no such command, would never read the
endpoint's configuration.

## The heartbeat

Once a run of `atsc services apply` has applied the configuration it sends the
config Atsign a notification named
`@<config>:heartbeat.<device>.fleet.atsc@<atsign>`, and a run that stays sends
another every five minutes. A run exits 1 at the first of its own files it
cannot write, and does nothing after that, so it may or may not have sent its
heartbeat. The notification is not a record: it is unencrypted, expires after
two minutes, and is ephemeral where the atServers support that, so that they
store it nowhere. Its value is the `id` of the status the endpoint's atServer
last accepted, which is random and says nothing of what the status holds. It has
no value when the endpoint keeps no accepted status, such as after a status
write that was not accepted.

A receiver:

- identifies the endpoint by the notification's sender, `from`, together with
  the device `heartbeatDevice` reads from its name; the heartbeat carries no
  signature;
- takes it to say that the endpoint is alive, not that its services work, which
  the status says;
- expects one about every five minutes, whether or not the endpoint's runs stay,
  and takes several missed ones, not one, to mean that the endpoint is no longer
  heard from;
- compares the value with the `id` of the status it holds for that endpoint, and
  reads the status record again when they differ;
- takes one with no value to say that the endpoint keeps no accepted status. It
  matches no status, and is no reason to read the record again: an endpoint
  whose status is never accepted sends every heartbeat so.

The heartbeat and the config Atsign's copy of the status travel separately, so
a read of the copy may still give the older status; a read that bypasses the
cache, described above, asks the endpoint's atServer for the current one.

## How the records change

The rules inside a schema never change: a record that one release accepts
under a schema, every release that reads that schema accepts. While atsc
services is experimental, in 6.x, they may.

A new configuration field comes only with a new configuration schema. An
endpoint refuses a configuration in a schema it does not read, and keeps
running the one it has; its status lists in `readsSchemas` the configuration
schemas it reads, so a publisher can tell which endpoints can take a schema
before it publishes one.

A status may gain fields within status schema 1, and a reader ignores fields
it does not know. `packageVersion` and `packageInstalledAt` are required from
the first release that writes a status, so a reader refuses a status without
them; `packageInstalledAt` may hold null, for an install time that is not
known. `id` and `configUnreadable` are optional: a reader takes a status without
the key, or with null, as one with none. An `id` that is there and is not well
formed is refused. A writer gives every status it shares an `id`; NoPorts 6.1.0
and earlier give none. A writer leaves `configUnreadable` out when it has
nothing to say. A new value of an existing status field, such as a new `state`,
is not a new field: a reader refuses the whole status when a field holds a value
it does not know.

## What the checker promises

No accepted `name`, `device`, `remoteHost`, `to` or relay starts with `-` or
holds a space, a comma or a line break, so each can be passed as one
`--option=value` argument. `to` and relays are judged by `toAtsign()`, which also
refuses control characters, Unicode spaces and line separators, and some
punctuation, but accepts other characters, among them quotes, `%`, `\`,
invisible and bidirectional-control characters (U+200B, U+FEFF, U+202E, C1
controls) and an unpaired surrogate. A caller must pass each value as its own
argument, never through a shell or a unit file. An unknown key shown in a
problem is cut to 64 characters and JSON-escaped.

## Configuration

```dart
import 'package:noports_services/noports_services.dart';

const text = '''
{"schema": 1, "version": 5, "sshnpd": true,
 "tunnels": [{"name": "mqtt", "on": true, "to": "@hub", "device": "hub",
              "remoteHost": "localhost", "remotePort": 1883,
              "localPort": 11883, "relays": ["@relay"]}]}
''';

void main() {
  switch (ServicesConfig.parse(text)) {
    case Parsed(:final value):
      print('version ${value.version}, ${value.tunnels.length} tunnel(s)');
    case Refused(:final problems):
      for (final p in problems) {
        print(p); // for example: tunnels[0].remotePort: remotePort must be ...
      }
  }
}
```

| Field | Rule |
|---|---|
| `schema` | integer; `1` is the only one read |
| `version` | integer, 1 to 2147483647 |
| `sshnpd` | boolean |
| `tunnels` | up to 64; names unique; `localPort`s unique |
| `name`, `device` | 2 to 36 characters of `a-z`, `0-9`, `_`, `-`, not starting with `-` |
| `on` | boolean |
| `to`, `relays[]` | an Atsign in canonical form, starting with `@` |
| `remoteHost` | an IPv4 or IPv6 address, or a DNS name; a label may hold `_` and `-` inside it, never at either end; no trailing dot |
| `remotePort`, `localPort` | integer, 1 to 65535 |
| `relays` | 1 to 8 Atsigns, no duplicates |

## Status

```dart
import 'package:noports_services/noports_services.dart';

void main() {
  final status = ServicesStatus(
    at: DateTime.now(),
    id: '3f1c9a5be07d42688a1b6cf0d92e7b54',
    readsSchemas: supportedSchemas.toList()..sort(),
    packageVersion: '6.1.0',
    packageInstalledAt: DateTime.utc(2026, 12, 9, 11, 30),
    configUnreadable: null,
    running: RunningConfig(
      version: 5,
      sshnpd: const ServiceStatus(state: ServiceState.running, restarts: 0),
      tunnels: const [
        TunnelStatus(
          name: 'mqtt',
          state: ServiceState.failing,
          restarts: 12,
        ),
      ],
    ),
  );
  print(status.encode());
}
```

It prints one line like this, shown here wrapped:

```json
{"schema":1,"at":"2026-12-09T12:00:00.000Z",
 "id":"3f1c9a5be07d42688a1b6cf0d92e7b54","readsSchemas":[1],
 "packageVersion":"6.1.0","packageInstalledAt":"2026-12-09T11:30:00.000Z",
 "running":{"version":5,
  "sshnpd":{"state":"running","restarts":0},
  "tunnels":[{"name":"mqtt","state":"failing","restarts":12}]},
 "turnedDown":null}
```

`running` is null whenever no configuration is in force on the endpoint: before
one has been accepted, or when the endpoint has lost its saved copy and cannot
get a usable one from the config Atsign. While it is null the status holds no
daemon state and no tunnels. When the config Atsign has shared no configuration
and none is saved, the run stops any tunnels and starts `sshnpd` if it is down.
Whenever no configuration is in force, every run that can use the settings file
stops every tunnel, including when the record could not be read and none is
saved; it starts `sshnpd`, if it is down, only when the config Atsign has shared
no configuration record for the device (a record that is turned down is one). To
keep `sshnpd` stopped on an endpoint, store a configuration for it with `sshnpd`
off, or stop `atsc services apply` from running, for example by disabling
`atsc-apply.timer` and stopping `atsc-apply.service`; stopping `sshnpd` by hand lasts only until the next run, or,
while a run stays, a few seconds, or until its next heartbeat when that run
started `sshnpd` itself.

| Field | Rule |
|---|---|
| `schema` | integer; `1` is the only one read |
| `at` | a UTC time such as `2026-12-09T12:00:00Z`: when the run made the status |
| `id` | 32 lower-case hex digits: a random name for this writing of the status, which says nothing of what it holds. The endpoint makes a new one each time it writes a status, and its heartbeat carries the one the atServer last accepted. Absent or null when the writer gives none |
| `readsSchemas` | 1 to 16 configuration schemas, each 1 to 2147483647, lowest first, none twice |
| `packageVersion` | the version of the NoPorts package installed, 1 to 64 characters of `0-9`, `A-Z`, `a-z`, `.`, `+` and `-` |
| `packageInstalledAt` | a UTC time such as `2026-12-09T11:30:00Z`, the last time the package was installed, upgraded or reinstalled; null when the endpoint does not know. The key is always present |
| `running` | null, or `version`, `sshnpd` and `tunnels` |
| `turnedDown` | null, or `version` (null when none could be read) and `reason` |
| `configUnreadable` | absent or null when the run read the stored configuration or none is stored; `missingKey` when the endpoint's enrollment does not hold the key the stored configuration is sealed with; `other` when the read failed for any other reason, which the status does not give. Neither says that waiting will help: an endpoint may never be given the key. A writer leaves the key out when there is nothing to say |
| `state` | `running`, `failing` or `off` |
| `restarts` | integer, 0 to 2147483647: how many restarts of the service have been seen in total. It starts again from 0 when a tunnel is taken out of the configuration and put back, or the endpoint's own file of restarts is lost |
| `tunnels` | up to 64; names listed once each |

A `state` is `failing` when starting, stopping or restarting the service was
refused or failed in that run. Otherwise it is `off` when the service is
configured off; `failing` when it is wanted on and not running as the run
looks, or restarted in the last 10 minutes; and `running` when not.

`packageVersion` and `packageInstalledAt` are what the endpoint says about
itself, in the record it writes with its own keys; they are not attested by
anything else.

A `reason` for a turned-down configuration is at most 500 characters: building
a `TurnedDown` cuts a longer one, and parsing refuses it.
