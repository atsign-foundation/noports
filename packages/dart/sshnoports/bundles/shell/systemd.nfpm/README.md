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

`atsc services apply` reads this endpoint's configuration from its own
atServer and starts and stops `sshnpd` and the tunnels it lists, each as an
`npt@<name>` unit, then writes a status. This managed mode comes with
NoPorts v6.0.1 and is installed by the deb and rpm packages only, for now.

It reads the endpoint's identity (its Atsign, device name and keys) from
`/etc/noports/sshnpd.yaml`, which must name both `/atsign/atsign` and
`/device/name`. Each endpoint must have an Atsign of its own: devices that
share an Atsign could write one another's configuration.

Its tunnels allow legacy encryption unless that file says
`allow-legacy-encryption: false` under `runtime`: `atsc services` reads
nothing else, so a daemon made strict with `--no-allow-legacy-encryption` on
its command line alone leaves its tunnels allowing legacy.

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

To apply a configuration from a file, for a demo, run it as that user:

```sh
sudo -u <user> atsc services apply --file tunnels.json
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
`npt@` units. A tunnel that cannot be set up, or whose session ends, exits,
and systemd starts it again 3 seconds later. To view a tunnel's logs, and
those of the runs of `atsc services apply`:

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
- Deleting the configuration record from the atServer stops nothing: the
  last configuration applied stays in force.
- A configuration applied with `--file` is replaced at the next run when the
  endpoint's atServer holds a configuration.
- The status record on the atServer has no field for why a run could not do
  something, such as a configuration record that could not be read or a
  unit that could not be stopped. The reason is in the local status, which
  `atsc services status` prints, and in the journal. A service asked off
  that could not be stopped is reported `failing`.
- `atsc services apply` exits 0 whenever it ran, whatever state the
  services are in, a configuration on the atServer turned down included. It
  exits 1 only when it could not run, or when a configuration given with
  `--file` was turned down.
- Removing the package leaves the polkit rule in
  `/etc/polkit-1/rules.d/50-noports-services.rules` and the state directory,
  which holds the Atsign's local files and each tunnel's arguments, without
  the keys passphrase. Delete both by hand when they are no longer wanted.
