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
`npt@<name>` unit, then shares a status with the config Atsign when the status
has changed, or the last one shared is four hours old, and then sends it a
heartbeat. This managed mode is installed by the deb and rpm packages only, for
now.

An endpoint that ran `atsc services` under 6.0.1 or earlier must be set up
again. The upgrade restarts running tunnels, and each then stops and stays
`failed`, because the settings file names no `config-atsign` (next). It starts
`sshnpd` even where the configuration had it off, and `sshnpd` stays up until
the endpoint is set up again. `atsc services status` goes on showing the last
status from before the upgrade, and `atsc services apply` has no `--file` option
any more. The endpoint's enrollment lacks the device's namespace, and its saved
configuration names no config Atsign, so the first run that can use the settings
file removes it: once the setting, the enrollment and the configuration are in
place, the next `atsc services apply` starts the tunnels. The configuration and
status records of 6.0.1 or earlier stay on the endpoint's atServer until someone
deletes them.

To manage an endpoint, add a `services:` section to `/etc/noports/sshnpd.yaml`
that names its config Atsign, the Atsign that shares the endpoint's
configuration with it and receives its status. The file as installed has no
such section.

```yaml
services:
  config-atsign: <config>
```

`'@<config>'` works too, in quotes: an unquoted `@` makes the whole file invalid
YAML, for `sshnpd` too. `sshnpd` ignores the setting. It is separate from
`access: policy:` and may be the same Atsign or another.

The setting is required, and the config Atsign must be another Atsign than the
endpoint's own: the endpoint's enrollment can write records under its own
Atsign, so it could write its own configuration. Without a usable
`config-atsign` every run of `atsc-apply.service` fails and no tunnel starts
([what each command does](#exit-statuses-and-what-stops-a-tunnel)), so leave
`atsc-apply.timer` off on an endpoint that is not managed.

The configuration saved on the endpoint records the config Atsign it came
from: setting `config-atsign` to another Atsign removes it at the next run, so
one config Atsign's configuration never runs under another. Before changing it,
share the configuration from the new config Atsign, so that the tunnels do not
stop in between. A mistyped name that is a valid Atsign is such a change too.
The status last shared with the old one stays on the endpoint's atServer, and
the old one's atServer keeps its copy. Deleting the status record on the
endpoint's atServer removes that copy too, if the old one's atServer can be
reached. Each content key the status was sealed with is a record of its own,
`@<config>:<id>.__ck.<device>.fleet.atsc@<atsign>`, and it and the old one's
copy of it stay until that record is deleted too.

Whenever no configuration is in force, each run that can use the settings file
stops every tunnel. That includes when the record could not be read and none is
saved, and when the saved one was not valid, or was another Atsign's, device's
or config Atsign's. It starts `sshnpd`, if it is not running, and logs why, only
when the config Atsign has shared no configuration record for this endpoint and
none is saved; it never starts it when the record could not be read, or a
configuration is in force that has `sshnpd` off.

To keep `sshnpd` stopped on an endpoint with no configuration, have the config
Atsign share a configuration for it with `sshnpd` off, or stop
`atsc services apply` from running with
`sudo systemctl disable --now atsc-apply.timer` and, if a run is staying,
`sudo systemctl stop atsc-apply.service`. A `systemctl stop sshnpd` by hand
lasts only until the next run while the timer is enabled, or, while a run
[stays](#a-run-that-stays), a few seconds, or until its next heartbeat when that
run started `sshnpd` itself.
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

How long the endpoint's atServer may answer a read from its copy of the config
Atsign's record is the `ttr` the config Atsign sets on that record, so a run
that does not [stay](#a-run-that-stays) picks a change up at the first run after
that copy expires. A record shared with no
`ttr` is not copied, so each run reads it from the config Atsign's atServer. A
`ttr` of -1 gives the copy no expiry.

A managed endpoint must not be enrolled with `--key-exchange legacy` or
`--posture legacy`: it would then never be given the key to its configuration.
An enrollment without `<device>.fleet.atsc` cannot open the configuration or
share its status.

A run shares its status only when something other than its time, `at`, differs
from the accepted status the endpoint keeps in
`/var/lib/noports/services/accepted.json`, when it keeps none, or when the
accepted one is four hours old or is dated later than the endpoint's clock. So
the time in the shared status is that of the run that shared it, not of the last
run, and a status record that is deleted is shared again when the status changes
or the accepted one is four hours old. A status write that is refused, fails,
gets no answer or is interrupted leaves the endpoint with no accepted status, so
the next run shares the status even if it has returned to an earlier one.

A run then sends the config Atsign a heartbeat, a notification named
`@<config>:heartbeat.<device>.fleet.atsc@<atsign>`, whether or not it shared a
status, and a run that [stays](#a-run-that-stays) sends another every 5 minutes.
A run that [cannot write its files](#exit-statuses-and-what-stops-a-tunnel) may
end before it does.
It is not a record: it is unencrypted, expires after two minutes, and is
ephemeral where the atServers support that, so that they store it nowhere.
Its value is the `id` of the accepted status the endpoint keeps, and it has no
value when the endpoint keeps none. The `id` is random, says nothing of what the
status holds, and is new each time a status is shared. The heartbeat says that
the endpoint is alive, and which status it keeps; only the status says what is
running.

When the configuration cannot be read, for any reason, `atsc services apply`
keeps the last configuration running and still shares its status when it is to
be shared, as above. When the status cannot be shared or the heartbeat cannot
be sent, it carries on too. Each way it exits 0, and the next run tries again,
or a run that [stays](#a-run-that-stays) does; a heartbeat that was not sent is
not sent again. The journal and `atsc services status` say so, with the error
as it was given:

```text
The configuration could not be read in this run: <error>
The status was not shared in this run: <error>
The heartbeat was not sent to <config> in this run: <error>
```

When opening the connection, reading, sharing or sending the heartbeat takes
more than 30 seconds, the error is
`TimeoutException: no answer came within 30 seconds`. The status keeps the
first 200 characters of each message; the journal has it whole.

Whoever manages the endpoint publishes its namespace key at
`<device>.fleet.atsc` before approving the device, seals the configuration to
it, and publishes, as the config Atsign, a key that covers the status, such as
one at `fleet.atsc`. The status is sealed to the most specific key the config
Atsign has published, and the endpoint files the status's content key under
`<device>.fleet.atsc`. `atsc services` seeds namespace keys with the daemon's
settings: it finds the device's key already published when whoever approved the
enrollment published it, and it publishes the daemon's namespace keys when they
are not there yet. It never writes the
status under legacy encryption, whatever `allow-legacy-encryption` says. When
the config Atsign has published no key that covers the status, `atsc services
apply` writes no status and logs a warning saying so, which names the status's
own namespace, `<device>.fleet.atsc`, though a key at `fleet.atsc` covers it; it
still runs the configuration and exits 0.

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
  and `sshnpd`'s `override.conf` keeps `User=1000`. It writes the account's
  numeric uid into every `User=` line (each systemd version accepts a uid;
  names with a dot are refused before v245, and a fully numeric name would
  be read as a uid); the account's name appears only in the polkit rule,
  and a name holding whitespace, quotes, slashes, `&` or `\` is refused
  there, changing no file. It also refuses, changing no file, when sshnpd's
  `override.conf` does not exist or has no `User=` line.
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

### Usage

The timer is not enabled by the install. To run `atsc services apply` 30 to
90 seconds after boot, and again as each run ends (every 5 to 6 minutes when
runs do not [stay](#a-run-that-stays)):

```sh
sudo systemctl enable --now atsc-apply.timer
```

To run it now, as the user sshnpd runs as, when no run is there:

```sh
sudo systemctl start --no-block atsc-apply.service
```

Without `--no-block` that waits until the run has ended, which for a run that
[stays](#a-run-that-stays) is 10 minutes after its start. systemd ends a run
that has not ended 15 minutes after its start, and the timer starts the next.

To see the configuration in force, the configuration schemas this version
reads, the NoPorts version and when it was installed, and what each service
was doing at the last run, with no network, as any user:

```sh
atsc services status
```

While a run stays, that is what it last found, and the time shown moves on when
something changes and with each heartbeat.

Run by a user other than sshnpd's, it shows the status alone, without what
the configuration asks of each service. A user who cannot read the settings
file also sees one line, on standard error, saying that it could not be read.

The NoPorts version and install time it shows are those recorded at the last
`atsc services apply` run, not what is installed at this moment.

The status gives each service's state and how many times it has been seen
to restart in total. A service is `failing` when starting, stopping or
restarting it failed in that run, or when it is asked on and was not running
when the run looked or restarted in the last 10 minutes. A run that starts or
restarts a service waits 5 seconds before it looks. Why a service stopped is in
its journal, which root or a member of the systemd-journal group can read:
`sudo journalctl -u npt@<name>` for a tunnel, `sudo journalctl -u sshnpd`
for the daemon.

`sshnpd.service` stays enabled, so on a configuration with the daemon off,
after a boot sshnpd runs until the first `atsc services apply`, about 30 to
90 seconds, and is then stopped again. An upgrade of the package starts it
in the same way. With no usable `config-atsign`, `atsc services apply` cannot
run, and `sshnpd` stays up until the endpoint is set up again.

The tunnels are started only by `atsc services apply`; do not enable the
`npt@` units. A tunnel whose session ends, or that cannot be set up, exits,
and systemd starts it again 3 seconds later, unless `atsc services tunnel`
[refuses to run it](#exit-statuses-and-what-stops-a-tunnel). To view a tunnel's
logs, and those of the runs of `atsc services apply`:

```sh
journalctl -u npt@<name> -f
journalctl -u atsc-apply
```

### A run that stays

By default each run stays, whether the timer started it or someone did by hand,
so that a change of the configuration is applied, and a service that stopped is
started again, within seconds. `atsc services apply` typed at a terminal prints
the status when it ends, and Ctrl-C ends it. To end each run after one pass, so that both wait for the next run, set
`stay` to `false` in `/etc/noports/sshnpd.yaml`:

```yaml
services:
  config-atsign: <config>
  stay: false
```

A run that stays does what any run does, and then goes on until 10 minutes
after its start:

- it reads the configuration again, at most every 5 seconds, when its atServer
  says that the config Atsign wrote the record, and applies what it reads. Such
  a read goes to the config Atsign's atServer, whatever the record's `ttr`;
- it looks at the daemon and the tunnels every 5 seconds, and starts or stops
  each as the configuration asks. One that goes down again after the run started
  it is `failing`, and is started again only when the configuration is next
  read. A start or stop that failed is tried again only then too. A look starts
  two `systemctl` processes, however many tunnels there are, and a third when
  the run has started something;
- it shares its status whenever that has changed, but one in which only totals
  of restarts have risen waits for the next heartbeat. A write that was not
  accepted is tried again with the next heartbeat, or as soon as more changes;
- it sends a heartbeat every 5 minutes, and first reads the configuration
  again, as a new run would.

Then it exits 0 and the timer starts the next run within seconds. So while the
timer is enabled a run is nearly always there, and the endpoint keeps one more
process, and two connections to its atServer, for 10 minutes at a time.

`atsc services apply` typed at a terminal holds the lock for as long as it
stays. Each run the timer starts meanwhile gives up after a minute and exits 1,
so `atsc-apply.service` shows `failed` until a run of its own has ended.

`stay` is `true`, the default, or `false`; with any other value a command cannot
use the settings file. A run that stays ends within seconds of a change to the
file, and says so in the journal; the next run uses the new settings. The timer
starts that run when it is next due, which can be up to about 6 minutes later.

A run that never opened its connection to its atServer, or cannot watch the
configuration, does not stay: the journal says so, and the timer starts the next
run 5 to 6 minutes after that one started. When the connection is lost later,
the run goes on watching the services. It reads the configuration again when it
is next told of a write, and with its next heartbeat.

Stopping the unit, with `sudo systemctl stop atsc-apply.service`, is clean: the
run finishes what it is doing to the services and ends, usually within seconds,
without sharing a status. `sshnpd` and the tunnels keep running, and the timer
starts the next run when that is due. A run that does not stay is stopped in the
same way. An upgrade of the package stops whichever run is going, and the first
run after it uses the new version.

Only one run works at a time. While one stays,
`sudo systemctl start atsc-apply.service` starts no other and waits for it to
end, and `atsc services apply` run by hand gives up after 60 seconds, saying
that another run holds the lock. To have a run start afresh, stop the unit and
start it again.

### Exit statuses and what stops a tunnel

A command that cannot use the settings file, for its `config-atsign` or anything
else, says why on standard error, which is the journal for the units.

- `atsc services apply` exits 0 when it ran, whatever state the services are in,
  a configuration that was turned down included. It exits 1 when it could not
  run, such as when another run holds the lock or it cannot use the settings
  file; in both of those it starts and stops nothing, reads no record and shares
  no status, and a tunnel that is already running is left running. It also exits
  1 at the first file it cannot write in `/var/lib/noports/services`, and does
  nothing after that, so it may already have shared its status or sent its
  heartbeat. A run that is asked to stop, by systemd or with Ctrl-C, finishes
  what it is doing to the services, shares nothing more and exits 0.
- `atsc services tunnel` exits 78 when it cannot use the settings file, or the
  saved configuration gives it no tunnel to run: none is saved, it is not valid,
  another device's or from another config Atsign, or it does not list the tunnel
  or has it switched off. systemd then leaves the tunnel `failed` until an
  `atsc services apply` that wants it starts it. It exits 1 when it could not
  run for any other reason, and systemd starts it again.
- `atsc services status` prints the last status and exits 0, whether or not it
  can use the settings file. It exits 1 when the last status's file cannot be
  opened or is not text; a damaged one it reports as one that could not be read,
  and exits 0.

### What it does not do

- A tunnel stopped or started by hand, or a state file edited by hand, is
  put back at the next run; while a run stays, the tunnel is put back
  [sooner](#a-run-that-stays). A drop-in added to an `npt@` unit by hand, with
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
- Removing the package leaves the polkit rule in
  `/etc/polkit-1/rules.d/50-noports-services.rules` and the state directory,
  which holds the Atsign's local files and each tunnel's arguments, without
  the keys passphrase. Delete both by hand when they are no longer wanted.
