# Upgrading from v5 to v6

> Draft for v6.0.0. This page isn't listed in the published docs yet. Lines
> marked *(to confirm)* are still being tested and are collected at the end.

## What changes in v6

NoPorts v6 uses post-quantum encryption and authentication by default. A v5
program can't read what a v6 program sends that way, so v6 programs can also
use the encryption v5 uses while you upgrade:

- A v6 client (`sshnp`, `npt`) does this by itself. It reaches v5 and v6
  daemons, and tells you each time a session used the older encryption.
- A v6 daemon, relay, policy service or events receiver does it only when
  started with `--allow-legacy-encryption`. You add that option for the length
  of the upgrade and take it away at the end.

Nothing has to happen in one sitting. A half-upgraded setup keeps working as
long as you follow the order below.

## The short version

This covers most setups: your clients on one Atsign, your devices on another,
Atsign's relays, and no policy service.

1. Read [Check before you start](#check-before-you-start).
2. Upgrade each daemon to v6 and add `--allow-legacy-encryption` to its start
   command. Your v5 clients carry on working.
3. Upgrade each client to v6. There's nothing to add. If more than one
   machine or app uses your client Atsign, start the
   [conveyor](#several-keyfiles-on-one-client-atsign) first.
4. When every client is on v6, remove `--allow-legacy-encryption` from each
   daemon and restart it.

If you run a policy service, an events receiver or your own relays, or you
keep everything on a single Atsign, use [The full order](#the-full-order) and
the notes for [your setup](#notes-for-your-setup).

## Check before you start

| If you have | Do this first |
|---|---|
| A Dart daemon older than v5.18.0, on an Atsign your clients also use | Upgrade it to v5.18.2 or later before any v6 client runs on that Atsign. It can stay on v5 for now. |
| A C daemon (including OpenWrt) or an Arduino daemon | Keep a v5 client for those devices. A v6 client can't reach them yet. |
| A device named `policy`, `logging`, `relays`, `profiles`, `heartbeat`, `session_mutexes`, `cached_pks`, `policy_v2` or `__rpcs`, or a name that starts with `__` or contains a `.` | Enrol the device again under another name. A v6 client can't reach a v6 daemon with one of these names unless the daemon keeps `--allow-legacy-encryption`. |
| The same keyfile copied to several machines | Give each machine its own enrolment. Otherwise, after the first machine starts v6, copy its keyfile over the other copies. |
| A program running in a container | Mount the directory that holds the keyfile, read-write. A v6 program saves new keys to its keyfile while it runs, and a keyfile mounted as a single file stops a v6 daemon from starting. |
| A v5 client you plan to keep using | Give it its own keyfile. Don't share one keyfile between a v5 and a v6 program. |
| A client keyfile you enrolled by hand with fewer namespaces than `sshnp` and `sshrvd` | Enrol it again with access to both. A v6 client needs them. |

Take a copy of your keyfiles before you start.

## The full order

1. Relays, policy services and events receivers go to v6, each started with
   `--allow-legacy-encryption`. If you only use Atsign's relays, skip this
   step. *(to confirm)*
2. Daemons go to v6, each started with `--allow-legacy-encryption`.
3. Clients go to v6. If a client Atsign has more than one keyfile, start the
   [conveyor](#several-keyfiles-on-one-client-atsign) first.
4. Daemons drop `--allow-legacy-encryption`. From here v5 clients can't reach
   them.
5. Relays, policy services and events receivers drop
   `--allow-legacy-encryption`.

A client can go to v6 before its daemons do. It still reaches them, and prints
this once for each one that is still on v5:

```
Device "pump" on @device has not been upgraded to NoPorts v6 (it has no post-quantum key), so this session uses the encryption earlier releases use; --no-allow-legacy-encryption refuses this
```

Step 4 is the one to hold back until you're sure. A v6 daemon without the
option doesn't answer v5 clients at all.

The NoPorts desktop app is still a v5 client. Keep the option on any daemon
its users connect to until a v6 desktop app is released.

## Notes for your setup

### A daemon installed from a package

A daemon installed from a package takes its options from
`/etc/noports/sshnpd.yaml`, not a command line. A v6 daemon reads the option
as off when the file doesn't set it.

Before you upgrade, take a copy of the file. Then find its `runtime:` section
and add this line inside it:

```yaml
  allow-legacy-encryption: true
```

Don't add a second `runtime:` heading. The daemon won't start if the file has
two.

After the upgrade, check the file is still yours, and restart the daemon. It
logs `legacy encryption allowed` or `legacy encryption not allowed` when it
starts. Set the line to `false` at step 4.

### Several keyfiles on one client Atsign

Each machine or app that uses the Atsign has its own keyfile. The first v6
program to run on the Atsign creates the Atsign's new keys, and every other
keyfile needs a copy before its sessions work. The conveyor hands out those
copies.

Start the conveyor before the first client on the Atsign goes to v6, and start
it on the Atsign's original keys, the ones made when the Atsign was activated:

```
at_activate conveyor -a @your_atsign
```

Leave it running until every other keyfile of the Atsign has run a v6 client
once. Don't run anything else on the original keys while it runs.

#### Where your original keys are

- Most often they are the file `~/.atsign/keys/@your_atsign_key.atKeys` on the
  machine where you activated the Atsign. That's where `at_activate` looks when
  you don't give it `-k`.
- If you activated the Atsign in the NoPorts desktop app, the app holds them.
  Export them to a file from the app, and give that file to the conveyor with
  `-k`.
- If you kept a backup of your keys when you activated, that backup is a copy
  of them.

#### Checking that a keyfile is the original

```
at_activate list -a @your_atsign -k /path/to/keyfile
```

Original keys list every keyfile of the Atsign. Any other keyfile lists only
itself. The conveyor also tells you straight away if its keyfile doesn't have
the access it needs.

Running `at_activate list` from v6 counts as that keyfile's first v6 start. It
prints `Upgrading <path>`, rewrites the keyfile, and leaves `.pre-v1` and
`.bak` copies beside it. Do it when you're ready to start the conveyor, not
before.

If a client on the Atsign went to v6 before the conveyor started, start the
conveyor anyway, then run a v6 client once on the keyfile that went first.

### Clients and devices on one Atsign

The order is the same, and v5 and v6 programs can share the Atsign while you
work through it:

- A v5 client reaches a v6 daemon that was started with
  `--allow-legacy-encryption`.
- A v6 client reaches v5 and v6 daemons.
- A v6 client reaches a v6 daemon on its first run.

A daemon older than v5.18.0 is the exception. While v6 clients are in use on
its Atsign, sessions to it can fail. Upgrade it to v5.18.2 or later first. A
daemon that old on an Atsign no client uses isn't affected.

A daemon enrolled for its own device only, and started without
`--allow-legacy-encryption` before any v6 client has run on the Atsign, can't
publish its device details yet. Sessions to it work, but `sshnp` needs `-u`
and the device is missing from `sshnp --list-devices`. Run a v6 client once,
then restart the daemon, and both come back. Daemons upgraded in step 2, with
the option, aren't affected.

### A policy service

Upgrade every program on the policy Atsign in the same sitting: the policy
service, `npp_atserver` and `np_admin`. Start each with
`--allow-legacy-encryption`, and keep it until step 5.

### An events receiver

Its keyfile must cover the `sshnp` namespace, or be the Atsign's original
keys. A daemon enrolled for the whole `sshnp` namespace also needs
`sshrvd` access for its relay to log session events.

### Your own relays

Upgrade them in step 1. A relay you leave on v5 must be v5.20.0 or later
before any v6 program uses it.

## New keyfiles during the upgrade

While any v5 program still runs on an Atsign, enrol new keyfiles for that
Atsign with `--posture legacy`. The same goes for any keyfile for a C or
Arduino daemon.

## Messages you may see

A client run with `--legacy-daemon`, which v5.0 and earlier offered for v3
daemons, gets no answer from a v6 daemon and times out.


| Message | What it means | What to do |
|---|---|---|
| `… has not been upgraded to NoPorts v6 (it has no post-quantum key), so this session uses the encryption earlier releases use` | The client reached a v5 daemon or relay. The session works. | Nothing. It stops once that program is on v6. |
| `… has no post-quantum key, so nothing was sent to it` | A program that isn't allowed the older encryption tried to reach a v5 program. | For a client, leave out `--no-allow-legacy-encryption`. For anything else, start it with `--allow-legacy-encryption`, or upgrade the other program. |
| `… publishes a post-quantum key at "sshnp" whose private half this client's keyfile does not hold` | Another keyfile of the Atsign created the key, and this one doesn't have its copy yet. | Start the [conveyor](#several-keyfiles-on-one-client-atsign) on the Atsign's original keys, then try again. |
| `npp did not start: it could not read these stored rules` | A stored rule this policy service's keyfile cannot open, usually one written from another keyfile of the Atsign before its key was conveyed to this one. | Run `at_activate conveyor` on a keyfile of the Atsign that holds the key, or start the policy service on such a keyfile. |
| A v5 client says `Daemon feature check timed out` | The daemon is on v6 and was started without `--allow-legacy-encryption`. | Start the daemon with the option until that client is on v6. |
| `This daemon did not start: it could not write its keyfile …` | The keyfile or its directory is read-only. | Make both writable, then start it again. |
| `a v6 daemon named "…" cannot have a post-quantum key` | The device name is one of the reserved names above. | Enrol the device again under another name. |
| `… offers no post-quantum key under a KEM in --kems …` | Two programs were given `--kems` lists with nothing in common. | Give every program the same `--kems` list, or leave the option out everywhere. |

## Going back

There's always a way back to a v5 device: use a v5 client on its own keyfile.

To put a program back on v5:

- For the Atsign's original keys, restore the `<keyfile>.pre-v1` copy that
  v6 leaves beside it, then start the v5 program.
- For any other keyfile, enrol it again with `--posture legacy`. Its old
  enrolment was replaced on the first v6 start and can't be restored.
  *(to confirm)*

## When you're done

- No daemon, relay, policy service or events receiver is started with
  `--allow-legacy-encryption`.
- If you want clients to refuse the older encryption outright, start them
  with `--no-allow-legacy-encryption`.
- New keyfiles are enrolled the usual way, without `--posture legacy`.

## What was tested

v6 was tested with v5.13.0, v5.15.2, v5.17.0, v5.18.0, v5.18.1, v5.18.2 and
v5.20.0. Nothing older than v5.13.0 was tested.

## Still to confirm

These are being tested before v6.0.0. The guide will be updated with the
results.

- Atsign's relays are on a version that v6 programs can use.
- The oldest atServer version a self-hosted atServer can run.
- A v5 client on a keyfile that a v6 program has used has been tested with
  v5.20.0 only.
- Going back to v5 on a keyfile that isn't the original keys.
- Exporting the original keys from the desktop app for the conveyor.
