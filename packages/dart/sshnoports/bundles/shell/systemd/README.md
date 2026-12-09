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
/usr/local/bin/sshnpd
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

`atsc services apply` reads this endpoint's configuration from its own
atServer and starts and stops `sshnpd` and the tunnels it lists, each as an
`npt@<name>` unit, then writes a status. It takes the endpoint's Atsign,
device name and keys from `/etc/noports/sshnpd.yaml` (or the file given with
`--config`), which must name both `/atsign/atsign` and `/device/name`.

### Installation

- `npt@.service`, `atsc-apply.service` and `atsc-apply.timer` should be
  placed in `/etc/systemd/system` (as root).
- Put each `override.conf` in `/etc/systemd/system/npt@.service.d` and
  `/etc/systemd/system/atsc-apply.service.d`, and set its `User=` to the
  user sshnpd runs as.
- Copy `50-noports-services.rules` to `/etc/polkit-1/rules.d` and replace
  `NOPORTS_USER` with that user's name. It lets that user start, stop and
  restart `sshnpd.service` and the `npt@` units, and nothing else.
- Then run `sudo systemctl daemon-reload`.

### Usage

To run `atsc services apply` 30 seconds after boot and every 5 minutes after
that:

```sh
sudo systemctl enable --now atsc-apply.timer
```

To see the configuration in force and what each service is doing, with no
network:

```sh
/usr/local/bin/atsc services status
```

The tunnels are started only by `atsc services apply`; do not enable the
`npt@` units.
