# npe2e harness — shape and invariants

Status: four packs (`core_tests`, `relay_tests`, `policy_tests`,
`revocation_tests`) live in `tests/npe2e`, each a job of
`.github/workflows/e2e_all.yaml`. The older shell harness `tests/e2e_all/scripts/main.sh` still runs
as a separate job in the same workflow; npe2e does not replace it yet.

## Direction

npe2e is the Dart end-to-end harness: it fetches or compiles client binaries,
builds daemon/npp/relay Docker images, enrols APKAM keys per actor atSign,
starts each actor in its own container, then drives the real client binaries on
the host against them. Every pack is a version matrix — the point is catching
cross-version breakage between a client, a daemon, and (for policy and relay) a
third actor.

The npe2e harness is split into three packs rather than one runner because the
packs differ in every dimension that would otherwise become a union type: actor
sets (`policy_tests` adds npp and npp_atServer atSigns; `relay_tests` requires
`selfRelayVersions.length * 2` distinct self-relay atSigns, two production
relay atSigns and a pqActive client and daemon, validated in `_relayTests`),
result shape (`PolicyTestResult` carries a policy version, `RelayTestResult`
the client, daemon and relay builds and the client and relay modes), and CI
budget (`policy_tests` runs with `--test-timeout-seconds 480`, the others take
the 300s default). Each pack owns its `bin/` entrypoint, params, context,
logging, print utils and result type; mechanics shared by all packs — Docker
images and instances, APKAM enrolment, client-binary fetch, ssh keys, version
parsing — sit directly in `lib/`.

## Decisions

**`revocation_tests` runs on an ephemeral environment with atSigns made for
the run.** It revokes the enrollments it tests, so it never runs against
atSigns another job or person uses: CI starts an EE
(`tests/tools/ee/setup_ee.sh`) with its own atSigns, and a local run names its
own.

**`testRunId` is derived per run+attempt in CI, not from the git hash.** The
default is the short git hash (`lib/core_tests/core_tests.dart:68`,
`lib/policy_tests/policy_tests.dart:56`, `_relayTests` in
`lib/relay_tests/relay_tests.dart`); CI overrides it with
`md5(run_id-run_attempt)` truncated to 8 chars (`TEST_RUN_ID` in
`.github/workflows/e2e_all.yaml`), so each run and attempt gets its own run
directory, device names and container names.
Local runs deliberately keep the git-hash default — re-running one commit reuses
the run directory and container names, which is what you want while iterating.
`tests/npe2e/README.md` documents the two bits of state to clear first.

**Every CI job runs its pack against an atStack of its own.** Core, relay and
policy each start a VE and a relay on their own runner, and revocation an EE,
so concurrent workflow runs share no atServer, Atsign or relay.

**The npp and npp_atServer policy flows run sequentially.**
`lib/policy_tests/policy_tests.dart:252-272`. Both flows build their admin
AtClient through the per-isolate `AtClientManager` singleton and share the
client/daemon atSigns, and the npp flow's admin RPCs ride notifications on a
single atSign — under that contention response notifications go missing and the
RPC await never returns, producing 30+ minute hangs. Rejected: the previous
`Future.wait` shape, which was faster and was the standing trigger. Tripwire: do
not re-parallelise these two flows without first giving each its own atSigns.

**Policy tests that administer the same policy atSign run one at a time,
whatever `--batch-size` says.** `runPolicyTestCases`
(`lib/policy_tests/policy_tests.dart:358`) starts no test while another for
the same policy atSign is running, and a timed-out attempt, which the runner
cannot cancel, holds its policy atSign until its run ends, so a run that never
ends holds its flow until the CI job's own timeout. Each test's `createPolicyAtClient` stops
every live client of the policy atSign before it opens its own, because
at_client lets a process hold one client per atSign and enrollment, so two
tests at once stopped each other's admin client mid-flow. Every npp test
shares `--npp-atsign` and every npp_atserver test `--npp-atserver-atsign`, so
each flow runs one test at a time; CI's batches hold one permutation each, so
this costs CI nothing. Rejected: one admin client per policy atSign shared by
a batch's tests, which keeps them parallel but needs every test to take the
client, a stop at the end of the batch, and an EE run with two or more
permutations to prove, and leaves those tests sharing one notification-based
admin RPC channel.

**A failed bootstrap stops the tests that depend on it.** `core_tests` shares
its daemons across every test, so it abandons the run when any
`001_minus_s_flag` test fails (`lib/core_tests/core_tests.dart:283-302`).
`relay_tests` blocks only the cells whose daemon's SSH-key setup failed
(`blockCellsOfFailedSetups`): each is reported failed, naming that setup,
without running, and every other cell runs, so a broken pqActive or released
daemon does not hide the production relay results. A downstream test cannot
distinguish "the daemon never came up" from a real regression, so running it
would bury the one useful failure under derived ones.

**Each pack revokes the APKAM enrolments it made, however the run ends.**
They carry sshnp and sshrvd access on shared atSigns, so none outlives its run.
The pack registers them with `ApkamRevocations` before enrolling, so a setup
that fails part way is covered, and revokes them in the `finally` of its entry
point (`coreTests`, `policyTests`, `relayTests`). A failed revoke is printed,
not thrown, so it cannot mask the run's own result.

**Tests are `Future<T> Function()` factories, not futures.** Each pack's runner
(`lib/core_tests/core_tests.dart:459`, `lib/policy_tests/policy_tests.dart:358`,
`_runFuturesWithConcurrency` in `lib/relay_tests/relay_tests.dart`) takes factories so a retry re-invokes
the test rather than re-awaiting a settled future, and so nothing starts before
its concurrency slot opens. Runners keep `batchSize` tests in flight, stagger
starts by 1s, and retry on either a timeout or a failed status. `relay_tests`
gives a cell through the production relay no outer retry
(`outerRetriesFor`), only the cell's own second attempt, so a production relay
that fails every session reports within the job's time limit.

**`relay_tests` runs the production relay by digest, in the cells the
scenarios name.** `features/srvd/production_relay.feature` states what the
pack proves, and each test that proves a scenario takes its title. CI's
resolve step (`bin/resolve_builds.dart`) names `atsigncompany/srvd:latest`
by digest and the Latest `v` release once, before the VE starts, and the pack
takes both as required options, so a promotion during a job changes nothing
in it and a failed lookup runs no scenario. The production image is pulled by
digest and never built. It runs only the cells of scenarios 1 to 6 and 10
(`productionRelayCells`), not the branch relay matrix's cross product. Every container's command is checked before
`docker run` (`_admitContainer`): one naming the production atDirectory,
another atDirectory, a NoPorts program with no `--root-domain`, or an atSign
the run did not enroll is refused, since the production image's own default
is the production atDirectory. The cells a relay must refuse run one at a
time after the rest (`scheduleRelayCells`), because the relay's refusal line
names no session, so only then is the line in a cell's log window its own.

**An image build is tried three times, and each failure is printed.**
`buildImageWithRetries` (`lib/docker_utils.dart`) builds with
`--progress=plain`, waits 20 s and then 60 s between attempts, and prints the
end of each failed attempt's output, so a build that passes on a later attempt
still shows in the job's log why the earlier one failed; the third failure
fails the pack with that output in its error. It retries every failure, so a
real build break takes three builds and 80 s to fail, and a build that fails
only now and then can pass on a later attempt. The C image's build fetches its
dependencies from GitHub while cmake configures; where its output could be
seen, in CodeQL's C build, one download failed on an HTTP error from GitHub's
release CDN, which CMake's download step does not retry. Rejected: retrying
only output that looks like a download failure (the npe2e failures' own output
was hidden, so it would presume the cause); a retry loop in each Dockerfile
(it covers only CMake's downloads, and every Dockerfile that builds the C
programs needs it); fetching the C dependencies before cmake (the local copies
skip their pinned hashes); building the C image once per run (another job, and
one failure then fails three).

## Not done yet

- **An image build that hangs is never retried.** An attempt has no time
  limit, so a build that stalls (a download that stops sending) runs until the
  job's own timeout, and none of its output is printed.
- **Retry exhaustion on timeout aborts the whole pack.** All three runners
  `rethrow` the `TimeoutException` instead of recording one failed test; the
  comment at `lib/core_tests/core_tests.dart:488-491` says why (no version info
  in scope at that point).
- **The three runners are near-identical copies.** All three result types extend
  `TestResult` (`lib/test_result.dart:3`), so one generic runner is possible;
  each copy exists only because it is typed on the pack's result class.
- **`core_tests` and `policy_tests` leave their containers running on exit.**
  Containers start with `--rm` (`lib/docker_instance.dart:78-91`) so they vanish
  once stopped, but only `relay_tests` stops them, via
  `stopNptRelayEnvironment` in a `finally` in `_relayTests`.

## Reference

- `tests/npe2e/README.md` — running a pack, including against a local atStack
- `lib/core_tests/`, `lib/relay_tests/`, `lib/policy_tests/` — one directory per
  pack: entrypoint logic, params, context, logging, result type, and `tests/`
- `lib/apkam_setup.dart`, `lib/client_binary_utils.dart`,
  `lib/docker_utils.dart`, `lib/docker_instance.dart` — cross-pack mechanics
- `.github/workflows/e2e_all.yaml` — atSign allocation, per-pack flags,
  `testRunId` derivation
