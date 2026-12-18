---
icon: square-sliders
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

# sshnpd configuration

### TL;DR

```
sshnpd -m @<_client> -a @<_device> -d <name> 
```

{% hint style="info" %}
Replace the \<??> with your specific Atsign details
{% endhint %}

### Overview

sshnpd is the daemon that runs on a device to facilitate access using NoPorts.

### The three main parameters

These mainly mirror the parameters from [sshnp](../basic-usage-1/), but there's one fewer as the socket rendezvous is only ever set by the client.

### 1. -a, --atsign

This argument is the device address, a.k.a. the to address, since this is the address that the device is associated with. This argument is mandatory, in the form of an Atsign. For example:

```
sshnpd ... -a @alice_device ...
```

### 2a. -m, --manager, --managers

This is the address of the client(s) that will be allowed to connect to the device. For example:

```
sshnpd ... -m @alice_client ...
```

### 2b. -p, --policy-manager

As an alternative to defining a list of managers a policy manager can be used, and the policy defined on that manager will describe which clients are allowed to connect. For example:

```
sshnpd ... -p @alice_policy ...
```

The policy manager needs rules for this daemon's Atsign. A policy service doesn't answer a daemon it has no rules for, so each of that daemon's checks waits about 10 seconds and is then denied.

A daemon whose enrollment covers only its own device's namespaces asks under a key named for its device. A policy service on an earlier release does not read that key, so upgrade the policy service before enrolling a daemon for its device alone. Every other daemon asks under the key every device shares. A Dart daemon whose device name can name a namespace of its own learns its enrollment's grants when it starts, with or without a policy service: from its keys when they record them, and otherwise from its atServer. If it cannot learn them it does not start, and says why. The C and Arduino daemons use the key names every device shares for now, whatever their enrollment covers, so a device enrolled for its own namespaces alone needs the Dart daemon.

A policy service with event logging shares its events config with the daemon, and the daemon sends events only once it has one. A daemon enrolled for its device alone reads a config named for its device: each one the policy service shares expires after 24 hours, and the policy service shares it again when the daemon reports in and its last share is more than 12 hours old. So such a daemon started more than 24 hours after its policy service last shared its config, for example after the policy service went back to an earlier release, finds none and sends no events. A daemon that already holds a config keeps it until it restarts.

### Devices that share an Atsign

Every device you enrol on an Atsign as these guides describe can read and write that Atsign's NoPorts records, including the records the other devices on it use. Treat the Atsign as the trust boundary: put devices on one Atsign only when they trust each other, and give each device an Atsign of its own when they must not.

A device that runs only the daemon, and never opens a tunnel to another device, can be enrolled for its own records alone. Give `at_activate enroll` the device's own namespaces in place of both `sshnp` and `sshrvd`: `-n "<device>.sshnp:rw,<device>.devices.policy.sshnp:rw,<device>.sessions.relays.sshnp:rw"`. This works only for a device name that has no dot in it, does not start with `__`, and is not one of `policy`, `logging`, `relays`, `session_mutexes`, `profiles`, `cached_pks`, `policy_v2` or `heartbeat`: a grant named for one of those would cover records that other devices and services use. Such a device needs the Dart daemon, and cannot be used to open tunnels: a client names each session request for the device it is asking, which an enrollment for one device's records cannot write.

### 3. -d, --device

The device name. This is used to associate multiple devices with the same Atsign. By default the value is `default` so unless you want that as the device name you will need to include this parameter. For example:

```
sshnpd ... -d my_device ...
```

### Putting it all together

An example of a complete command might look like this:

```
sshnpd -a @alice_device -m @alice_client -d my_server
```

### Running the daemon as a service

The daemon should normally be run as a service so that it starts up automatically and can be restarted if it should fail.

Most mainstream Linux distributions use [systemd](https://en.wikipedia.org/wiki/Systemd) to manage services, and we provide a systemd unit file that's configured by the universal installer. That file can be edited after installation to customize or add additional options. For distributions such as OpenWrt we provide config and init files that can be customized with a text editor or configured through the web admin interface.

### Additional Configuration

The rest of the configuration for `sshnpd` is contained in a separate guide:

{% content-ref url="daemon-additional-configuration.md" %}
[daemon-additional-configuration.md](daemon-additional-configuration.md)
{% endcontent-ref %}

### Modifying your device's systemd unit&#x20;

If you installed sshnpd through the universal installer, then you can modify the `/etc/systemd/system/sshnpd.service.d/override.conf`  file to take advantage of the configurations and options listed above to tailor sshnpd to your needs.

Lots of configuration can be done to sshnpd by editing this file, such as changing the user that sshnpd runs as, changing the Atsign, enabling/disabling verbose logging, and more.

Below is a sample `override.conf` file:

```sh
# MANDATORY: User to run the daemon as
User=bob

# MANDATORY: Manager (client) or policy manager address (atSign)
Environment=manager_atsign="@alice"

# MANDATORY: Device address (atSign)
Environment=device_atsign="@bob"

# OPTIONAL: Delegated access policy management
Environment=delegate_policy=""

# Device name
Environment=device_name="atsign"

# Comment if you don't want the daemon to add the public keys authorized
# Atsigns send it to authorized_keys, each on a line allowing logins only
# from this device's loopback address
Environment=s="-s"

# Comment to disable verbose logging
Environment=v="-v"

# Any additional command line arguments for sshnpd
Environment=additional_args=""
```

Adding additional arguments is as simple as modifying the `Environment=additional_args=""`string found inside of `override.conf` .

The example below adds the `--permit-open` to the string of additional args which enables clients to access ports 22, 3389, and 2221 on localhost.

```sh
# Any additional command line arguments for sshnpd
Environment=additional_args="--permit-open \"localhost:22,localhost:3389,localhost:2221\""
```

Don't forget to update sshnpd by executing by executing the following. May require sudo.

```sh
systemctl daemon-reload
systemctl restart sshnpd.service
```

