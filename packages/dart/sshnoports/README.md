<a href="https://atsign.com#gh-light-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2022/05/atsign-logo-horizontal-color2022.svg#gh-light-mode-only" alt="The Atsign Foundation"></a><a href="https://atsign.com#gh-dark-mode-only"><img width=250px src="https://atsign.com/wp-content/uploads/2023/08/atsign-logo-horizontal-reverse2022-Color.svg#gh-dark-mode-only" alt="The Atsign Foundation"></a>

[![GitHub License](https://img.shields.io/badge/license-BSD3-blue.svg)](./LICENSE)
[![OpenSSF Scorecard](https://api.securityscorecards.dev/projects/github.com/atsign-foundation/noports/badge)](https://api.securityscorecards.dev/projects/github.com/atsign-foundation/noports)
[![SLSA 3](https://slsa.dev/images/gh-badge-level3.svg)](https://slsa.dev)

# NoPorts CLI Binaries

This is the source code for the NoPorts Command Line Interface (CLI) binaries.
See [the website](https://noports.com) for more information, or its companion
[documentation site](https://docs.noports.com) for technical and usage
information.

## Quick demo
![sshnp](https://github.com/atsign-foundation/noports/assets/6131216/4ff005f1-230e-4621-9b33-f834caa9a1d1)


A Linux or macOS release holds two binaries, `atsc` and `srv`, and a short
`sh` script for each program, named after it. Each script runs `atsc` with
the program's name, so `./sshnpd -a @device` runs `atsc sshnpd -a @device`.
A script runs the `atsc` in its own directory, after following any symbolic
links to the script, so keep `atsc`, `srv` and the scripts together. The
`debug` directory holds a build of `atsc` whose `srvd` accepts `--snoop`,
which logs the traffic it relays, and a `srvd` script that runs it.

A Windows release holds `atsc.exe`, `srv.exe` and a small launcher `.exe` for
each program but `srvd`, named after it, so `sshnp.exe -t @device` runs
`atsc.exe sshnp -t @device`, and `atsc.exe srvd` runs the relay. A launcher
runs the `atsc.exe` in its own folder, after following any symbolic link to
the launcher, so keep them together. The `sshnpd` Windows service runs
`atsc.exe sshnpd` directly.

To run a program from source, give its name to `bin/atsc.dart`:
`dart run bin/atsc.dart npt --help`.

The main programs are:-

`at_activate`  : Command line tool to "cut" your atSigns cryptographic keys and place them in ~/.atsign/keys with .atKeys extension

`sshnpd` : The daemon that runs on the remote device

`sshnp`  : The client that sets up a connection to the device which you
can then ssh to via your localhost interface

`srvd` : This daemon acts as a rendezvous service and provides Internet routable IP/Ports for sshnpd and srv to connect to

`srv`  : This client is called by sshnp to connect the local sshd to the rendezvous point

To get going you just need two (or three if you want to use your own srvd service) atSigns and their .atKeys files and the
programs (from the 
[latest release](https://github.com/atsign-foundation/noports/releases)).
Once you have the atSigns (free or paid atSigns from [atsign.com](https://atsign.com)), unpack the release
on each machine and put the keys in `~/.atsign/keys` directory. You will need
a device atSign and a manager atSign, but each device can also have a unique
device name using the --device argument.

Once in place you can start up the daemon first on the remote device.
Remember to start the daemon on start up using rc.local script or similar, examples can be found in the templates directory in this package and in the release tar files.
The daemon machine has to be running sshd even if only listening on localhost on an open port.

`sshnpd.sh` : bash script
`tmux-sshnpd.sh` : bash script that uses `tmux` to provide realtime logging/view of the running daemon

```
./sshnpd --atsign <@your_devices_atsign> --manager <@your_manager_atsign> \
--device <iot_device_name> -u -s
```

Once that has started up you can run the client code from another machine.

```
./sshnp --from <@your_manager_atsign> --to <@your_devices_atsign>  \
--host <atSign of srvd>  --device <iot_device_name> -s <>
```

The --host specifies the atSign of the srvd, the NoPorts relay that both machines connect out to. If everything goes to plan the client
will complete and tell you how to connect to the remote host for example.

Example command would be:-
```
./sshnp -f @cconstab -t @ssh_1 -d orac  -h @stream -s id_ed25519.pub
```
Which would output 
```
ssh -p 39011 cconstab@localhost -i /home/cconstab/.ssh/id_ed25519
```

When you run this you will be connected to the remote machine through a
NoPorts relay, which the remote device connects out to.

If you want to do this in a single command use `$(<command>)` for example, note you can specify a ssh public key so you do not get asked for passwords. Use `ssh-keygen` to generate a new ssh key if you do not have one already to access the remote sshd.

```
$(./sshnp -f @myclient -t @myserver -d mymachine -h @myrz -s id_ed25519.pub)
```

Atsign provides a srvd service but if you want to run your own `srvd` you will need a machine that has an internet IP and all ports 1024-65535 unfirewalled and an atSign for the daemon to use.

To run your own rendezvous service, simply run the `srvd` script, which runs `atsc srvd`.  You may omit the manager atSign to allow all atSigns to use your rendezvous service. To snoop on traffic passing through the service, run `debug/srvd` with `--snoop` (`-s`): only the debug build of `atsc` has that flag. 
```
./srvd --atsign <@your_srvd_atsign> --manager <@manager_atsign> --ip <FQDN/IP address sent to clients>  
```

If the relay runs with an enrollment rather than its Atsign's primary keys, enroll it for `sshrvd:rw` and `relays.sshnp:rw`. From v6.0.0 a relay serves `relays.sshnp` as well as `sshrvd`. It learns its enrollment's grants when it starts, from its keys when they record them and otherwise from its atServer, and does not start if it cannot learn them or if they do not include `sshrvd:rw`. A relay enrolled without `relays.sshnp:rw` still starts, serves `sshrvd` alone, and logs which keys its enrollment cannot write.

A daemon whose enrollment covers only its own device's namespaces sends each session's logging config to the relay under `relays.sshnp`, and every other daemon under `sshrvd`, so a relay that does not serve `relays.sshnp` logs no events for the sessions of daemons enrolled for their device alone.

If you can now login using sshnp then you can now turn off sshd from listening on all external interfaces, and instead have ssh listen only on 127.0.0.1.

That is easily done by editing `/etc/ssh/sshd_config`  

```
#Port 22
#AddressFamily any
ListenAddress 127.0.0.1
#ListenAddress ::
```

And restarting the ssh daemon. Please make sure you start the sshnpd on
startup and reboot and check. As this is beta code it is suggested to
wrap the daemon in a shell script or have sysctld make sure it is running. 

My preference whilst testing was to run the daemon in TMUX so that it is easy
to see the logs (-v).


### sshnpd (daemon) in a docker container

The daemon can also be deployed as part of a pre-built docker container,
that also has a number of networking tools installed. The container image
is located on Dockerhub as `atsigncompany/sshnpd:latest` or you can build
your own using the [Dockerfile](templates/docker/Dockerfile) in the templates folder.

The image expects to have the atKeys for the atSign being used in the
`/atsign/.atsign/keys` directory, this can be mounted as a volume at startup
of the docker run command using `-v $(pwd):/atsign/.atsign/keys/` assuming
you are in the directory where the atKeys file is located. The full command
to start the container would be something like this:-

```
docker run -v <location of atKeys>:/atsign/.atsign/keys/ atsigncompany/sshnpd "-a <atSign> -m <atSign> -d <device name> -v -u -s"
```

Once the container is running to log into the container the sshnp command
would be used as normal, but you will log into the container not the host,
from the container you could then log into the host or any other local
network hosts you have access to.

Docker is very well documented and if you want to keep the container running
after a reboot if for some reason the container crashes is all easily achieved.


## TWO Ways to run SSH! no ports daemons (root access NOT required)

### `sshnpd.sh` and `srvd.sh` - plain old shell scripts and log file

The scripts directory of this repo contains an example `sshnpd.sh` that can
be run in a user's home directory (and assumes that the release has been
`untar`'d there too). 
Copy the file of interest to your home directory, so the next release does not over write your config e.g.

`cp ~/sshnp/sshnpd.sh ~/sshnpd.sh`

Make sure to replace the placeholders for sending <atSign> receiving <atSign>
and <devicename>.

You might also want to add a crontab entry to run the script on reboot:

```
@reboot ~/sshnpd.sh > ~/sshnpd.log 2>&1
```

### `tmux-sshnpd.sh` and `tmux-srvd.sh` - the power of tmux, highly recommended if tmux is installed `sudo apt install tmux`

This runs the daemon inside a tmux session, which can be connected to in order
to see logs.

Copy the file of interest to your home directory, so the next release does not over write your config, e.g.

`cp ~/sshnp/tmux-sshnpd.sh ~/tmux-sshnpd.sh`

Once again, ensure that the placeholders are replaced, and this can be run
by cron using:

```
@reboot ~/tmux-sshnpd.sh > ~/sshnpd.log 2>&1
```

## Stopping srvd

On its first SIGINT, or SIGTERM (which srvd doesn't watch on Windows), srvd
closes every session's connections and
exits within 12 seconds; a second signal exits at once. Give it a stop grace
period of at least 15 seconds: `stop_grace_period: 15s` in a compose file, or
`docker stop -t 15` by hand, since Docker's default of 10 seconds can end it
mid-stop. systemd's default stop timeout of 90 seconds is long enough; a unit
that sets its own needs `TimeoutStopSec=15` or more.

## srvd half-closed connections

A client that sends its request and then finishes sending, as `echo ping | nc -N`
does, is still relayed the answer when its client and its daemon are both the
Dart ones of v6.0.1 or later. Once either end of a relayed connection
has finished sending, srvd keeps the connection open for the other end to
answer, and closes it when that end finishes too or when nothing has been
relayed for 120 seconds. `--half-close-timeout-secs` sets that wait: 120
seconds by default, which is also how long the Dart client and daemon wait,
and at most 120. With 0, srvd closes a connection as soon as either end
finishes.

The C and Arduino daemons close a connection as soon as either end finishes
sending, so an answer that comes after the client has finished sending is not
relayed to it through them, whatever srvd waits.

## srvd session telemetry

With `--telemetry-collector-atsign <@collector>`, srvd sends telemetry about
the sessions it relays to that collector Atsign. It reports a session only
when the session's client-side Atsign, or its verified device-side Atsign, is
on the opted-in list the collector shares with the relay, and it relays every
session as usual whether or not the collector can be reached. Before anything
is reported:

- the collector lists the relay's Atsign as a producer with the
  `noportsRelay` role, and
- the collector shares its opted-in list with the relay's Atsign.

The relay's enrollment needs `at_telemetry:rw`, or access to every namespace.
At start the relay publishes a post-quantum key for `at_telemetry`, and the
collector encrypts what it sends the relay to that key. A relay that cannot
make sure the key is published says so in its log and starts all the same.

Each reported session's records carry the client-side Atsign, the
device-side Atsign, whether each was verified, the device name when the
request named one, both peers' IP addresses and ports, the session's times,
and its byte and connection counts. The relay's own lifecycle records carry no
Atsign or address.

srvd re-checks the client data signing keys of the sessions it reports
every 3 seconds, as well as every 5 minutes with every other session's. A
reported session therefore ends within 10 seconds of its atServer withdrawing
a key one of its sides signed with: at once when the enrollment is revoked,
superseded or deleted, and once the atServer has removed an expired one. That
holds while the key's atServer answers within a second. A key whose re-check
fails, or takes longer than that, is re-checked 3, 6, 12, 24 and 48 seconds
later and then once a minute, and every 3 seconds again once it is answered
promptly; srvd logs such a failure, once a minute at most for a key.

`--reported-signing-key-check-secs` sets the interval, and 0 leaves reported
sessions to the 5-minute re-check alone. `--signing-key-check-secs 0` turns
every re-check off. A re-check is one HTTPS GET to the key's own atServer,
given 2 seconds, and two more when the key is no longer published. A re-check
that fails, or is not answered in time, keeps the session.

A session srvd ends because one of its keys was withdrawn, reported or not,
has its sockets closed at once, and data still waiting for either side is
dropped.

## systemd units

The systemd directory contains an example unit file with its own
[README](systemd/README.md).

## SLSA

Since the v5.13.0 release, the Docker images created from this repo as part
of a release have SLSA Build Level 3 attestations.

These can be verified using the
[slsa-verifier](https://github.com/slsa-framework/slsa-verifier) tool e.g.:

```sh
IMAGE="atsigncompany/srvd"
SHA=$(docker buildx imagetools inspect ${IMAGE}:prod \
  --format "{{json .Manifest}}" | jq -r .digest)
slsa-verifier verify-image ${IMAGE}@${SHA} --source-uri \
  github.com/atsign-foundation/noports
```

## Docker image signing

This repo is the source for a number of Docker images, and they're signed
during the build process so that you can verify their authenticity using
[cosign](https://github.com/sigstore/cosign):

```sh
cosign verify atsigncompany/srvd:prod \
--certificate-oidc-issuer=https://token.actions.githubusercontent.com \
--certificate-identity-regexp='^https://github.com/atsign-foundation/noports/.+'
```

## Maintainers

Created by Atsign 

Thoughts/bugs/contributions via PR all very welcome!

Original code by [@cconstab](https://github.com/cconstab)

