# npe2e

End-to-end tests for NoPorts. The harness compiles the current binaries, builds
daemon Docker images (Dart and C, `current` plus a few released versions),
enrols APKAM keys for the client and daemon atSigns, starts each daemon in its
own container, then runs the client (`npt` / `sshnp`) on the host against those
containerised daemons through a relay (`srvd`).

In CI, core, relay and policy run against the virtual environment (VE,
`tests/tools/ve/setup_ve.sh`) with a relay started by
`tests/tools/ve/start_srvd.sh`, and revocation against an ephemeral environment
(EE, `tests/tools/ee/setup_ee.sh`) with atSigns created for the run. No pack
runs against production atServers or the production atDirectory, and every
pack requires `--root-domain`. This README covers running them **locally
against a local atStack**.

There are four test packs, each with its own entrypoint under `bin/`:

| Pack | Entrypoint | Runs on in CI |
| --- | --- | --- |
| core | `bin/core_tests.dart` | VE |
| relay | `bin/relay_tests.dart` | VE |
| policy | `bin/policy_tests.dart` | VE |
| revocation | `bin/revocation_tests.dart` | EE |

`bin/watch_notifications.dart` isn't a pack: it prints what one atSign
receives, for the hand check in
[../single_atsign/README.md](../single_atsign/README.md).

The examples below use the core pack, and the [Arguments](#arguments) table
is core's. Relay and policy name their Atsigns with options of their own, which
their READMEs and `--help` list. The revocation pack starts its own relay and
daemons, so it takes fewer;
[lib/revocation_tests/README.md](lib/revocation_tests/README.md) says how to
run it on an EE.

## Prerequisites

- Docker (Docker Desktop on macOS).
- The Dart SDK.
- `expect`, `ssh-keygen`, `git`, `chmod`, `sh` on `PATH` (the harness checks
  these on startup).
- Run `melos bootstrap` from the repo root at least once. The harness compiles
  `current` binaries directly via `dart compile exe` (`atsc`, beside which it
  copies each program's launcher script, and `srv`); it does not run
  `dart pub get` for you, so without bootstrapping first, package resolution
  fails.

## Running against a local atStack

### 1. Point the test domain at your machine

Add the domain your local atStack uses to `/etc/hosts`, mapped to loopback:

```
127.0.0.1 vip.ve.atsign.zone
```

Your host processes now resolve `vip.ve.atsign.zone` to your local atStack. The
containerised daemons are handled separately — see step 4.

### 2. Start your local atStack

Bring up your atDirectory and the atServers for the client, daemon and relay
atSigns, all on the domain from step 1. The atDirectory must listen on port 64,
and the atServers and atDirectory must bind `0.0.0.0` (not `127.0.0.1` only), or
the containers won't be able to reach them (see step 4).

### 3. The Docker build context (`.dockerignore`)

The daemon images build with the repo root as their context. The repo-root
`.dockerignore` keeps `melos`-managed `pubspec_overrides.yaml` files out of that
context: those pin dependencies to host-absolute paths that don't exist inside
the container, so without this the in-container `dart pub get` fails. The file
is committed and is a no-op on a clean CI checkout (the overrides are
gitignored), so there's nothing to do here — just don't delete it.

### 4. Container-to-host networking (automatic)

A container can't inherit your `/etc/hosts`, and `127.0.0.1` inside a container
is the container itself, not your host. So the harness reads your `/etc/hosts`
and, for every `127.0.0.1 *.atsign.zone` entry, injects
`--add-host <name>:host-gateway` into each daemon container. `host-gateway` is
Docker's route back to the host, so the containerised daemons resolve the test
domains to your machine. This is automatic; there are no flags for it. It is
scoped to `*.atsign.zone` names, so unrelated `/etc/hosts` entries and
deliberate black-holes such as `127.1.1.1 unreachable.atsign.zone` are left
alone.

### 5. Start the relay (`srvd`)

The tests need a rendezvous relay running as the relay atSign. Two things
matter for a local run:

- **Advertise a host-resolvable name.** Use `-i vip.ve.atsign.zone`, not
  `-i 127.0.0.1`. `srvd` binds its rendezvous ports to `0.0.0.0` and only
  *advertises* the `-i` value to clients, so the name just has to resolve to
  your host on both sides — the host client resolves it via `/etc/hosts`, the
  container daemon resolves it via the injected `--add-host` from step 4. With
  `-i 127.0.0.1` the container would dial its own loopback and time out.
- **Drop `--443` for local runs.** It needs a privileged port (so `sudo`), and
  the packs don't require it.

```
srvd -a @relay -i vip.ve.atsign.zone -v --root-domain vip.ve.atsign.zone
```

Wait for `monitor started` in its output before running the pack.

### 6. Run the pack

```
dart run tests/npe2e/bin/core_tests.dart \
  --client-atsign @client \
  --daemon-atsign @service \
  --relay-atsign @relay \
  --unauthorized-atsign @other \
  --root-domain vip.ve.atsign.zone \
  --base-directory npe2e_core_tests \
  --batch-size 5
```

## Re-running on the same commit

`--test-run-id` defaults to the short git commit hash, so re-runs on the same
commit reuse `<base-directory>/<testRunId>/` and the daemon container names
(which embed the testRunId). Two bits of state carry over between runs on the
same commit:

- `at_activate enroll` fails if the APKAM keys already exist in the run
  directory, so delete it:

  ```
  rm -rf npe2e_core_tests/<testRunId>
  ```

- the daemon containers aren't removed when the harness exits, so the next run
  hits a `container name ... already in use` conflict. Remove them first:

  ```
  docker rm -f $(docker ps -aq --filter name=^npe2e_) 2>/dev/null
  ```

Either clear both, or pass a fresh `--test-run-id`.

## Running packs at the same time

Each pack rebuilds its `current` images at setup and tags them
`atsigncompany/noports_npe2e_<language>:current`, so a pack started from
another checkout, or later, replaces the images a running pack uses. To run
packs side by side, give each its own tag with `NPE2E_CURRENT_IMAGE_TAG`, which
defaults to `current`:

```
NPE2E_CURRENT_IMAGE_TAG=run-a dart run tests/npe2e/bin/policy_tests.dart ...
```

Each run also needs its own `--test-run-id` and Atsigns.

## NoPorts v6 beside releases

The packs run NoPorts v6 programs, which are this checkout's Dart build and
Dart releases from v6.0.0, beside v5 releases and the C daemon:

- Every v6 program allows legacy encryption by default, so it reaches peers
  with no post-quantum key, and is given no option for it; a test that needs a
  strict program gives the Dart build `--no-allow-legacy-encryption`.
  Releases are never given either option.
- A v6 program rewrites the keyfile it reads, so no keyfile is read by both a
  v6 program and a v5 release or the C daemon. Each Atsign that both run as
  gets a second enrollment, `<which>_legacy`, made at the legacy posture, for
  v5 releases and the C daemon.
- `at_activate` approves, denies and revokes with
  `<atSign>.at_activate.atKeys`, a copy of the Atsign's keyfile in the run
  directory, and `start_srvd.sh` runs the relay on a copy in its directory, so
  the keyfiles in `~/.atsign/keys` stay legacy for priming.
- Each container gets its own copy of its keyfile, in a directory of its own
  mounted at `/atsign/.atsign/keys`, since a v6 program replaces its keyfile
  by renaming a new one over it.
- A C daemon verifies RSA-2048 enrollment signatures only. The C daemon built
  from this checkout, and each C release from c1.2.2, opens a v6 client's
  session without checking its ML-DSA-65 signature, and does not end it when
  the client's enrollment is revoked; an earlier C release refuses it. So a
  v6 client is paired with `c:current` and C releases from c1.2.2 but not with
  an earlier one, and a v5 release's client stands in for it where a C daemon
  must check the signature (the revocation pack).

`tests/tools/ve/setup_ve.sh` takes `VIRTUALENV_BASE_PORT` (the atDirectory
moves there and the atServers to the ports after it), and `VE_IMAGE`;
`start_srvd.sh` takes `VE_SRVD_DIR`. Core's v5.9.4 daemon cannot use an
atDirectory with a port, so core needs the VE on port 64.

## Which releases the packs run

Each pack runs its programs from this checkout against a fixed set of Dart
releases, and the released-client jobs add the newest full `v` release. From
v6 on, the set pins each major version's first and last full release; for v5
it pins the releases the upgrade and relay-auth docs name as boundaries. The
newest release needs no pin. Each pin and why it is there:

| Release | Why |
|---|---|
| v5.9.4 | A daemon from before v5.10.0, which speaks legacy relay auth only (core and the shell harness, as a daemon) |
| v5.13.0 | The oldest release v6 was tested with, and a client that sends `payload` relay auth by default |
| v5.18.2 | The oldest Dart daemon that may share an Atsign with v6 clients, and a client that sends `payload` with a key |
| v5.20.0 | The last v5 release, the oldest relay a v6 program may use, and a client that sends `relayAuthModes` |
| v6.0.1 | The first full v6 release, so each later v6 build meets it |

Some packs pin other releases for a case of their own, such as the revocation
pack's unsigned client (v5.17.0) and the policy pack's `npp_atserver` (v5.13.0).

## Shared keys on a fresh VE

Before the pack starts any daemon or relay of its own, core and relay create
every shared key among their Atsigns. The relay from step 5 is already
running by then. For each Atsign in turn they open a client with its atKeys
from `~/.atsign/keys/<atSign>_key.atKeys`, where `setup_ve.sh` puts them, and
put one short-lived record, in a namespace of its own, to each of the others.
Each shared key is then created once, by one writer.

Priming is there because released daemons for one Atsign, started together,
can each create the same shared key at once, and a client may then be unable
to read some of their replies. So a primed run does not cover first contact
between Atsigns: that scenario belongs with the fix for that race.
`--no-prime-shared-keys` runs a pack without priming; use it too when you do
not hold the keyfile of every Atsign the pack names, since priming stops at
the first one missing.

Start each run from a fresh VE. Priming does not repair shared keys an
earlier run left behind, because a client that finds a shared key on its
atServer uses it, and `setup_ve.sh` reuses a VE that is already running, so
run `tests/tools/ve/teardown_ve.sh` first.

## Arguments

| Argument | Default | Notes |
| --- | --- | --- |
| `--client-atsign` | (required) | Client atSign used in tests |
| `--daemon-atsign` | (required) | Daemon atSign used in tests |
| `--relay-atsign` | (required) | Relay atSign used in tests |
| `--unauthorized-atsign` | (required) | An Atsign whose atKeys are present but which no daemon lists as a manager, for the rejection tests |
| `--root-domain` | (required) | atDirectory host[:port], port 64 when omitted; e.g. `vip.ve.atsign.zone` for the VE |
| `--base-directory` | `npe2e_core_tests` | Where run artefacts (binaries, keys, logs) are written |
| `--client-versions` | `d:v5.13.0,d:v5.18.2,d:v5.20.0,d:v6.0.1,d:current` | Comma-separated `language:version` |
| `--daemon-versions` | `d:v5.9.4,d:v5.13.0,d:v5.18.2,d:v5.20.0,d:v6.0.1,d:current,c:current` | Comma-separated `language:version` |
| `--batch-size` | `4` | Tests run concurrently per batch |
| `--max-retries` | `3` | Retries for a failing test; relay cells through the production relay get none |
| `--test-timeout-seconds` | `300` | Per-test timeout before fail/retry |
| `--test-run-id` | short git hash | Overrides the run directory name |
| `--[no-]prime-shared-keys` | `true` | Core and relay only. Creates every shared key among the pack's Atsigns before the pack starts any daemon, and needs each one's keyfile; see [Shared keys on a fresh VE](#shared-keys-on-a-fresh-ve) |
| `--verbose` | `false` | Unmutes the at_client SDK logger (`AtSignLogger` at `INFO` instead of `SEVERE`). Stage narration and failure detail are always on. Currently wired for `policy_tests` only. |

## Reading a failed policy_tests run

Start at the bottom of stdout. Each failed test prints a block naming the stage
it died at, what it expected, the command to reproduce it, and the logs to read:

```
Failed Tests:
  ✗ npp_test (client: d:current, daemon: d:current, policy: d:current)
      tag:        9a67193a_npp_dc_dc
      stage:      03_allowed
      reason:     npt did not behave as expected on any of 3 attempts: expected
                  exit 0 for --remote-port 22, last exit was 1
      detail:     attempt 1/3: exit 1 in 3210ms → unexpected
                  attempt 2/3: exit 124 (TIMED OUT) in 45002ms → unexpected
                  attempt 3/3: exit 1 in 2980ms → unexpected
      reproduce:  .../npt -f @client -t @daemon -d 9a67193a_npp_dc_dc ...
      logs:       .../logs/npp_test/clients/..._03_allowed_npt_stdout.log
                  .../logs/npp_test/daemons/..._03_allowed_stdout.log
      transcript: .../logs/npe2e_policy_transcript.log
```

**The transcript** — `<base-directory>/<testRunId>/logs/npe2e_policy_transcript.log`
— is the harness's own narration: every stage it entered, every policy rule it
wrote, the observed `permitOpen` set after each write, every npt command and
attempt outcome. It is written to disk as well as stdout because CI archives only
the logs directory; stdout is not in the uploaded artifact. It is truncated at the
start of each run.

**The tag** (`9a67193a_npp_dc_dc`) is the device name, and it is also embedded in
the daemon container name and in the per-stage log filenames. Every transcript
line carries one, which is how you attribute a line to its test:

```
grep 9a67193a_npp_dc_dc npe2e_policy_tests/<testRunId>/logs/npe2e_policy_transcript.log
```

Log layout under `<base-directory>/<testRunId>/logs/`:

| Path | Contents |
| --- | --- |
| `npe2e_policy_transcript.log` | Harness narration for the whole run, tagged per test |
| `daemons/`, `npp/`, `npp_atserver/` | Full-lifetime container logs, one pair per container |
| `<testName>/clients/` | npt stdout/stderr, one pair per stage attempt |
| `<testName>/daemons/`, `<testName>/policies/` | Container log slices covering a single stage attempt |

Notes when interpreting a failure:

- `exit 124` means npt was killed after 45s without exiting. That is always a
  failure, never a policy denial, even at a stage that expects npt to fail.
- `stage: test timeout` means the harness gave up from the outside after
  `--test-timeout-seconds` × `--max-retries`, so there is no stage-level detail —
  read the transcript for the last step reached. A timed-out attempt is not
  cancelled, so its containers may still have been running when the retry began.
- A `WARN` line from `teardown:` means rules or a container were left behind, which
  is the usual cause of the *next* test failing its `after initial teardown` check.

## Troubleshooting

- **`error from sender: lstat ... permission denied` during an image build.** A
  path in the repo has no read/traverse permission and is leaking into the build
  context. The `.dockerignore` trims the context to source; make sure any scratch
  in your working tree is readable (a directory needs its execute bit to be
  traversed).
- **`Unable to authenticate ... Connection refused ... :64` in a daemon log.**
  The container can't reach your atDirectory. Check the `/etc/hosts` entry is a
  `*.atsign.zone` name, that your atDirectory is up on port 64, and that it binds
  `0.0.0.0` rather than `127.0.0.1` only.
- **`Connection timeout to srvd @relay service`.** `srvd` isn't running or isn't
  reachable from the containers. Confirm it's up and started with
  `-i vip.ve.atsign.zone` (not `-i 127.0.0.1`).
- **`Failed to compile current binary for at_activate: ... Couldn't resolve the
  package 'at_client_cli'`.** `dart pub get` hasn't been run for
  `packages/dart/sshnoports` (no `.dart_tool/package_config.json`). Run
  `melos bootstrap` from the repo root.
