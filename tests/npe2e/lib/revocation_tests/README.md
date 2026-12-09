# revocation_tests

Checks that revoking a client's enrollment ends the sessions it signed, and
only those.

The pack enrolls a device of the client atSign for each test, starts its own
daemon containers and its own `srvd` (both checking signing keys every 3
seconds), and revokes the enrollment with `at_activate revoke` while a session
is open.

## Test coverage

For each daemon version (`d:current` and `c:current` by default):

1. **The daemon ends a revoked client's session.** Two tunnels are opened to
   the same daemon with payload relay auth, so `srvd` does not watch them: one
   with the enrollment to be revoked, one with another enrollment. Each holds
   an ssh connection open. After the revocation, the revoked enrollment's
   held connection must close and its tunnel stop reaching sshd within
   `--withdrawn-within-seconds` (default 45). The daemon must log
   `has been withdrawn to r.__e`, and the other tunnel must still reach sshd.
2. **An unsigned request is refused under `--require-enrollment-signature`.**
   A released client that doesn't sign its requests
   (`--unsigned-client-version`, default `d:v5.17.0`) is refused, and npt
   prints the daemon's reason. A client that signs is accepted: the current
   client for a Dart daemon, and the release named by `--released-version`
   (default `d:v5.20.0`) for a C daemon, which verifies RSA-2048 enrollment
   signatures only, so cannot check the current client's ML-DSA-65 ones. For
   the same reason the current client is not used to test revocation with a
   C daemon: a C daemon run without the option opens the current client's
   session but does not end it on revocation.
   Each run's npt output goes to its own files, the unsigned run's tagged
   `_unsigned`.

For `c:current` only:

- **The daemon that requires enrollment signatures refuses one it cannot
  verify.** The current npt, started with default options, is refused by the
  daemon of test 2, with no session, and both npt and the daemon say
  `Could not check the enrollment signature: this daemon verifies rsa2048
  enrollment signatures only`. Released C daemons refuse it for another
  reason and are not run.

And once:

3. **srvd ends a revoked client's ESCR session.** The same two tunnels, with
   ESCR relay auth, to a daemon whose own check is off
   (`--client-key-check-secs 0`), so `srvd` must be what ends the session and
   logs `has been withdrawn to r.__e`.

Every npt the pack starts is told to listen on 127.0.0.1
(`nptLocalHostArgs` in `tunnel_check.dart`), and each check connects there,
so a check reaches npt even when srvd holds the same port number on another
address. `dart test` in `tests/npe2e` checks the banner check that way,
without an EE, with npt's stand-in listening where the pack tells npt to:
beside a listener on every IPv4 address, which macOS allows and Linux
refuses (a platform that refuses it skips that case and says why), and
beside one on `::1` alone, which both allow. It cannot tell connecting to
`localhost` from connecting to 127.0.0.1, since Dart tries 127.0.0.1 first.

And, between NoPorts v6 and the release named by `--released-version`, before
any enrollment is revoked:

- **11.** A v6 npt started with `--no-allow-legacy-encryption` opens a
  session to a v6 daemon started without `--allow-legacy-encryption`.
- **33.** A v6 npt started by default opens a session to a released daemon
  started with `--require-enrollment-signature`, and says the daemon
  `has not been upgraded to NoPorts v6`.
- **12b.** A v6 npt opens a session by default on a keyfile enrolled at the
  legacy posture, which that first run replaces, then again on the replaced
  keyfile, to a released daemon started with `--require-enrollment-signature`,
  saying the daemon `has not been upgraded to NoPorts v6`.
- **34.** A released npt opens a session to a v6 daemon with the flag.
- **35.** A v6 npt started with `--no-allow-legacy-encryption` stops within
  15 seconds on a released daemon, and says that the device
  `has no post-quantum key` and that
  `leaving out --no-allow-legacy-encryption allows the session`.

Every v6 program gets `--allow-legacy-encryption` except where a test says
otherwise; sshnp and npt allow legacy encryption without it. Releases and the
C daemon read enrollments made at the legacy posture, and v6 programs their
own. Before it enrols anything, the pack runs `at_activate conveyor` on a
copy of the client Atsign's keyfile until the run ends, so the Atsign's
post-quantum keys belong to an enrollment the run never revokes, and each
enrollment is sent their private halves when it asks.

## Running locally

On an ephemeral environment (EE), as in CI, with atSigns of the run's own:

```bash
echo '127.0.0.1 vip.ve.atsign.zone' | sudo tee -a /etc/hosts   # once
tests/tools/ee/setup_ee.sh ee_rev rvc_mine rvd_mine rvr_mine
dart run tests/npe2e/bin/revocation_tests.dart \
    --client-atsign @rvc_mine \
    --daemon-atsign @rvd_mine \
    --relay-atsign @rvr_mine \
    --root-domain vip.ve.atsign.zone:2500
tests/tools/ee/teardown_ee.sh ee_rev rvc_mine rvd_mine rvr_mine
```

`setup_ee.sh` takes its base port from `BASE_PORT` (2500 when unset), and the
EE uses that port and the 99 after it; to run beside another EE, give each its
own base and pass `--root-domain vip.ve.atsign.zone:<base>`. It refuses a
container name, keyfile or port that is already taken rather than clearing it.

Run from the repo root, after `melos bootstrap`. The run's directory is
`npe2e_revocation_tests/<test-run-id>/`; its
`logs/npe2e_revocation_transcript.log` says what each test did and why it
passed or failed.

## CI

The `npe2e (revocation_tests)` job in `.github/workflows/e2e_all.yaml` starts
an EE (`atsigncompany/ephemeral:dev_env`) with fresh atSigns on every run, so
it needs no secrets and revokes nothing shared.
