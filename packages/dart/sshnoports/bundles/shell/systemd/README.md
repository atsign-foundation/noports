# Systemd Units

This directory contains systemd unit definitions for running various
components of the NoPorts suite.

## sshnpd

### Installation

The `sshnpd.service` file should be placed in `/etc/systemd/system` (as root).

The `sshnpd.service` unit `override.conf` can be modified by running:

```sh
sudo systemctl edit sshnpd
```

It should be edited to use the appropriate host and client atSigns, (The
boilerplate uses @device_atsign @manager_atsign) as well as the devicename.
Also change the username and make sure that username running sshnpd has the
.atkeys file in place at '~/.atsign/keys'.

`sshnpd` is a script that runs the `atsc` installed beside it, and `sshnpd`
starts the `srv` installed there too.
Run the following command to view full usage information of sshnpd:
```sh
/usr/local/bin/sshnpd --help
```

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

The `srvd.service` file should be placed in `/etc/systemd/system` (as root).

The `srvd.service` unit `override.conf` can be modified by running:

```sh
sudo systemctl edit ssrvd
```

It should be edited to use the appropriate atSign,
(The boilerplate uses @atsign) as well as the internet address.
Also change the username and make sure that username running srvd has the
.atkeys file in place at '~/.atsign/keys'.

`srvd` is a script that runs the `atsc` installed beside it.
Run the following command to view full usage information of srvd:

```sh
/usr/local/bin/srvd
```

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

`atsc services apply` reads an endpoint's configuration from the record its
config Atsign shares with it, and starts and stops `sshnpd` and the tunnels it
lists, each as an `npt@<name>` unit, then shares a status with the config
Atsign and sends it a heartbeat. This managed mode is installed by the deb and
rpm packages only, for now, from the unit files in `../systemd.nfpm`;
`install.sh` does not install them.

Managed mode reads the endpoint's identity (its Atsign, device name and
keys) and its config Atsign (`services:` `config-atsign: <config>`) from
`/etc/noports/sshnpd.yaml`, which the `sshnpd.service` in this folder does not
use: it takes them from its `override.conf`. Each endpoint must have an Atsign
of its own, and the config Atsign must be another Atsign. The record names, the
enrollment grant and the keys are in the `systemd.nfpm` README.

Its tunnels allow legacy encryption unless that file says
`allow-legacy-encryption: false` under `runtime`: `atsc services` reads
nothing else, so a daemon made strict with `--no-allow-legacy-encryption` on
its command line alone leaves its tunnels allowing legacy.

`sshnpd` and `atsc services` must be given the same KEM list: both read it from
`kems` under `runtime` in that file, and they differ only if `sshnpd`'s command
line or environment is edited to give another. Each program's start-up brings
the enrollment's keys into line with its own list, so two lists make them
replace each other's keys at every start.
