---
description: How we use systemd
layout:
  width: default
  title:
    visible: true
  description:
    visible: true
  tableOfContents:
    visible: true
  outline:
    visible: true
  pagination:
    visible: false
  metadata:
    visible: true
  tags:
    visible: true
  actions:
    visible: true
---

# Systemd Unit

[systemd](https://en.wikipedia.org/wiki/Systemd) has become the standard way of defining and managing services on all major Linux distributions. Our .deb and .rpm packages will automatically install a systemd unit for the NoPorts daemon `sshnpd` into `/lib/systemd/system/sshnpd.service`:

```systemd
[Unit]
Description=NoPorts Daemon
After=network-online.target
After=nss-user-lookup.target
OnFailure=sshnpd-retry.timer

[Install]
WantedBy=multi-user.target

[Service]
Type=simple
Restart=always
RestartSec=3
RestartPreventExitStatus=78 217
KillMode=process

# The line below runs the sshnpd service, with the config from
# /etc/noports/sshnpd.yaml
ExecStart=/usr/bin/sshnpd
```

Installing or upgrading the package enables the daemon and restarts it on the installed version; only removing the package stops and disables it.

When the daemon stops, systemd starts it again 3 seconds later, so that a daemon that lost its network or its atServer comes back by itself. A daemon that cannot run as installed is not restarted at once: when its options and `/etc/noports/sshnpd.yaml` do not resolve it exits with status 78, and when the user in `User=` does not exist systemd fails it with status 217. `sshnpd-retry.timer`, also in `/lib/systemd/system`, then starts it again every 5 minutes until it runs or you stop it with `sudo systemctl stop sshnpd`.

### override.conf

We also create an `/etc/systemd/system/sshnpd.service.d/override.conf` that's primarily used to set the username that NoPorts runs as. The template (without comments) is:

```systemd
[Service]
User=1000
```

On a host with a uid 1000 the package leaves `User=1000` as it is, so the daemon runs as that account; `universal.sh` names the user running the install script. When the user it names does not exist, the install says so. To name the user, or change it to another one, on a host where NoPorts was installed from the deb or rpm package, run `sudo /usr/lib/noports/set-services-user.sh <user>`, which comes with the package and also makes it the user the `npt@` tunnels and `atsc services apply` run as, and prints a line saying to restart `sshnpd` and check it with `systemctl status sshnpd` when it changes the user the daemon runs as, then `sudo systemctl restart sshnpd`. The script does not change `/etc/noports/sshnpd.yaml`, so that user must be able to read it: if the daemon fails to start as that user, check `journalctl -u sshnpd` and that file's group and mode. On other installs, or to edit the file by hand, run `sudo systemctl edit sshnpd` . Once changes have been made then run `sudo systemctl daemon-reload` to pick up the changes then `sudo systemctl restart sshnpd` to restart the daemon. You can follow the daemon logs with `journalctl -u sshnpd -f` .

### NoPorts daemon config - sshnpd.yaml

The expected location for NoPorts daemon config is at `/etc/noports/sshnpd.yaml` and that file should be edited to reflect your choice of device and client names etc. At a minimum the sections marked `TODO` must be filled out correctly.

#### Config migration

Previous versions of NoPorts put config into environment variables in systemd units and then passed those into command line arguments for the daemon.

When upgrading with `universal.sh` those variables will be migrated from the systemd units to `sshnpd.yaml` . If you've created a very complex config please check that the migration has completed correctly.
