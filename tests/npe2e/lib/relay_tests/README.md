# relay_tests

Proves the scenarios in `features/srvd/production_relay.feature`, and
scenario 19 of `features/device_grants/device_grants.feature`. Each test
that proves a scenario takes the scenario's title; the report names the
client, daemon and relay build of every result.

## What runs

- **The branch relay matrix.** Every client of `--client-versions`, daemon of
  `--daemon-versions` and relay of `--self-relay-versions`, with at least one
  of the three from the checkout, in five cases:
  1. normal to normal: `npt -r <relay>` to `srvd`;
  2. ESCR to normal: `npt -r <relay> --relay-auth-mode escr` to `srvd`;
  3. 443 to normal: `npt -r <relay> --relay-auth-mode escr --443` to `srvd`,
     which must refuse it: npt exits non-zero on its own and prints no local
     port, and the relay's log says the client asked for port 443;
  4. 443 to 443: `npt -r <relay> --relay-auth-mode escr --443` to
     `srvd --443`;
  5. normal to 443: `npt -r <relay>` to `srvd --443`.

  A relay released before v5.20.0 refuses the ESCR and port-443 relay
  authentication of a NoPorts v6 client or daemon, so cases 2 and 4 do not
  run through such a relay when the client or daemon is from the checkout;
  the pack prints a `Not run:` line for each cell it leaves out.
- **The production relay**: the `atsigncompany/srvd` image named by
  `--production-relay-digest` (the image `atsigncompany/srvd:latest` names),
  pulled by digest and never built, and run with flags only, since srvd is its
  entrypoint, under `--production-relay-atsigns` and given `--root-domain`. Branch Dart and C daemons, the released daemon and
  client (`--released-version`), and `sshnp -x` reach each other through it.
- **pqActive keys**: `--pq-client-atsign` and `--pq-daemon-atsign`, enrolled
  with `--posture pqActive`, open ESCR sessions through the production relay
  and the branch relay, normal and `--443`. Each relay's log must show both
  sides verified with ESCR. `--prime-shared-keys` leaves this pair out: one
  daemon runs on its atSign, and a pqActive sharer cannot seal to the
  priming namespace.
- **A relay enrolled with `sshrvd:rw` alone**, scenario 19 of
  `features/device_grants/device_grants.feature`: after every other case,
  the branch normal relay is stopped and a branch relay started on its
  Atsign with a second enrollment holding `sshrvd:rw` alone. Its log must
  say it serves `sshrvd` alone, its answer to a discover request for
  `namespaces` must list `sshrvd` alone, and a branch client must reach the
  branch daemon through it with `npt -r <relay>`.
- **Isolation**: every container's command is checked before it starts, and
  refused if it names an atDirectory other than `--root-domain`, or an atSign
  the run did not enroll. The production atDirectory is refused as
  `--root-domain`.

`--bootstrap-relay` is a relay started outside the pack (step 5 of the
[npe2e README](../../README.md)); the setup's `sshnp -s` sessions use it.

## The builds under test

`dart run tests/npe2e/bin/resolve_builds.dart` resolves the digest of
`atsigncompany/srvd:latest` for the Docker host's platform, prints the digest
of `atsigncompany/srvd:prod` beside it, and finds the `v` release GitHub marks
Latest. In CI it writes them to the job summary and the step's outputs, which
the pack takes as `--production-relay-digest` and `--released-version`. It
reads `GITHUB_TOKEN` or `GH_TOKEN` when set.

## Command to run

```bash
docker rm -f $(docker ps -aq --filter name=^npe2e_) 2>/dev/null
rm -rf npe2e_relay_tests/
dart run tests/npe2e/bin/resolve_builds.dart
dart run tests/npe2e/bin/relay_tests.dart \
    --client-atsign "@chris" \
    --daemon-atsign "@gareth" \
    --bootstrap-relay "@relay1" \
    --self-relay-atsigns "@gary,@relay2,@policy2,@cloudvm1,@colin,@barbara" \
    --production-relay-atsigns "@curtly,@denise" \
    --production-relay-digest "<digest resolve_builds printed>" \
    --released-version "<release resolve_builds printed>" \
    --pq-client-atsign "@don" \
    --pq-daemon-atsign "@jeremy" \
    --root-domain "vip.ve.atsign.zone" \
    --base-directory "npe2e_relay_tests" \
    --client-versions "d:v5.13.0,d:v5.14.13,d:current" \
    --daemon-versions "d:v5.13.0,d:v5.14.13,d:current" \
    --self-relay-versions "d:v5.10.0,d:v5.14.13,d:current" \
    --batch-size 5
```

`--self-relay-versions` must include `d:current`, the branch relay.
