# core_tests

## Usage

```bash
docker rm -f $(docker ps -aq --filter name=^npe2e_) 2>/dev/null
rm -rf npe2e_core_tests/
dart run tests/npe2e/bin/core_tests.dart \
    --client-atsign "@colin" \
    --daemon-atsign "@barbara" \
    --relay-atsign "@relay1" \
    --unauthorized-atsign "@curtly" \
    --base-directory "npe2e_core_tests" \
    --root-domain "vip.ve.atsign.zone" \
    --batch-size 3
```

## List of Tests

Each test below says which (client, daemon) pairs it runs in terms of the
client and daemon lists the pack is given (`--client-versions` and
`--daemon-versions`), not of any particular release. `clientReachesDaemon`
(`noports_v6.dart`) rules out a v6 client against a C daemon older than the
first one that can open its sessions.

### 001_minus_s_flag

1. Generates a new ssh key
2.
    a. Run sshnp against a daemon without the `-s` flag with that new key
    b. Verify it fails
3.
    a. Run against a daemon with the `-s` flag
    b. Verify it succeeds

Runs once per daemon in the daemon list, Dart or C. The client is the current
Dart `sshnp`; if `clientReachesDaemon` says it cannot reach that daemon, the
newest Dart client in the client list that is not a v6 program is used, and the
daemon is skipped when there is none.

### minus_r_flag

1. Run sshnp with `--host` (expect to pass)
2. Run sshnp with `-h` invalid and `-r` valid (expect to pass)
3. Run sshnp with `-h` valid and `-r` invalid (expect to fail)

`-r`/`--host`/`-h` precedence is a client-side-only feature, so C daemons are
skipped. Every other (client, daemon) pair from the two lists runs when at
least one side is `current`: each released client with the current daemon,
the current client with each released daemon, and current with current. A
pair of two released versions does not run. Dart clients older than v5.2.0,
where `-r` was added, and pairs `clientReachesDaemon` rules out are skipped.

### minus_u_flag

1. Run sshnp without `-u <username>` talking to device daemon which does
   not have `-u` flag enabled (expect to fail)
2. Run sshnp without `-u <username>` talking to device daemon which does
   have `-u` flag enabled (expect to pass)

Runs only the current Dart client against the current Dart daemon, so it runs
only when both lists contain `d:current`.

### npt_to_port_22

1. Run npt to device daemon on port 22, then use ssh (expect to pass)

Runs every (client, daemon) pair from the two lists when at least one side is
`current`: each released client with the current daemon, the current client
with each released daemon, and current with current. The daemon may be Dart
or C. A pair of two released versions does not run, and a pair
`clientReachesDaemon` rules out is skipped.

### npt_to_port_22_no_encrypt_traffic

1. Run npt with `--no-encrypt-rvd-traffic` then ssh (expect to pass)

Runs only the current Dart client against the current Dart daemon; it does not
read the client or daemon lists.

### v4_dart_inline

v4 protocol lacks advanced features; does not support:

- device authentication to relay
- end-to-end traffic encryption
- daemon feature detection/ping
- when a v5 cleint needs to talk to v4 daemon, client must use `--no-ad`
  (disable device auth to rvd) and `--no-et` (disable end-to-end encryption)

1. Configuration:
    a. SSH client: dart (client `--ssh-client dart|openssh`)
    b. Protocol version: v4
    c. Connection mode: inline

Runs every (client, daemon) pair from the two lists when at least one side is
`current`, with a Dart daemon only: C daemons are skipped. A client older than
v5.1.0 is skipped, as is a pair `clientReachesDaemon` rules out. A pair of two
released versions does not run.

### v4_openssh_print

1. Configuration:
    a. SSH Client: OpenSSH `--ssh-client openssh`
    b. Protocol Version: v4
    c. Connection Mode: print `-x`

Runs every (client, daemon) pair from the two lists when at least one side is
`current`, with a Dart daemon only: C daemons are skipped. A client older than
v5.1.0 is skipped, as is a pair `clientReachesDaemon` rules out. A pair of two
released versions does not run.

### v5_dart_inline

1. Configuration:
    a. SSH Client: Dart `--ssh-client dart`
    b. Protocol Version: v5
    c. Connection mode: inline

Runs every (client, daemon) pair from the two lists when at least one side is
`current`. The daemon may be Dart or C. A client or daemon older than v5.0.0
is skipped, as is a pair `clientReachesDaemon` rules out. A pair of two
released versions does not run.

### v5_openssh_inline

Configuration:
    a. SSH Client: `--ssh-client openssh`
    b. Protocol Version: v5
    c. Connection mode: `inline`

Runs every (client, daemon) pair from the two lists when at least one side is
`current`. The daemon may be Dart or C. A client or daemon older than v5.0.0
is skipped, as is a pair `clientReachesDaemon` rules out. A pair of two
released versions does not run.

### v5_openssh_print

Configuration:
    a. SSH Client: `--ssh-cleint openssh`
    b. Protocol version: v5
    c. Connection mode: print `-x`

Runs every (client, daemon) pair from the two lists when at least one side is
`current`. The daemon may be Dart or C. A client or daemon older than v5.0.0
is skipped, as is a client from v5.0.0 up to but not including v5.1.0, and a
pair `clientReachesDaemon` rules out. A pair of two released versions does not
run.

## General Form of a Test

### Runner function

There's a core function called "run____Tests" that runs the group of tests
given:

```dart
List<Future<CoreTestResult>> run____Tests({
  // contains values like clientAtsign and daemonAtsign
  required final CoreTestsContext context,
  // list of client versions to run against
  required final List<NoPortsVersion> clientVersions,
  // list of daemon versions to run against
  required final List<NoPortsVersion> daemonVersions,
}) {
    // ...
}
```

This function returns `List<Future<CoreTestResult>>`, which is a list of
started tests that can be awaited using
`await Future.wait(run____Tests(...))`. This way, the caller has control and
flexibility over how to run the tests, in parallel, sequentially, etc.

### Test logger

Typically in this function, there's a `CoreTestLogger`.

The CoreTestLogger describes how to log the results of the test.

```dart
final CoreTestLogger testLogger = CoreTestLogger(
  // creates `clients/` and `daemons/` directories here
  logsDirectory: context.logsDirectory,
  testName: testName,
);
```

This testLogger will create a directory structure within
`context.logsDirectory` like this:

```text
logsDirectory/
    testName/
        clients/
            clientVersion1.log
            clientVersion2.log
            ...
        daemons/
            daemonVersion1.log
            daemonVersion2.log
            ...
```

### Version permutations

In the `run___Tests` function, there will be a private
`_generateVersionPermutations` that takes `clientVersions` and
`daemonVersions`, then creates related version permutations.

E.g.

```text
clientVersions: [current, v5.9.4, v5.11.2, v5.13.0]
daemonVersions: [current, v5.9.4, v5.11.2]
```

```dart
List<(NoPortsVersion, NoPortsVersion)> _generateVersionCombinations({
  required final List<NoPortsVersion> clientVersions,
  required final List<NoPortsVersion> daemonVersions,
}) {
  List<(NoPortsVersion, NoPortsVersion)> combinations = [];
  for(final clientVersion in clientVersions) {
    for(final daemonVersion in daemonVersions) {
      final bool isClientCurrent = clientVersion.version == 'current';
      final bool isDaemonCurrent = daemonVersion.version == 'current';
      // we only want to test against current clients/daemons
      if(!isClientCurrent && !isDaemonCurrent) {
        continue;
      }
      // this test requires the `-s` flag, which was added in v5.3.0
      if(versionIsAtLeast(
        clientVersion,
        NoPortsVersion(language: Language.dart, version: 'v5.3.0'),
      )) {
      }
      combinations.add((clientVersion, daemonVersion));
    }
  }
  return combinations;
}
```

Generates:

```text
(current, current)
(current, v5.9.4)
(current, v5.11.2)
(current, v5.13.0)
(v5.9.4, current)
(v5.11.2, current)
(v5.13.0, current)
```

### Common helpers

Commonly used functions and classes:

- `ProcessOutputCapture` and `startCommandWithCapture` -> starts a
  command and captures its output; output used in `printAllLogs`
- `LogFragment` and `dockerInstance.createLogFragment` -> captures logs of a
  Docker instance; output used in `printAllLogs`
- `getDeviceNameNoFlags` -> gets the device name for a given daemon version.
  Append this with `_f` to get the docker daemon with `-s -u` flags.

- `printTestStart` -> used at the beginning of `_run____Test` to print test start
- `printTestResult` -> for printing the result of a test in fail or pass
- `printAllLogs` -> print ProcessOutputCapture and LogFragment (typically client/daemon)

### Argument builders

If it's related to the test, we have `_buildNptArgs` or `_buildSshnpArgs` to
build a base set of `List<String> args` that will be used in functions.
