# Package install scenarios

`run.sh` builds the NoPorts deb and rpm packages from this tree and runs the
scenarios of
[`features/sshnpd/package_install.feature`](../../features/sshnpd/package_install.feature)
against them: what the package's scripts and units do to `sshnpd` when the
package is installed, upgraded or removed, and how systemd restarts a daemon
that cannot run. It also builds release-shaped archives and runs the
scenarios in which `universal.sh` installs sshnpd from one.

Each scenario runs in its own container with systemd as PID 1 and no network
(`--network none`), on:

| Image | Format | systemd |
|---|---|---|
| `debian-12` | deb | 252 |
| `ubuntu-22-04` | deb | 249 |
| `ubuntu-24-04` | deb | 255 |
| `fedora` (`fedora:latest`) | rpm | the release's |
| `almalinux-9` | rpm | 252 |

## What it needs

Docker that can run privileged containers with cgroup v2, `bash`, `git` and
network access while it builds the images and packages. It does not need
Dart or Go on the host: the pinned nfpm (the commit
`.github/workflows/multibuild.yaml` installs) and, for `real`, the Dart SDK
run in containers. Nothing it starts contacts an atServer or an atDirectory:
every scenario container has no network.

## Running it

```sh
OUT=/tmp/np-pkgtest tests/package_install/run.sh all
```

or a part of it, in this order the first time:

| Command | What it does |
|---|---|
| `images` | builds `np-pkgtest-nfpm` and one `np-pkgtest-<image>` image per row above |
| `packages` | builds the packages under `$OUT/pkgs`, and prints the rpm scriptlets to `$OUT/logs/rpm-scripts.txt` |
| `scenarios` | runs every scenario on every image, on both arms (below) |
| `full` | runs the first scenario once per image with the shipped 5-minute timer, and waits it out (about 12 minutes); once `tarballs` has run, also the `universal.sh` retry scenario on the first image |
| `shapes` | runs the installed `postinstall` against shapes of `/etc/noports/sshnpd.yaml` and prints which make the install say the daemon is not configured |
| `detector` | shows the check for a configuration file question catching a real one |
| `mutants` | takes single lines out of the fix, or moves them, and shows that the scenario each is for fails |
| `real` | compiles `atsc` from this tree in a Dart container, packages it with the `sshnpd` launcher, and runs it under systemd for the cases that fail before any connection |
| `tarballs` | builds release-shaped archives under `$OUT/tarballs` and the `universal.sh` variants the `tarball` arms use |
| `tarball` | runs the two `universal.sh` scenarios: `universal.sh --local <archive>` installs sshnpd as root, as a device on systemd |

Settings, as environment variables: `OUT` (where packages, logs and results
go), `JOBS` (containers at once, default 8), `IMAGES`, `ARMS`, `ONLY` (a
regular expression over the scenario ids `s01` to `s25`, in the order of the
feature file), `FAST` (below), `TARMS` (the `tarball` arms) and `REAL_ATSC`
(the compiled `atsc` the `treal` arm packs, by default the one `real` built).

## How it measures

- The packages carry stand-ins for the binaries. The stand-in `sshnpd`
  appends a line to `/var/lib/np-pkgtest/log` at each start, with its version,
  its user and whether it could read `/etc/noports/sshnpd.yaml`, then exits
  with the status in `/var/lib/np-pkgtest/exit`, or runs until stopped when
  that says `run` (and then exits with the status in
  `/var/lib/np-pkgtest/term-exit`, 0 by default). A start that never reaches
  it (status 217, no such user) is counted from systemd's journal.
  `np-probe`, copied into each container, does the counting.
- Every wait polls a state with a time limit. An assertion that something
  does not happen (no restart 3 seconds after a failure, no start after a
  stop) checks the unit's state, such as `failed/failed` with no restarts,
  and also counts the starts over a stated window.
- The scenarios shorten the retry timer to `FAST` seconds (15 by default)
  with a drop-in, `/etc/systemd/system/sshnpd-retry.timer.d/np-pkgtest.conf`,
  which also sets `AccuracySec=1s`. `full` runs without the drop-in, so the
  timer is the shipped one, and allows for systemd's default accuracy of one
  minute.
- Each scenario prints one line: its title, the example, the image, the arm,
  `PASS` or `FAIL` (or `N/A` with the reason), and what it measured.

## The arms, and why a green means something

- `fix` builds the packages from this tree (7.0.0 and 7.0.1).
- `v601` builds them from the scripts, units and configuration files at the
  tag `v6.0.1` (6.0.1 and 6.0.2). It is the control: the scenarios about the
  restart loop, the install's messages and upgrades must fail there.
- The upgrade scenarios from "6.0.1 or earlier" install the `v601` 6.0.1
  package, then upgrade to the arm's newer package.
- `mutants` builds packages with one line of the fix taken out or moved and
  runs the scenario that line is for, each of which must fail.
- Two checks run beside the scenarios on a host with a uid 1000. `apath`
  runs `customize_systemd_user`, taken from the arm's `universal.sh`, after
  the package's install, as `universal.sh`'s apt and dnf paths do, for an
  installing user whose name `set-services-user.sh` refuses (`np.user`) and
  one it takes (`npsvc`); `sshnpd`'s override must then name that user.
  `confup` upgrades to a package whose shipped `sshnpd` override differs
  (7.0.3), and the package manager must ask nothing about it. `confup` does
  not run on `v601`. `refup` reinstalls and upgrades over a settings file
  only root can read, with the user `sshnpd`'s override names unable to read
  it; the package manager must succeed, print no restart line from
  `set-services-user.sh`, and leave the file and the override as they were.
  `refup` does not run on `v601`.

The `tarball` arms pair a `universal.sh` with an archive assembled as
`.github/workflows/multibuild.yaml` assembles the Linux release archive (the
launchers, `bundles/core`, `bundles/shell` and `LICENSE` under `sshnp/`), with
the stand-in binaries:

- `tfix`: this tree's `universal.sh`, with this tree's archive for the retry
  scenario and v6.0.1's for the archive with no timer (on a fresh host, and
  over an install from this tree's archive whose daemon has failed with 78);
  `tfix` also runs `universal.sh` again over its own install (a check, not a
  scenario).
- `tmut-nocp` and `tmut-norm`: this tree's `universal.sh` with its copy, or
  its removal, of the retry timer turned into `:`; each must fail.
- `tv601`: `universal.sh` and archive from v6.0.1, the control.
- `tv601-newarchive`: v6.0.1's `universal.sh` with this tree's archive.
- `treal`: the retry scenario with the real `atsc` from `real`, run by a
  launcher that adds a line to the stand-in's log at each start.

`universal.sh` refuses a device install inside a container. Each `tarball`
scenario first shows that refusal, then removes `/.dockerenv` in its own
container and runs `universal.sh` with `container` set empty, the two markers
it reads there (`/proc/1/cgroup` reads `0::/init.scope`).

## What it does not cover

- `sshnpd` itself, beyond `real`: the stand-in exits with the status it is
  given, so the scenario lines say which status was given for which example.
  `real` shows the yaml shapes that exit 78 and a missing keys file that exits
  1, with no network.
- `atsc services apply`: the scenario about a services configuration that
  turns sshnpd off runs the stop the reconciler issues, as the services user,
  through the polkit rule. Ubuntu 22.04 ships polkit 0.105, which does not read
  the rule, so that scenario is `N/A` there.
- A host whose name service (sssd, LDAP) supplies the daemon's user.

Containers are named `np-pkgtest-<run id>-...` and each is removed when its
scenario ends. It is not run in CI.
