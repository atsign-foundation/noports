# Systemd Units

This directory contains systemd unit definitions for running various
components of the NoPorts suite that will be installed using packages
created by nfpm.

## sshnpd

### Installation

The `sshnpd.service` file is placed in `/usr/lib/systemd/system`.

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
`npt@<name>` unit, then writes a status. It takes the endpoint's Atsign,
device name and keys from `/etc/noports/sshnpd.yaml`, which must name both
`/atsign/atsign` and `/device/name`.

### Installation

- `npt@.service`, `atsc-apply.service` and `atsc-apply.timer` are placed in
  `/usr/lib/systemd/system`.
- Each unit's user is set in its `override.conf` in
  `/etc/systemd/system/npt@.service.d` and
  `/etc/systemd/system/atsc-apply.service.d`; it must be the user sshnpd
  runs as.
- `50-noports-services.rules` is placed in `/etc/polkit-1/rules.d`. It lets
  that user start, stop and restart `sshnpd.service` and the `npt@` units,
  and nothing else. The package's install names the user from the `User=` of
  `sshnpd.service`; if you change that user, change the name in this file
  too.
- The state, including the last configuration applied, is kept in
  `/var/lib/noports/services`.

### Usage

The timer is not enabled by the install. To run `atsc services apply` 30
seconds after boot and every 5 minutes after that:

```sh
sudo systemctl enable --now atsc-apply.timer
```

To run it once now, as the user sshnpd runs as:

```sh
sudo systemctl start atsc-apply.service
```

To see the configuration in force and what each service is doing, with no
network:

```sh
atsc services status
```

The tunnels are started only by `atsc services apply`; do not enable the
`npt@` units. To view a tunnel's logs:

```sh
journalctl -u npt@<name> -f
```
