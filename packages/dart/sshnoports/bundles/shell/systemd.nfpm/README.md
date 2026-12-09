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
`npt@<name>` unit, then writes a status. This managed mode is installed by
the deb and rpm packages only, for now.

It reads the endpoint's identity (its Atsign, device name and keys) from
`/etc/noports/sshnpd.yaml`, which must name both `/atsign/atsign` and
`/device/name`. Each endpoint must have an Atsign of its own: devices that
share an Atsign could write one another's configuration.

### Installation

- `npt@.service`, `atsc-apply.service` and `atsc-apply.timer` are placed in
  `/lib/systemd/system`.
- `/usr/lib/noports/set-services-user.sh <user>` makes `<user>` the user the
  tunnels and `atsc-apply` run as, in the `override.conf` files in
  `/etc/systemd/system/npt@.service.d` and
  `/etc/systemd/system/atsc-apply.service.d`. It also writes
  `/etc/polkit-1/rules.d/50-noports-services.rules`, which lets that user
  start, stop and restart `sshnpd.service` and the `npt@` units, and nothing
  else. The install runs it with the `User=` of `sshnpd.service`; run it
  again if you change that user.
- The rule needs polkit 0.106 or later, which the package recommends. On an
  endpoint without it, every service is reported `failing`, and the log says
  "not permitted to manage units".
- The state is kept in `/var/lib/noports/services`. Anyone on the endpoint
  can read the last status; the rest, such as the last configuration
  applied and the Atsign's local files, only that user can read.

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

To see the configuration in force and what each service was doing at the
last run, with no network, as any user:

```sh
atsc services status
```

Run by a user other than sshnpd's, it shows the status alone, without what
the configuration asks of each service.

`sshnpd.service` stays enabled, so on a configuration with the daemon off,
after a boot sshnpd runs until the first `atsc services apply`, about 30 to
90 seconds, and is then stopped again.

The tunnels are started only by `atsc services apply`; do not enable the
`npt@` units. A drop-in added to an `npt@` unit by hand is not undone. To
view a tunnel's logs:

```sh
journalctl -u npt@<name> -f
```
