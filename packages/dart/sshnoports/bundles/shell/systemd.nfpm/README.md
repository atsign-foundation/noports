# Systemd Units

This directory contains systemd unit definitions for running various
components of the NoPorts suite that will be installed using packages
created by nfpm.

## sshnpd

### Installation

The `sshnpd.service` and `sshnpd-retry.timer` files are placed in
`/usr/lib/systemd/system`.

Installing or upgrading the package enables `sshnpd.service` and restarts it,
so that it runs the installed version, unless the unit is masked. Only
removing the package stops and disables it. The first upgrade from 6.0.1 or
earlier runs that version's removal script, which stops and disables sshnpd
until the new package enables and starts it again; an upgrade interrupted in
between leaves it disabled.

The install says what to do next when the user named by `User=` in
`/etc/systemd/system/sshnpd.service.d/override.conf` does not exist on the
host, and when the `atsign:` setting in `/etc/noports/sshnpd.yaml` has no
value.

A daemon that cannot run as installed is not restarted 3 seconds later:
when its options and `/etc/noports/sshnpd.yaml` do not resolve it exits with
status 78, and when the user its unit names does not exist systemd fails it
with status 217. `sshnpd-retry.timer` then starts it again 5 minutes after
each failure, until it runs or something stops it, such as
`sudo systemctl stop sshnpd`. Any other exit is restarted 3 seconds later. A
`sshnpd.service` in `/etc/systemd/system` replaces the package's unit and
gets none of this.

### Config

Config is read from `/etc/noports/sshnpd.yaml`

### Usage

To enable the service:

```sh
sudo systemctl enable sshnpd
```

The services will then start at the next reboot, or can be started immediately
with:

```sh
sudo systemctl start sshnpd
```

To view the realtime logs, use journalctl:

```sh
journalctl -u sshnpd -f
```

## srvd

### Installation

The `srvd.service` file is placed in `/usr/lib/systemd/system`.

### Usage

To enable the service use:

```sh
sudo systemctl enable srvd
```

The services will then start at the next reboot, or can be started immediately
with:

```sh
sudo systemctl start srvd
```

To view the realtime logs, use journalctl:

```sh
journalctl -u srvd -f
```

## atsc services apply and the npt@ tunnels

`atsc services apply` reads this endpoint's configuration from the record its
config Atsign shares with it, `@<atsign>:config.<device>.fleet.atsc@<config>`,
and starts and stops `sshnpd` and the tunnels it lists, each as an
`npt@<name>` unit, then shares a status with the config Atsign. This managed
mode is installed by the deb and rpm packages only, for now.

An endpoint upgraded from 6.0.1 needs `config-atsign` set (next) and its
configuration shared by that Atsign: the records 6.0.1 kept on the endpoint's
own Atsign, `services_config.<device>.sshnp` and
`services_status.<device>.sshnp`, are not read or written.

`/etc/noports/sshnpd.yaml` names the config Atsign, the Atsign that shares the
endpoint's configuration with it and receives its status, under `services:`.

```yaml
services:
  config-atsign: '@<config>'
```

Quote the value: an unquoted `@` makes the whole file invalid YAML, for
`sshnpd` too. `sshnpd` ignores the setting. It is separate from
`access: policy:` and may be the same Atsign or another.

The setting is required. When it is missing, is not an Atsign or is the
endpoint's own Atsign, each `atsc services` command that reads the settings
file says what is wrong with `/services/config-atsign`, on standard error,
which is the journal for the units:

- `atsc services apply` starts and stops nothing, reads no record, shares no
  status, and exits 1. A tunnel that is already running is left running.
- `atsc services tunnel` runs nothing and exits 78, so systemd leaves the
  tunnel `failed` until an `atsc services apply` with a usable config Atsign
  starts it.
- `atsc services status` also prints the last status, and exits 0.

They do the same for anything else in the settings file they cannot use, such
as a missing device name.

The configuration saved on the endpoint records the config Atsign it came
from: setting `config-atsign` to another Atsign removes it at the next run, so
one config Atsign's configuration never runs under another.

Whenever no configuration is in force, each run that can use the settings file
stops every tunnel. That includes when an atServer could not be reached or the
record could not be read and none is saved, and when the saved one was another
Atsign's, device's or config Atsign's. It starts `sshnpd`, if it is not
running, and logs why, only when the config Atsign has shared no configuration
record for this endpoint and none is saved; it never starts it when an atServer
could not be reached, the record could not be read, or a configuration is in
force that has `sshnpd` off.

To keep `sshnpd` stopped on an endpoint with no configuration, have the config
Atsign share a configuration for it with `sshnpd` off, or stop
`atsc services apply` from running with
`sudo systemctl disable --now atsc-apply.timer`. A `systemctl stop sshnpd` by
hand lasts only until the next run while the timer is enabled.
`sshnpd.service` stays enabled, so it also starts at boot until you run
`sudo systemctl disable sshnpd`.

`atsc services records` prints the names of the records this NoPorts reads and
writes, one line per record as `<role> <key>`, with `<device>`, `<atsign>` and
`<config>` left as placeholders; it reads no settings file and needs no
network:

```text
config @<atsign>:config.<device>.fleet.atsc@<config>
status @<config>:status.<device>.fleet.atsc@<atsign>
```

Each line names a record this NoPorts reads or writes, a role word is stable,
and lines may be added, so a script should match each line it depends on
exactly. A service that manages endpoints should run it and check those lines
before it enrolls an endpoint: an installed NoPorts that uses other record
names, or lacks the command, would never read the endpoint's configuration.

It reads the endpoint's identity (its Atsign, device name and keys) from
`/etc/noports/sshnpd.yaml`, which must name both `/atsign/atsign` and
`/device/name`. Each endpoint must have an Atsign of its own.

The endpoint's enrollment needs `<device>.fleet.atsc:rw` beside its usual
namespaces. The whole list is
`sshnp:rw,noports:rw,sshrvd:rw,<device>.fleet.atsc:rw`,
for example as `-n "..."` when it is enrolled with `at_activate enroll`, where
`<device>` is the `/device/name` of `/etc/noports/sshnpd.yaml`. The config
Atsign writes the configuration record,
`@<atsign>:config.<device>.fleet.atsc@<config>`, on its own atServer, where no
enrollment of the endpoint's Atsign can write it: the endpoint's atServer
refuses a write of a record another Atsign shares, and an endpoint's delete
reaches only its own storage, never the config Atsign's. The endpoint writes its
status as the record `@<config>:status.<device>.fleet.atsc@<atsign>`, which no
other device on the Atsign can read or write. The enrollment must hold nothing
on `atsc`, `fleet.atsc` or `*`: a grant on any of them reaches beyond this
endpoint's own two records, so the isolation between devices would not hold.
The endpoint reads only the record its config Atsign shares, by name: a record
another Atsign shares under the same name is a different record, which it never
reads. Only root on the endpoint can change `config-atsign`, and root already
holds the endpoint's keys.

The endpoint's atServer may answer a read from its copy of the config Atsign's
record; how long that copy is kept is set by the config Atsign when it shares
the record, not by the endpoint.

A managed endpoint must not be enrolled with `--key-exchange legacy` or
`--posture legacy`: it would then never be given the key to its configuration.
An enrollment without `<device>.fleet.atsc` cannot open the configuration or
write its status: `atsc services apply` keeps the last configuration running,
shares no status, logs a warning saying so, and exits 0, and `atsc services
status` shows the problem. When the config Atsign's atServer cannot be
reached, `atsc services apply` runs the configuration it has (the endpoint's
atServer's copy of the shared record, when it holds one, else the last one
applied), shares no status, and says in `atsc services status` and the journal
that the status was not shared. When the endpoint's atServer gives no answer
within 30 seconds, it keeps the last configuration running, shares no status,
and says only what it saw: that no answer came within 30 seconds while the
configuration was read.

Control Center publishes the endpoint's namespace key at `<device>.fleet.atsc`
before it approves the device, and the config Atsign seals the configuration to
it. The config Atsign publishes a key that covers the status; Control Center
keeps one at `fleet.atsc`. The status is sealed to the most specific key the
config Atsign has published, and the endpoint files the status's content key
under `<device>.fleet.atsc`. `atsc services` seeds namespace keys with the
daemon's settings, so it finds Control Center's key already published and
makes none there, and it never writes the status under legacy encryption,
whatever `allow-legacy-encryption` says. When the config Atsign has published
no key that covers the status, `atsc services apply` writes no status and logs
a warning saying so; it still runs the configuration and exits 0.

Its tunnels allow legacy encryption unless that file says
`allow-legacy-encryption: false` under `runtime`: `atsc services` reads
nothing else, so a daemon made strict with `--no-allow-legacy-encryption` on
its command line alone leaves its tunnels allowing legacy.

`sshnpd` and `atsc services` must be given the same KEM list: both read it from
`kems` under `runtime` in that file, and they differ only if `sshnpd`'s command
line or environment is edited to give another. Each program's start-up brings
the enrollment's keys into line with its own list, so two lists make them
replace each other's keys at every start.

### Installation

- `npt@.service`, `atsc-apply.service` and `atsc-apply.timer` are placed in
  `/lib/systemd/system`.
- `/usr/lib/noports/set-services-user.sh <user>` makes `<user>` the user
  `sshnpd`, the tunnels and `atsc-apply` run as: it replaces the `User=` line
  of `/etc/systemd/system/sshnpd.service.d/override.conf`, leaving its other
  lines as they are, or leaves the file as it is when that line already
  names `<user>`'s account, by name or uid; and it writes the
  `override.conf` files in `/etc/systemd/system/npt@.service.d` and
  `/etc/systemd/system/atsc-apply.service.d`. It also writes
  `/etc/polkit-1/rules.d/50-noports-services.rules`, which lets that user
  start, stop, restart and reset-failed `sshnpd.service` and the `npt@`
  units, and nothing else, and gives that user, with their primary group,
  the state directory and everything in it. It reloads systemd and restarts
  nothing: restart the daemon and the running tunnels with
  `sudo systemctl restart sshnpd 'npt@*.service'`. When it changes the
  `User=` line of `sshnpd`'s `override.conf`, it prints one line saying to
  restart `sshnpd` and check it with `systemctl status sshnpd`; it prints
  nothing when that line already names `<user>`'s account. It does not touch
  `/etc/noports/sshnpd.yaml`, so `<user>` must be able to read that file, as
  `universal.sh` arranges for the user it installs for. The install runs it
  with the `User=` of `sshnpd.service` when that user exists; the package
  ships `User=1000`, so on a host with a uid 1000 that account is the user,
  and `sshnpd`'s `override.conf` keeps `User=1000`. It refuses a user name
  that is not of letters, digits, `_` and `-`, and refuses, changing no file,
  when sshnpd's `override.conf` does not exist or has no `User=` line.
- `/usr/lib/noports/install-note.sh`, which the package's scripts run, writes
  the time the package was last installed, upgraded or reinstalled (a
  `dpkg-reconfigure` also moves it), in UTC, to
  `/var/lib/noports/installed`, and deletes the file when the package is
  removed (not when it is upgraded). Only root can change it. `atsc services
  apply` puts that time, and the NoPorts version, in the status. An endpoint
  with no such file, such as one not installed from a package, reports the
  version and no install time. A run that overlaps an upgrade can report the
  new value of one beside the old value of the other; the first run after
  the upgrade has finished reports both right.
- The rule needs polkit 0.106 or later, which the package recommends. On an
  endpoint without it, every service is reported `failing`, and the log says
  "not permitted to manage units".
- The state is kept in `/var/lib/noports/services`, which the package
  installs. Anyone on the endpoint can read the last status; the rest, such
  as the last configuration applied and the Atsign's local files, only that
  user can read. `atsc services apply` and `tunnel` refuse to run as root,
  and stop when the directory is missing, this user cannot write it, or they
  cannot tell which user they run as; run them as the user named by `User=`
  in `/etc/systemd/system/sshnpd.service.d/override.conf`.
- `atsc-apply.service` and the `npt@` units run with a private `/tmp`
  (`PrivateTmp`), so a keys file under `/tmp` or `/var/tmp` that `sshnpd` can
  read is not visible to them: keep the keys elsewhere.

### Setting up an endpoint without Control Center

Before the endpoint's first `atsc services apply`, with the `at_activate` this
package installs:

1. With the keyfile that approves enrollments of the endpoint's Atsign, make a
   passcode:

   ```sh
   at_activate otp -a @<atsign> -k <approving keyfile>
   ```

2. On the endpoint, ask for an enrollment with the whole namespace list above.
   It prints the enrollment's ID and waits for the approval:

   ```sh
   at_activate enroll -a @<atsign> -p noports -d <device> \
     -k <endpoint keyfile> -s <passcode> \
     -n "sshnp:rw,noports:rw,sshrvd:rw,<device>.fleet.atsc:rw"
   ```

3. Approve it, with the same keyfile as in step 1:

   ```sh
   at_activate approve -a @<atsign> -k <approving keyfile> -i <enrollment ID>
   ```

4. In `/etc/noports/sshnpd.yaml`, set `atsign:` and `keys:` under `atsign:`,
   `name: <device>` under `device:`, and `config-atsign:` under `services:`.
5. Run `atsc services records`. Its `config` line, with the placeholders filled
   in, is the name under which the config Atsign shares the configuration, whose
   fields are in the [noports_services README][config-fields].
6. Enable the timer, as below.

None of these commands publishes the config Atsign's key or shares the
configuration record. Until the config Atsign has shared a configuration, the
endpoint runs `sshnpd` and no tunnels; until it has published a key that covers
the status, the endpoint shares none.

[config-fields]: ../../../../noports_services/README.md#configuration

### Usage

The timer is not enabled by the install. To run `atsc services apply` 30 to
90 seconds after boot and every 5 to 6 minutes after that:

```sh
sudo systemctl enable --now atsc-apply.timer
```

To run it once now, as the user sshnpd runs as:

```sh
sudo systemctl start atsc-apply.service
```

To see the configuration in force, the configuration schemas this version
reads, the NoPorts version and when it was installed, and what each service
was doing at the last run, with no network, as any user:

```sh
atsc services status
```

Run by a user other than sshnpd's, it shows the status alone, without what
the configuration asks of each service.

The NoPorts version and install time it shows are those recorded at the last
`atsc services apply` run, not what is installed at this moment.

The status gives each service's state and how many times it restarted
since the previous run. Why a service stopped is in its journal, which
root or a member of the systemd-journal group can read:
`sudo journalctl -u npt@<name>` for a tunnel, `sudo journalctl -u sshnpd`
for the daemon.

`sshnpd.service` stays enabled, so on a configuration with the daemon off,
after a boot sshnpd runs until the first `atsc services apply`, about 30 to
90 seconds, and is then stopped again. An upgrade of the package starts it
in the same way.

The tunnels are started only by `atsc services apply`; do not enable the
`npt@` units. A tunnel whose session ends, or that cannot be set up, exits,
and systemd starts it again 3 seconds later. A tunnel the saved configuration
does not let it run (none saved, another device's, from another config Atsign,
no such tunnel, or switched off), or whose settings file cannot be used, exits
78 and systemd leaves it `failed` until the next `atsc services apply` that
wants it starts it. To view a tunnel's logs, and those of the runs of
`atsc services apply`:

```sh
journalctl -u npt@<name> -f
journalctl -u atsc-apply
```

### What it does not do

- A tunnel stopped or started by hand, or a state file edited by hand, is
  put back at the next run. A drop-in added to an `npt@` unit by hand, with
  `systemctl edit` for example, is not undone.
- Nothing runs by itself until the timer is enabled: the install does not
  enable it, the operator does, with the command above.
- A new keys passphrase in `sshnpd`'s configuration takes effect when a
  tunnel next starts, and does not by itself restart a running one. Run
  `sudo systemctl restart 'npt@*.service'` to apply it now.
- Deleting the configuration record from the config Atsign's atServer stops
  nothing: the last configuration applied stays in force.
- The status record on the atServer says only that a configuration record
  could not be read, in its `configUnreadable` field: `missingKey` when the
  endpoint's enrollment does not hold the key the configuration is sealed
  with, `other` for any other failure. It never gives the reason, and neither
  value says that waiting will help: an endpoint that was never given the key
  never reads the configuration. Why a configuration could not be read, and
  why a unit could not be stopped, is in the local status, which `atsc services
  status` prints, and in the journal. A service asked off that could not be
  stopped is reported `failing`.
- `atsc services apply` exits 1 when it could not run, such as when another
  run holds the lock or it cannot use the settings file (a missing or unusable
  `/services/config-atsign` included). Otherwise it exits 0, whatever state the
  services are in, a configuration that was turned down included.
- `atsc services tunnel` exits 78 when it cannot use the settings file or the
  saved configuration gives it no tunnel to run, and 1 when it could not run
  for any other reason.
- Removing the package leaves the polkit rule in
  `/etc/polkit-1/rules.d/50-noports-services.rules` and the state directory,
  which holds the Atsign's local files and each tunnel's arguments, without
  the keys passphrase. Delete both by hand when they are no longer wanted.
