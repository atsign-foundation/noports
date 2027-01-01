# NoPorts changelog

<!-- pyml disable md034-->

## v6.3.0

* feat: NoPorts Configuration, a desktop app for the device side: edit
  `sshnpd.yaml` with the daemon's own options and checks, start, stop and
  watch the sshnpd service, enroll the device's keys through APKAM (approved
  from NoPorts Desktop) or import a key file, and run diagnostics. The MSI
  installs it with a Start Menu shortcut and an offer to open it when the
  install finishes; the build bullet below is what ships it
* chore: on Linux the app offers to make the sshnpd unit run as the user who
  enrolled, as universal.sh does, asking before it changes the unit's
  account, and saves `/etc/noports/sshnpd.yaml` root-owned and readable
  through the group of the account the unit runs as
* fix: `set-services-user.sh` and universal.sh write the account's uid into
  `User=`, so an account name with a dot or a capital works
* fix: `sshnpd --doctor` reads the Atsigns from a YAML config
* feat: npp accepts an optional label and tags on every policy entry and a ref
  on client groups and service ACLs, and an edit request changes an entry's
  label and tags
* feat: npp_client lists each policy entry's label, tags and ref, asks for a
  label and tags when creating an entry, and has a menu option that edits an
  entry's label and tags
* build: releases carry a native Windows arm64 MSI (`NoPorts-<v>-arm64.msi`,
  experimental: a failure there cannot fail a release, and the bundle warns
  when the MSI is missing); the SBOM and checksums are produced on every
  multibuild, attestation and the release upload stay tag-only, and a
  branch dispatch no longer fails on a `/` in the artifact name
* build: the release ships the NoPorts Configuration app: inside the Windows
  MSIs (its Flutter engine and plugin DLLs signed with the rest), as
  `noports-config` deb and rpm for x64 and arm64 picked up by
  apt.noports.com and rpm.noports.com, and as a signed, notarised universal
  macOS app (`noports-config-macos-universal.zip`) for a Homebrew cask

## v6.2.1

* fix: srvd started with `--telemetry-collector-atsign` publishes a
  post-quantum key for `at_telemetry`, so its collector no longer falls back
  to legacy encryption
* feat: a run of `atsc services apply` stays by default, watching for changes
  for ten minutes; `stay: false` under `services:` in the settings file makes it
  end after one pass

## v6.2.0

* BREAKING: an atsc service's state is `running`, `failing` or `off`, no longer
  `starting`, and `restarts` is a running total
* feat: `atsc services apply` writes its status only when it changes or is 4
  hours old, and sends a heartbeat notification after each read
* feat: `stay: true` under `services:` keeps an `atsc services apply` run
  watching for 10 minutes, so a configuration change is applied in seconds
* build: at_client 4.8.0

## v6.1.1

* build: at_commons 5.28.0
* fix: `universal.sh` says when the package manager installed a version other
  than its own release and, on apt, dnf and yum when that version is older,
  prints the command that installs its own release

## v6.1.0

* build: at_client 4.7.2, at_client_cli 1.4.0, at_chops 3.11.0 and pqcrypto
  0.5.0
* feat: at_activate reads a passcode, semi-permanent passcode, CRAM secret or
  keyfile pass phrase from a file or standard input (`--passcode-file`,
  `--spp-file`, `--cramkey-file`, `--pass-phrase-file`), and at a terminal
  asks for a passcode, or an encrypted keyfile's pass phrase, that it was
  not given
* fix: sshnpd and tunnels exit 78 for a configuration they cannot run with,
  and the deb and rpm packages retry an unconfigured sshnpd every 5 minutes
* fix: pqcrypto 0.5.0 fixes GHSA-j349-8cv6-8r5w and GHSA-r683-c652-7385
* fix: the installer refuses a device name shorter than 2 characters typed
  at its prompt
* fix: at_activate refuses an `--expiry` that is negative, under a
  millisecond or not a whole number of milliseconds
* fix: in `at_activate interactive` at a terminal, a failed command no longer
  ends the session; fed from a pipe or a file, the session stops at the first
  line that fails and exits 1
* fix: `at_activate otp` exits 1 when its request fails
* fix: a program no longer retires a post-quantum key that its `--kems` list
  omits
* fix: sshnpd says what is wrong in a settings file it cannot use, by line
  or by setting, and points to `--help` instead of printing its usage
* fix: sshnpd refuses a settings file in which text in quotes runs past the
  end of its line, a `--config` that names no file, and an empty managers
  list with no policy Atsign
* fix: sshnpd writes its ephemeral key permissions on one authorized_keys
  line, and refuses a newline between them
* fix: `sshnpd --doctor` prints the path of the file it finds and none of
  its lines
* feat: atsc services (still experimental and subject to change in 6.x)
  * BREAKING CHANGE: an endpoint takes its configuration from a config
    Atsign and shares its status with it; `services: config-atsign` in
    `/etc/noports/sshnpd.yaml` is required
  * BREAKING CHANGE: the records are now `config.<device>.fleet.atsc` and
    `status.<device>.fleet.atsc`; an endpoint set up under 6.0.1 is set up
    again
  * BREAKING CHANGE: `apply --file` and the status's `running.from` are
    removed
  * `atsc services` refuses a settings file it cannot read, or a value in it
    sshnpd would refuse, with the same message
  * the config Atsign's atServer keeps a copy of each endpoint's latest
    status, so it can be read while the endpoint's atServer cannot be reached

## v6.0.1

* feat: (experimental, Linux and macOS) npt tunnels can use unix sockets:
  `npt --local-socket` listens on one instead of a TCP port, and
  `npt --remote-socket` asks the daemon to connect to one. Off by default:
  the daemon refuses every unix socket request unless started with
  `--unix-sockets`, and `--permit-open` or policy must name the socket's
  exact path as `unix:<path>` - no wildcard matches a unix socket
* feat: on a deb or rpm install, `atsc services apply` starts and stops sshnpd
  and the tunnels the endpoint's configuration on its atServer lists, every
  5 minutes once `atsc-apply.timer` is enabled, and `atsc services status`
  shows what each was doing at the last run
* feat: a tunnel relays the answer a server sends after its client has
  finished sending (`echo ping | nc -N`), when the device runs the Dart
  daemon; a half-closed connection stays open for up to 2 minutes with
  nothing relayed
* feat: `srvd --half-close-timeout-secs` sets that wait at the relay, 0 to
  120 seconds, 120 by default; 0 closes a connection as soon as either end
  finishes
* feat: every v6 program works with programs that have not been upgraded
  unless started with `--no-allow-legacy-encryption`; daemons, relays, the
  policy service and events receivers no longer need
  `--allow-legacy-encryption` for that
* feat: `allow-legacy-encryption: false` in `sshnpd.yaml` makes the daemon,
  and the tunnels `atsc services apply` starts, strict
* docs: a v6 client works with a C daemon newer than c1.2.1 and a
  PlatformIO (Arduino) daemon newer than a1.2.3; a C daemon at c1.2.1 or
  older, or a PlatformIO daemon at a1.2.3 or older, needs a v5 client
* feat: the status that atsc services apply writes, and atsc services status
  shows, says which NoPorts version is installed and when it was last
  installed or upgraded
* feat: at_activate enroll --approval-timeout <duration> stops waiting for
  approval after that long
* feat: at_activate enroll exits 75 when running it again will carry on: the
  approval limit passed, or the atServer could not be reached
* feat: at_activate enroll run again on a keyfile already enrolled for the
  same app, device and namespaces confirms it and exits 0
* feat: the copy of a v5 keyfile that v6 leaves beside it is named .pre-pq; a
  keyfile that already has a .pre-v1 copy keeps it

* fix: srvd no longer logs an error and a stack trace for a notification
  that is not one of its requests; it logs one warning saying why it left
  the notification alone
* fix: on Linux and macOS, sshnpd and npt collect each srv they started once
  it ends
* fix: npt exits 0 on SIGTERM and 130 on Ctrl-C, where it exited 1, so systemd
  records a stopped npt unit as stopped and not failed
* fix: the warning for a keyfile without a post-quantum private key says to
  start a program that shares the key, such as `at_activate conveyor`, then
  restart
* fix: `at_activate conveyor` waits up to 30 seconds for another client's
  mint lock, where it used to stop
* fix: srvd warns once, until a batch next goes out, when its telemetry
  collector has no post-quantum key to seal to
* fix: when sshnp cannot read a device's username record it says whether the
  record was missing or unreadable, and why
* build: at_client 4.5.0, at_auth 4.2.0, at_chops 3.9.0 and at_client_cli 1.2.0

## v6.0.0

* BREAKING CHANGE: every Dart program uses post-quantum encryption and
  authentication by default
* BREAKING CHANGE: a v6 client cannot yet reach a C or Arduino daemon; use a
  v5 client for those
* BREAKING CHANGE: sshnpd no longer answers the reverse ssh requests that
  `sshnp --legacy-daemon` sent, up to v5.0.x
* BREAKING CHANGE: sshnpd ignores `--ssh-client`
* feat: sshnp and npt still reach daemons that have not been upgraded;
  `--no-allow-legacy-encryption` turns that off
* feat: daemons, relays and the policy service answer programs that have
  not been upgraded when started with `--allow-legacy-encryption`
* feat: `--kems` chooses the post-quantum key types a program uses
* feat: `at_activate`, `noports activate` and `noports issue-keys` create
  post-quantum keys
* feat: `at_activate conveyor` shares an Atsign's post-quantum keys with its
  other keyfiles
* feat: the device listing shows a device whose details it cannot read,
  where it used to leave it out
* BREAKING CHANGE: srvd run with an enrollment learns that enrollment's
  grants when it starts, and does not start when it cannot learn them or
  when they do not include `sshrvd:rw`
* BREAKING CHANGE: sshnpd run with an enrollment learns that enrollment's
  grants when it starts, and does not start when it cannot learn them
* BREAKING CHANGE: npt and sshnp run with an enrollment learn that
  enrollment's grants when they choose a relay, and stop when they cannot
* feat: sshnpd's start log line names the session locks it takes
* fix: sshnpd warns in each session when its atServer refuses it a session
  lock that its enrollment's grants cover
* fix: sshnpd given an option it does not know names that option in its error

## v5.20.0

* feat: on Linux and macOS each NoPorts program except srv now runs through a
  single binary, atsc; the old program names are scripts that run it, so the
  daemon's process is now `atsc sshnpd`
* feat: on Windows each NoPorts program except srv now runs through a single
  binary, atsc.exe; the old program names are small launchers, C# compiled
  ahead of time to native code so they need no .NET runtime, that run the
  atsc.exe in their own folder, and the sshnpd service runs `atsc.exe sshnpd`
* BREAKING CHANGE: on Windows a NoPorts program's .exe must stay in the folder
  with atsc.exe and srv.exe, and a firewall or application-control rule that
  names an old `.exe` must name `atsc.exe`
* fix: install.sh run as root installs the programs system-wide only, into
  /usr/local/bin or a `-b` directory that only root can change, and puts
  nothing in the sudo user's ~/.local/bin or ~/.profile
* fix: install.sh run with sudo sets up the user's ~/.ssh/authorized_keys as
  that user, for sshnpd only, and `-u` names another user
* BREAKING CHANGE: install.sh run as root refuses a `-b` directory that an
  account other than root can change
* BREAKING CHANGE: install.sh refuses a headless or tmux job under sudo from
  another user, and universal.sh refuses a headless or tmux device install
  as root: run them as the user who will run the daemon
* fix: re-installing a headless job stops the running one, and a job script
  runs the programs from the directory they were installed into
* fix: install.sh checks each command and option before it installs
  anything, and refuses an option with no value or with no command after it
* fix: universal.sh unpacks into a new directory made with mktemp, and exits
  on an unsupported platform or option value

## v5.19.0

* feat: srvd decides each side's relay auth mode from what the client told it,
  never from a timing window, so slow legacy clients and daemons are no longer
  refused; `--relay-auth-detect-window-ms` has no effect, and srvd's usage
  text no longer lists it
* BREAKING CHANGE: against this srvd, a v5.18.0 to v5.18.2 client given
  `--relay-auth-mode escr` fails at connect when its daemon authenticates to
  the relay but cannot do ESCR, and a v5.18.0 to v5.18.2 client's default
  session with an ESCR daemon fails if its auth_modes notification does not
  arrive in time
* fix: srvd fails a relay socket's authentication as soon as the socket
  closes or errors, instead of holding it until the 30-second authentication
  limit
* feat: npt and sshnp tell srvd each side's relay auth mode, so against this
  srvd `--relay-auth-mode escr` with a daemon that can't do ESCR uses ESCR on
  the client's side and legacy on the daemon's
* feat: npt and sshnp remember each daemon device's ping answer on the
  client's own atServer; until one is recorded, a session waits for the
  daemon's ping before asking srvd for ports
* feat: a session whose daemon's relay auth support changed since it was last
  seen fails with a message saying what changed and whether the client's
  record of the daemon was updated, and the retry uses the daemon's current
  answer
* fix: npt, sshnp and NoPorts Desktop fail a session at once, naming the
  daemon and device, when the daemon answers the ping with a heartbeat that
  is not a JSON object
* build: take socket_connector 2.7.0, so a tunnel connection closes once data
  has waited two minutes for one of its ends to read it, and a closing
  connection ends within 30 seconds even when an end has stopped reading
* feat: srvd's `--telemetry-collector-atsign` sends session telemetry to a
  collector Atsign, for the Atsigns on the opted-in list it shares with the
  relay; off when absent
* feat: srvd ends a session it reports within 10 seconds of the enrollment
  one of its sides signed with being revoked;
  `--reported-signing-key-check-secs` sets how often it re-checks, 3 by default
* feat: srvd closes a session's sockets at once when it ends the session
  because the enrollment one of its sides signed with was revoked
* feat: srvd stops gracefully on SIGINT, or SIGTERM outside Windows, within 12
  seconds; give its container a 15-second stop grace period (Docker's default
  is 10)
* fix: sshnpd creates `~/.ssh/authorized_keys` when it is missing, so an sshnp
  session to a freshly installed device no longer fails with
  `PathNotFoundException`, and an sshnpd run with `-s` no longer drops the
  public key a client sends it
* fix: sshnpd builds the `authorized_keys` line for a key a client sends with
  `-s` itself, starting `from="127.0.0.1,::1"`, followed by any
  `--sshpublickey-permissions`
* fix: sshnpd leaves a `from=` option out of `--sshpublickey-permissions`,
  with a warning at startup
* fix: srvd refuses a session request whose session id is not a UUID
* fix: srvd refuses a session request whose device-side Atsign is not a valid
  Atsign, and tells a client why it refused a malformed request, so the client
  fails at once instead of waiting out its timeout
* fix: npp's warning for a stored rule it doesn't load says where the rule is
  stored and how to remove it
* fix: a manager RPC delete also removes a stored rule npp didn't load because
  it names a rule that isn't stored
* fix: a manager RPC delete naming an id npp doesn't hold is answered with an
  error naming it
* fix: npp answers a manager RPC delete whose value doesn't name its rule's id
  as a string, or a put or delete whose value isn't a JSON object, with an
  error saying what it must hold
* fix: universal.sh installs `/etc/noports/sshnpd.yaml` owned by root, mode
  640, readable by the service user's group, since it can hold the keys
  passphrase. A `--local` systemd install takes the unit and the config
  template from `sshnp/systemd.nfpm` and `sshnp/config`, where the release
  archive keeps them
* fix: `sshnpd --doctor` no longer counts its own process as the running daemon
* fix: `sshnpd --doctor` reports a check it cannot complete as a warning
  naming the error, and runs the remaining checks
* fix: the `sshnpd-slim` Docker image has a writable `/tmp`, so srv, which
  sshnpd starts for each session, no longer exits at startup

* ci: the Windows release job signs in to Azure only when it is about to
  sign, after every build step, instead of first
## v5.18.2

* feat: sshnpd and srvd take their session locks with at_client's server
  mutex, so on an atServer from c3.16.3 or p3.16.5 the locks leave no commit
  log entry
* feat: at_activate list shows the key expiry each enrollment asked for, and
  with an atServer from c3.16.4 or p3.16.5, list, fetch, approve and
  auto_approve show when each enrollment expires
* fix: srvd closes a session's ports at once when it can't take the session's
  lock, rather than after 30 seconds
* fix: sshnp, npt, sshnpd and srvd log a session request by its type and
  atSigns, not its keys
* fix: sshnpd and srvd log a request of a type they don't handle by its type
  and sender, not its value
* fix: srv logs a control message it can't handle by its type and the error,
  not the message itself
* fix: sshnp and npt log whether a device's response could be read and
  verified, not the response itself
* fix: logs write control characters, bidirectional formatting characters and
  line separators in a message as visible escapes, and indent a message's
  later lines
* fix: an atKeys file that isn't valid JSON is reported with the position
  where it stops being valid, and a field that isn't valid base64 with its
  name and position
* fix: when an atServer refuses an activation, at_activate reports its reason
* fix: npp_client says whether the atServer refused the atSign it signs in as
  (`-a`), and why, or the atDirectory has no atServer for it, or its atServer
  could not be reached, rather than calling every failure unreachable
* fix: sshnp, sshnpd, srvd, npp, npp_atserver and policy services built on
  npa_bootstrapper report an atSign the atDirectory has no atServer for as not
  found, rather than unreachable, when this device has opened it before
* chore: sshnpd logs a session lock it can't take at warning
* chore: load-balanced sshnpd instances, and srvd serving clients older than
  v5.11.2, need their atServer at p3.13.0 or later; on an older one every
  sshnpd instance handles every session request, and srvd answers no session
  from those clients
* feat: npp logs rulesLoaded, heartbeat and stopped events to the event
  logging Atsign, and on SIGINT or SIGTERM sends stopped before it exits
* feat: npp logs manager RPC rule changes and refused senders to the event
  logging Atsign
* fix: npp saves manager RPC deletes and checks puts before saving them, so
  the rules it loads on a restart match the changes it accepted
* fix: npp assigns every new rule a random id
* fix: deleting an npp client, client group or service also deletes the client
  group members and service ACLs naming it, and the answer lists them
* fix: npp answers a daemon delete with an error while a service names the
  daemon, saying how many do
* fix: npp answers a put naming a rule it doesn't hold with an error, and
  saves nothing
* fix: tightened how npp loads its stored rules
* fix: tightened how npp_atserver loads its policy groups
* feat: at_activate is at_client_cli's at_activate: its --help reports
  at_client_cli's version, and --arx and --drx match app and device names
  whatever their case
* feat(BREAKING CHANGE): np_admin and npevents take the root domain only as
  `-r` or `--root-server`, not `-d` or `--legacy-root-domain`, and
  at_activate no longer accepts `--hashingAlgoType`, which it ignored
* feat: npt, npevents and np_admin, given an atKeys file that holds only an
  enrollment request, wait for its approval and then run, rather than
  failing; a denial or expiry ends them
* feat: npt, npevents and np_admin, given an atKeys file whose enrollment was
  denied, cancelled or expired, say so and stop at once
* feat: npt, npevents and np_admin print warnings to stderr without `-v`,
  such as a notification they could not decrypt
* fix: after an enrollment request expires, the next at_activate or noports
  activate run submits a new request rather than resuming the expired one
* build: at_client 4.0.0, at_client_cli 1.0.0 in place of at_onboarding_cli
  and at_cli_commons, at_auth 4.0.0, at_lookup 4.0.0 and at_utils 4.0.0

## v5.18.1

* fix: atSigns whose RSA PKAM key is 1024 bits authenticate again
* fix: data that NoPorts v5.0.0 to v5.6.1 and the v5.7.0 pre-releases wrote,
  such as policy groups saved by those releases' np_admin, is read decrypted
  again
* fix: a policy service answers a request it can't parse with a refusal and
  keeps running
* chore: a policy service needs its atServer at p3.13.0 or later; on an older
  one it answers no requests
* chore: on an atServer from c3.16.3 or p3.16.5, the policy service's
  per-request lock leaves no commit log entry
* build: at_client 3.15.0-rc7, at_auth 4.0.0-rc6 and at_onboarding_cli
  2.0.0-rc7

## v5.18.0

* feat: `npt --debug` logs everything at FINEST
* feat: `noports activate`, run again after an interruption, waits on the
  enrollment request it already submitted rather than submitting another
* feat: `at_activate` has new `decrypt` and `version` commands, a
  `--posture` option for `onboard` and `enroll`, and `--key-exchange` for
  `enroll`; `--hashingAlgoType` is accepted but ignored
* chore: `at_activate` with no command still runs `onboard`, but warns
  that the form is deprecated, so write `at_activate onboard -a <atSign>`
* feat: the keyfile `at_activate onboard` or `enroll` creates is owner-only
  (0600), so a daemon running as a different user can't read it until you
  change its permissions. Released versions can still read the keyfiles it
  writes by default. When it rewrites a keyfile it keeps the old one as
  `.bak` (or `.pre-v1` if it was in the old format), and the rewritten
  keyfile gets the default file mode
* feat: a daemon started before its atSign is activated exits at once with
  the atServer's reason, rather than waiting about 20 seconds
* fix: sshnpd refuses a session request whose session id isn't a UUID, and
  removing a session's ephemeral key no longer removes other
  `authorized_keys` lines
* fix: srvd accepts an ESCR-authenticated socket only when it is signed by
  the atSign of the side it claims
* feat: srvd accepts ESCR relay authentication signed with ML-DSA-65 as
  well as RSA, and a client or daemon whose enrollment holds signing keys of
  its own can now use ESCR
* feat: srvd ends a tunnel once the client's or daemon's enrollment is
  revoked, superseded, deleted or expired, for each side that authenticated
  with ESCR, checking every 5 minutes by default; `--signing-key-check-secs`
  sets how often (0 turns it off)
* feat: srvd looks up signing keys straight from each key's atServer over
  HTTPS, so one slow or unresponsive atServer no longer holds up other
  sessions; srvd now connects out to atServers itself
* feat: sshnp and npt sign each session request with the client's
  enrollment key, and sshnpd ends a signed session once that enrollment is
  revoked, superseded, deleted or expired, checking every 10 seconds by
  default; `--client-key-check-secs` sets how often (0 turns it off), and
  `--require-enrollment-signature` refuses requests from clients that don't
  sign this way. A session that outlives a restart of sshnpd is no longer
  checked. sshnpd looks the key up straight from the client's atServer over
  HTTPS, so it needs outbound access to that atServer for the check
* fix: `srvd --manager` accepts session requests only from the manager
  itself
* fix: a long-running srvd no longer keeps a receive port open for every
  session it has relayed
* fix: srvd refuses a port 443 session request it can't serve (payload
  mode, or a side that won't authenticate) as soon as it arrives
* fix: sshnpd no longer leaves a session's ephemeral key in
  `authorized_keys`, or drops a new session's key, when sessions start and
  end at the same moment
* fix: `npp_atserver` keeps running when a notification can't be read
* test: more test coverage for policy service
* fix: sshnp and npt act on the first response from the relay they asked,
  and ignore later responses and any from another atSign
* fix: sshnpd discards malformed policy configs
* fix: regex consistency
* fix: srvd takes a session's event logging config only from the session's
  daemon
* fix: sshnp and npt act on the daemon's first response and ignore any later
  ones
* fix: `--list-devices` credits each heartbeat to the daemon that sent it,
  and skips malformed ones
* feat: npevents adds the sending atSign to each event it prints
* fix: sessions work when the client, daemon and relay share an atSign
* test: the in-process harness runs every role as one atSign
* fix: policy services answer only daemons that have rules, and each only
  about itself
* fix: `--list-devices` lists a daemon on the client's own atSign
* build: built on the at_client_sdk release candidates: at_client
  3.15.0-rc6, at_onboarding_cli 2.0.0-rc6, at_cli_commons 3.1.2-rc3 and
  at_auth 4.0.0-rc5, plus at_commons 5.21.0 and at_utils 3.4.2

## v5.17.0

* feat: `srv`/`srvd` tunnel traffic now runs through `at_chops`'s
  OpenSSL-backed AES-CTR cipher via FFI, using hardware acceleration
  (AES-NI on x86, ARMv8 Crypto Extensions on arm64) when `libcrypto` is
  available, falling back to the pure-Dart cipher otherwise
  (`noports_core` 6.15.0)
* fix: `sshnpd`, `sshnp`, `srvd`, `npt`, `npp`, and `at_activate` Docker
  images now install root CA certificates again, so their Dart runtimes can
  validate atServer TLS connections (newer Dart base images stopped
  bundling them)
* fix: relay auth stream wrappers now propagate backpressure to the socket,
  so a fast writer through an authenticated relay can no longer inflate
  srv/srvd memory without bound (~1 GB per 10 s observed under iperf3)
* build: socket_connector pinned to 2.6.0, which bounds in-process relay
  buffering with flush-gated backpressure and enables TCP keep-alive on
  relayed sockets; with both fixes, iperf3 sender and receiver rates through
  a tunnel converge instead of the sender filling process memory. 2.6.0 also
  fixes a race in 2.5.0's backpressure flush that could close a relay side
  mid-stream or stall one direction for good
* fix: `WrappedSSHSocket.close()`/`destroy()` now tear down the
  `StreamController` feeding its AES-CTR encrypter, instead of only closing
  the underlying socket. The FFI-backed cipher only disposes on that
  controller's `onDone`/`onCancel`/`onError`, so the native
  `EVP_CIPHER_CTX` previously leaked until GC on a teardown that went
  through `close()`/`destroy()` rather than `sink.close()`
* fix: srvd's daemon-multi control-channel path now disposes its AES-CTR
  cipher on connection close too, instead of leaking an `EVP_CIPHER_CTX`
  and its native buffers per connection
* fix: `sshnpd-slim` now ships `libcrypto` in its Docker image, so AES-CTR
  runs through OpenSSL's hardware-accelerated path (AES-NI on x86,
  ARMv8 Crypto Extensions on arm64) instead of silently falling back to
  the slower, software-only pure-Dart cipher
* fix: sshnpd's `--ssh-client` option now persists to and reads from the
  correct config key (`/ssh/ssh-client`), instead of a key
  (`/ssh/client`) it never actually wrote

## v5.16.0 (withdrawn)

_Tagged and released 2026-09-09 via #2911, then pulled for being premature.
The git tag and GitHub release were deleted, but its Docker images
(`release-v5.16.0`, `amd64-release-v5.16.0`, `canary-v5.16.0`) are still
live, so this content is preserved here rather than folded into v5.17.0
above — everything below shipped in that release and predates the fixes
and the hardware-accelerated AES-CTR feature listed under v5.17.0._

* fix: share event logging config once as cached key instead of on every
  heartbeat
* fix: daemon policy config logs downgraded from SHOUT to INFO to stop
  flooding Windows Event Viewer
* fix: man pages now generate correctly: `--help` / `--version` output is
  help2man-friendly, and per-binary NAME / EXAMPLES / SEE ALSO boilerplate
  is included (#2650)
* feat: added `--version` to np_admin, npevents, npp_atserver and npp_file
* fix: `npp_file --help` no longer crashes
* fix: `noports` no longer emits ANSI escape codes when output is piped,
  and no longer prints its banner in `--help` output
* fix: `--help` and `--version` now print to stdout (GNU convention);
  usage-on-error still goes to stderr
* fix: Windows MSI installer stamps the correct `ProductVersion` again
  (was stale), fixing major-upgrade detection in Apps & Features — code
  landed on trunk before the tag but was never given its own changelog
  entry in the original release

## v5.15.2

* fix: close stdin in srv process; fixes fd leak

## v5.15.1

* fix: Trust our brew tap when used with brew => 6
* feat: Container detection, Use tarball for headless install

## v5.15.0

* feat: auto select best RV
* fix: Better handling of sudo for universal.sh

## v5.14.13

* feat: sshnpd doctor by @LilianGRD
* ci: Codesign most deeply nested binary first and add np_admin

## v5.14.12

* feat: npp.dart
* feat: npp_client.dart

## v5.14.11

* build: add another copy of windows msi, without the version number in the filename

## v5.14.10

* feat: Update universal.sh to use packages where possible.

## v5.14.9

* build: Ensure noports binary is packaged
* fix: noports cli now accepts --version
* ci: Add trigger for homebrew-tap

## v5.14.8

* ci: Workflow to trigger update of apt and rpm repos

## v5.14.7

* build: Create .deb and .rpm packages
* docs: Add CHANGELOG.md
* feat: remove caching of public key client side in npt and sshnp
* feat: npt, srv, srvd, sshnp, sshnpd --version
* feat: next iteration of policy "npp"
* fix: Ensure SBOM tags are unique
* fix(actions): explicitly declare wix versions
* fix: shell startup script error with arguments
* fix: allow policy default value to fallthrough

## v5.14.6

* fix: Ensure correct token permission for signing images
* fix(noports_core): fix breaking changes from at_commons 5.8.0
* ci: Workflow to keep windows-signer self hosted runner alive
* feat: Noports CLI implementation
* chore: update sshnoports version to 5.14.6
* chore: update noports_core to 6.10.5 and dart run melos bootstrap

## v5.14.5

* fix: reduce npt control channel heartbeat interval from 30m to 5m
* fix: found and wrapped failed notification with a try block

## v5.14.4

* fix: fixed edge case where daemons could become unresponsive after persistent
  adverse network conditions
* feat: NoPorts Desktop. Automatic open of URI if selected after connection
  established
* fix: create default tool tip on tray Icon
* fix: Tool Tray behavior fixed on Windows and settings window now opens when
  click from tool tray

## v5.14.3

* fix: In the RelayAuthVerifiers, handle all exceptions the same way, so none
  are uncaught within an isolate
* fix: Fixed UI issues in NoPorts Desktop
* fix: Update appName in EnrollmentRequest to use Constants.namespace.
* fix: noports desktop switching atsigns refreshes authorisation and policy
  screen.
* fix: disable background when enrolling

## v5.14.2

* feat(noports): Enable redundancy support for Policy Servers
* feat: sshnpd: 'inline' srv execution, 'strict' mode, notification pre-
  processing
* fix: always do policy check even if policy atSign is same as client atSign
* feat: add `--help` flag to srv, and some additional usage info
* feat: Noports session logging
* fix(windows): high cpu usage in windows service
* feat: add `debug` flag to noports daemon
* fix: remove `late` from AtEventConfig?
* fix: Fix bug where sshnpd could become unresponsive when using proxy service
* fix: `*:*` for permit-open NoPorts Desktop UI
* fix: pick up version of at_server_status which has been patched to work with
  atServer proxy services
* fix: have desktop app emit notifications with same namespaces as the np_admin
  service does
* fix: policy cache on edit/save
* docs: update changelog for Desktop app release 1.7.0+24
* build: noports_core: update pubspec and changelog for release 6.9.0
* feat(noports): consume at_client v3.9.2 to enable redundancy support for
  Policy Servers
* ci: Ensure cosign binary is in place
* chore: remove old windows installer
* feat: windows-msi certupdater script
* docs: How to verify SLSA and image signing
* chore: remove legacy installers and update windows readme
* ci: Complete ps1 removal
* feat: sshnpd: 'inline' srv execution, 'strict' mode, notification pre-
  processing
* fix: always do policy check even if policy atSign is same as client atSign
* feat: add `--help` flag to srv, and some additional usage info
* fix: srvd.dart respects ENABLE_SNOOP environment variable
* feat: support to run multiple Policy Servers at the same time
* feat: noPorts desktop allow IPv6 numeric entries
* feat: Noports session logging
* chore: prepare for v5.14.0 release
* fix(windows): high cpu usage in windows service
* feat: add `debug` flag to noports daemon
* fix: remove `late` from AtEventConfig?
* build: release 5.14.1

## v5.14.1

* feat(noports): Enable redundancy support for Policy Servers
* feat: sshnpd: 'inline' srv execution, 'strict' mode, notification pre-
  processing
* fix: always do policy check even if policy atSign is same as client atSign
* feat: add `--help` flag to srv, and some additional usage info
* feat: Noports session logging
* fix(windows): high cpu usage in windows service
* feat: add `debug` flag to noports daemon
* fix: remove `late` from AtEventConfig?
* fix: `*:*` for permit-open NoPorts Desktop UI
* fix: pick up version of at_server_status which has been patched to work with
  atServer proxy services
* fix: have desktop app emit notifications with same namespaces as the np_admin
  service does
* fix: policy cache on edit/save
* docs: update changelog for Desktop app release 1.7.0+24
* build: noports_core: update pubspec and changelog for release 6.9.0
* feat(noports): consume at_client v3.9.2 to enable redundancy support for
  Policy Servers
* ci: Ensure cosign binary is in place
* chore: remove old windows installer
* feat: windows-msi certupdater script
* docs: How to verify SLSA and image signing
* chore: remove legacy installers and update windows readme
* ci: Complete ps1 removal
* feat: sshnpd: 'inline' srv execution, 'strict' mode, notification pre-
  processing
* fix: always do policy check even if policy atSign is same as client atSign
* feat: add `--help` flag to srv, and some additional usage info
* fix: srvd.dart respects ENABLE_SNOOP environment variable
* feat: support to run multiple Policy Servers at the same time
* feat: noPorts desktop allow IPv6 numeric entries
* feat: Noports session logging
* chore: prepare for v5.14.0 release
* fix(windows): high cpu usage in windows service
* feat: add `debug` flag to noports daemon
* fix: remove `late` from AtEventConfig?
* build: release 5.14.1

## v5.14.0

* fix: `*:*` for permit-open NoPorts Desktop UI
* fix: pick up version of at_server_status which has been patched to work with
  atServer proxy services
* fix: have desktop app emit notifications with same namespaces as the np_admin
  service does
* fix: policy cache on edit/save
* docs: update changelog for Desktop app release 1.7.0+24
* build: noports_core: update pubspec and changelog for release 6.9.0
* feat(noports): consume at_client v3.9.2 to enable redundancy support for
  Policy Servers
* ci: Ensure cosign binary is in place
* chore: remove old windows installer
* feat: windows-msi certupdater script
* docs: How to verify SLSA and image signing
* chore: remove legacy installers and update windows readme
* ci: Complete ps1 removal
* feat: sshnpd: 'inline' srv execution, 'strict' mode, notification pre-
  processing
* fix: always do policy check even if policy atSign is same as client atSign
* feat: add `--help` flag to srv, and some additional usage info
* fix: srvd.dart respects ENABLE_SNOOP environment variable
* feat: support to run multiple Policy Servers at the same time
* feat: noPorts desktop allow IPv6 numeric entries
* feat: Noports session logging
* chore: prepare for v5.14.0 release

## v5.13.0

* feat: policy server heartbeat + noports desktop status light
* chore: `pinController.text.toUpperCase()`
* feat: proxy support for `npt_flutter`
* fix: npt_flutter read the correct heartbeat key namespace and unify the
  heartbeat rpc notifications to use `sshnp` namespace
* feat: `useRemoteAtServer:true` in `atClient.getKeys`
* fix: policy status light and npp_atserver time synchronization
* chore: update version to 1.6.2+21 and remove policy status light and …
* fix: use KillMode=process for sshnpd.service
* feat: Consume atkeys pass-phrase changes in noports
* feat: sshnpd config file support using config package
* feat(tools): introduce windows-msi as new installation method on windows
* fix(windows-msi): fix config and event viewer errors
* fix(windows-msi): config wasn't being placed in ProgramData and service
  install was trying to start
* fix: pick up bug fix to at_client_mobile.KeyChainManager
* feat: windows codesign
* docs: Correct repo name
* docs: CHANGELOG.md 1.6.0+19 and 1.6.1+20
* chore: update version to 1.6.1+20 and msix_version to 1.6.1.0
* ci: Add Docker image signing and more SLSA
* fix: Permissions for combine images step
* fix: Remove SLSA for workflow
* build: unset `engine-strict=true` so that dependabot can run to completion
* ci: Add SLSA to images
* docs: Link to public sbomified profile
* chore: update version to 1.6.3+22 and change log.
* @srieteja made their first contribution in https://github.com/atsign-
  foundation/noports/pull/2207

## v5.12.1

* feat: standardize our binaries with `--root-server`
* feat: add `--license-key` alias for `cramkey` when running `at_activate
  onboard`
* feat: add a warning message before onboarding attempts to cut keys that
  presents a message explaining importance of backing up keys and prompting the
  user asking if they understand the risks of not backing up keys
* made it so that passing `--cramkey` (or `--license-key`) to the `onboard`
  command will skip the warning message inherently
* add a `--yes` | `-y` flag to the `onboard` command to skip this warning
  message
* Added proxy support for: `at_activate onboard --rootServer
  proxy:<host>:<port>`
* Added proxy support for: `at_activate enroll --rootServer proxy:<host>:<port>`
* feat: add `--root-server` option to specify root server domain (alias for
  backwards compatibility: `--root-domain`)
* feat: created mutex for sshnpd for load balancing/redundancy etc
* feat: Added --local-host <IP/FQDN> to NPT
* chore: Consistent use of debian:stable-{DATE}-slim
* fix: Use -p flag for mkdir
* chore: Ensure addgroup command is available
* test: added unit test for profile.dart.
* chore: Ensure addgroup is in place for Trixie based Dart images
* ci: Switch from go install to GitHub Action for osv-scanner
* fix(npt_flutter): support flutter stable 3.35.1
* build: upgrade at_commons dependency to 5.6.1; more osv scanning
* docs: Add sbomify badge
* feat: Add SBOM using Conan lock file
* fix: Move checkout to before download
* ci: Add COMPONENT_NAME of csshnpd to SBOM
* feat: npt_flutter basic policy + ui top bar + 443 checkbox in profile edit
  form
* feat: NoPorts Desktop keep alive checkbox
* build: run dart run build_runner build during CI
* build: update version.dart in sshnoports and noports_core for release
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* fix: linux build for NoPorts desktop

## v5.12.0

* feat: standardize our binaries with `--root-server`
* feat: created mutex for sshnpd for load balancing/redundancy etc
* feat: Added --local-host <IP/FQDN> to NPT
* chore: Consistent use of debian:stable-{DATE}-slim
* fix: Use -p flag for mkdir
* chore: Ensure addgroup command is available
* test: added unit test for profile.dart.
* chore: Ensure addgroup is in place for Trixie based Dart images
* ci: Switch from go install to GitHub Action for osv-scanner
* fix(npt_flutter): support flutter stable 3.35.1
* build: upgrade at_commons dependency to 5.6.1; more osv scanning
* docs: Add sbomify badge
* feat: Add SBOM using Conan lock file
* fix: Move checkout to before download
* ci: Add COMPONENT_NAME of csshnpd to SBOM
* feat: npt_flutter basic policy + ui top bar + 443 checkbox in profile edit
  form
* feat: NoPorts Desktop keep alive checkbox
* build: run dart run build_runner build during CI
* build: update version.dart in sshnoports and noports_core for release
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* fix: linux build for NoPorts desktop

## v5.11.2

* feat: Enable daemons and policy service to use the same atSign
* feat: add `--help` flag to the sshnpd binary
* feat: twin keys for control socket and data sockets
* feat: Have npt send a heartbeat over the npt control socket. These heartbeats
  are intended to let zealous network intermediaries know that the npt control
  socket is not dead
* feat: Allow clients (npt, sshnp, noports desktop app, etc.) to request the use
  of port 443 on the relay for this session, rather than a pair of random ports
* feat: New & stronger authentication (ESCR - Encrypted Signed Challenge
  Response) of new socket connections to the relay, eliminating potential for
  replay attacks
* fix: make sure ~/.ssh is owned by the user
* fix: better srvd exception handling
* feat: improve time-to-session

## v5.11.1

* feat: Enable daemons and policy service to use the same atSign
* feat: add `--help` flag to the sshnpd binary
* feat: twin keys for control socket and data sockets
* feat: Have npt send a heartbeat over the npt control socket. These heartbeats
  are intended to let zealous network intermediaries know that the npt control
  socket is not dead
* feat: Allow clients (npt, sshnp, noports desktop app, etc.) to request the use
  of port 443 on the relay for this session, rather than a pair of random ports
* feat: New & stronger authentication (ESCR - Encrypted Signed Challenge
  Response) of new socket connections to the relay, eliminating potential for
  replay attacks
* fix: make sure ~/.ssh is owned by the user
* fix: better srvd exception handling

## v5.11.0

* fix: Enable daemons and policy service to use the same atSign
* feat: add `--help` flag to the sshnpd binary
* feat: twin keys for control socket and data sockets
* feat: Have npt send a heartbeat over the npt control socket. These heartbeats
  are intended to let zealous network intermediaries know that the npt control
  socket is not dead
* feat: Allow clients (npt, sshnp, noports desktop app, etc.) to request the use
  of port 443 on the relay for this session, rather than a pair of random ports
* feat: New & stronger authentication (ESCR - Encrypted Signed Challenge
  Response) of new socket connections to the relay, eliminating potential for
  replay attacks

## v5.10.0

* feat: Have npt send a heartbeat over the npt control socket. These heartbeats
  are intended to let zealous network intermediaries know that the npt control
  socket is not dead
* feat: Allow clients (npt, sshnp, noports desktop app, etc.) to request the use
  of port 443 on the relay for this session, rather than a pair of random ports
* feat: New & stronger authentication (ESCR - Encrypted Signed Challenge
  Response) of new socket connections to the relay, eliminating potential for
  replay attacks

## v5.9.4

* fix: Ensure at_activate is on PATH and that it writes to correct dir

## v5.9.3

* fix: ensure srvd always handles resets properly
* feat: srvd: default `per-session-storage` to true

## v5.9.2

* fix: universal sh
* fix: policy admin webapp: fix main.js to work with svelte 5
* feat: better feedback to users from the activate CLI

## v5.9.1

* feat: Added Dockerfiles for sshnp and npt then updated automation to update
  dockerhub containers on release
* fix: Have relays bind ports before locking the response mutex
* fix: device name help in sshnpd

## v5.9.0

* feat: enable load balancing across multiple NoPorts relay services for a given
  relay atSign in https://github.com/atsign-foundation/noports/pull/1796
* build: Update various atPlatform dependencies to pick up other fixes /
  enhancements (at_client 3.4.1, at_cli_commons 2.0.0, at_onboarding_cli 1.8.3,
  at_auth 2.1.0, at_lookup 3.0.51, at_commons 5.3.0)

## v5.8.7

* feat(breaking): at_activate interface for C
* ci: Update to build and package at_activate binary
* fix: always try to create systemd conf dir

## v5.8.6

* ci: Workaround for armv7 on arm64 runners

## v5.8.5

* ci: Move armv7 build back to x64 runner

## v5.8.4

* ci: Reinstantiate riscv64 build (using Arm runner)
* ci: Use arm runner for arm64 and armv7 images

## v5.8.3

* Maintenance and dependency updates.

## v5.8.2

* fix: fresh install universal.sh systemd

## v5.8.1

* fix: Typos and UI issues addressed.
* fix: stable monitor connections in c sshnpd
* chore: version number updated and dependency overrides added fot meta.
* feat: add activate_cli and executables
* chore: update atsdk version
* chore: update dependencies

## v5.8.0

* Maintenance and dependency updates.

## v5.7.0

* A simple NoPorts policy service `npp_atserver`
* An API to manage NoPorts policy rules `npp_admin`
* A web UI which uses the API (bundled with `npp_admin`)
* Full documentation is being created
  [here](https://docs.noports.com/reference/policy)
* fix: fix issues which would occur when a large number of sockets are created
  concurrently in https://github.com/atsign-foundation/noports/pull/1509
* This change greatly improves the stability of http/https pages which load a
  large number of assets very quickly.
* With this change, using web applications over a bare noports tunnel should be
  suitable for nearly all use-cases.
* fix: Use `restart` (rather than `start`) for systemd service in
  https://github.com/atsign-foundation/noports/pull/1409
* feat: Better defaults for sshnpd's --permit-open in https://github.com/atsign-
  foundation/noports/pull/1353
* fix: Ensure npt rejects malformed atSign args in https://github.com/atsign-
  foundation/noports/pull/1332
* feat: use SshnpRequest class and validate against permissions in
  https://github.com/atsign-foundation/noports/pull/1381
* fix: Add no-encrypt-traffic option to npt in https://github.com/atsign-
  foundation/noports/pull/1401
* Can be useful for test rigs. Should _not_ be used for production.
* fix: allow leading underscore in device name in https://github.com/atsign-
  foundation/noports/pull/1427
* fix: Fix the regular expression for the daemon's notification subscription in
  https://github.com/atsign-foundation/noports/pull/1557
* ci: Replace Syft with sbomify in https://github.com/atsign-
  foundation/noports/pull/1536
* ci: Refactor web admin to separate noarch job in https://github.com/atsign-
  foundation/noports/pull/1553
* The release notes above summarize the changes for the scripts / binaries / etc
  available via this releases' assets.
* In the full change log below, there are many other changes
* Changes to the C implementation will be included once the C daemon is GA
* Changes to the NoPorts Desktop app will be covered in the NoPorts Desktop's
  release notes.

## v5.7.0-alpha-8

* docs(automated): Update docs from Gitbook
* chore: Greater consistency in spacing and formatting of options
* ci: Replace Syft with sbomify
* ci: Don't always cleanup
* ci: Refactor web admin to separate noarch job

## v5.7.0-alpha-7

* fix: fix issues seen in "multi" mode when a large number of sockets are
  created concurrently
* build: update policy admin api pubspec.lock
* build: exclude policy admin webapp assets from the docker distributions
* build: multibuild.yaml: Exclude riscv64 from other_build's platform list

## v5.7.0-alpha-6

* fix: np admin static serving
* feat: use the `AtRpc.allowAll` flag introduced by at_client version 3.2.0
* fix: profile screen and all other screens associated with the profile screen
  updated to the Figma design.
* chore: use git dependency instead of path

## v5.7.0-alpha-5

* ci: policy docker build
* fix: don't include dist in path
* fix: remove link from dockerfile
* feat: policy service beta

## v5.6.1

* fix: handle chmod errors in dart
* fix: more time for npt control socket creation
* fix: (i) fix race condition in daemon-side multi srv; (ii) add `\n` separator
  to npt control messages
* fix: use wrapped chown method in all places
* ci: parallel e2e tests
* docs: Update Readme
* test: Add unit tests
* fix: e2e tests crashing
* fix: When running npt in keep-alive mode then the keep-alive loop should never
  exit due to an exception from `npt.run()`
* test: Add unit test related to sshnpd
* feat:  adding activation inside universal.sh
* fix: ensure NptImpl's `preRun` is being executed only once when npt cli is run
  without the `-x` flag

## v5.5.0

* ci: skip e2e only docs
* docs(automated): Update docs from Gitbook
* feat: npt: added 'keep-alive' flag, and an adjustable session timeout
* fix: ensure directories we create as root are chown-ered to user

## v5.4.0

* feat: C daemon
* docs: Put copy of LICENSE in repo root
* ci: Add cppcheck for static analysis of C packages
* feat: [c daemon] verify_envelope_signature
* feat: powershell installation script
* fix: add universal.ps1 to multibuild.yaml
* fix: include .ps1 for signing
* fix: make sure necessary directories exist
* fix: C SSHNPD memory leaks before SSH connection established
* fix: use correct arch in multibuild.yaml
* feat: quiet mode (-q | --quiet) + sshd check
* fix: skipping macOS related tasks due to name change
* fix: remove duplicate os' in our build matrix
* @realvarx made their first contribution in https://github.com/atsign-
  foundation/noports/pull/1120

## v5.3.0

* This version changes the default storage location which was previously
  `$HOME/.sshnp`, so this directory is no longer generated when it should be.
  The patch for this bug is already included in the next release (v5.4.0 - a
  pre-release version as of writing this).
* Before installing, run this command:
* fix: Update terminal fontstyle and size
* feat: Key Bindings to navigate between terminal tabs and change terminal font
  size
* fix: 902 noports desktop enhancements v4
* fix: locked up session can now be closed
* fix: Multibuild workflow notifications
* docs(automated): Update docs from Gitbook
* fix: tweak buildBinaries for consistency
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* feat: Add check for keys in .ssh
* chore: Consolidate dependabot directories
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* feat: feedback email added to support screen
* feat: sshpublickey permissions
* feat: More robust downloading
* feat: No ports desktop 1.0.0+5
* fix: urgent patch on python sshnpd
* fix: python sshnpd threading issue
* chore: cleanup unused dependencies in sshnpdpy
* docs: Fix double logo on PyPI
* fix: Working directory for PyPI README diff
* docs: Update README with more detailed instructions
* fix: Working directory for README generation
* fix: sshnp: various arg parsing issues
* ci: Add SBOMs and SLSA attestation to Dart and Python releases
* fix: make the user own local/bin with sudo
* build: use the trunk branch from the dartssh2 fork at
  https://github.com/atsign-foundation/dartssh2
* gkc: fix 1061
* test: Add e2e tests using APKAM keys
* feat: Update Data Plane Diagram
* fix: key management dialogs updated to allow text to scale based on d…
* fix: Ssh no ports desktop 1.0.0+6
* feat: add --quiet flag to the sshnp and npt CLIs
* feat: make daemon storage location map to its device name
* fix: Added default value for bin/srv's `local-host` option
* fix: snake case validation for device name
* feat: set a 1-minute ttln (notification time-to-live)
* feat: No double ssh when sockets encrypted
* @TylerTrott made their first contribution in https://github.com/atsign-
  foundation/noports/pull/1069

## v5.2.1-rc1

* SBOMs and SLSA

## v5.2.0

* Policy plane for delegated authorization
* Fixes and improvements to universal.sh installer
* fix: the rest of universal installer
* chore: remove legacy scripts
* chore: add slim build to promote script
* docs(automated): Update docs from Gitbook
* fix: sudo suggest
* ci: build sshnpd for windows
* ci: run unit_tests on release branches
* feat: install srv as part of the client installation process
* feat: Include allowed services in ping
* feat(sshnpd): deprecate -u in favor of -h
* ci: Release automation
* ci: Automate tagging of latest releases
* docs(automated): Update docs from Gitbook
* chore: deprecate -h, only -f needed for list-devices
* feat: NoPorts policy plane aka delegated authorization
* fix: srv binary missing message, add more detail
* fix: a bunch of small universal.sh bugs
* fix: Correct prefix for temp branch
* fix: Ownership should be applied to .atsign rather than keys subdirectory

## v5.2.0-rc1

* fix: the rest of universal installer
* chore: remove legacy scripts
* chore: add slim build to promote script
* docs(automated): Update docs from Gitbook
* fix: sudo suggest
* ci: build sshnpd for windows
* ci: run unit_tests on release branches
* feat: install srv as part of the client installation process
* feat: Include allowed services in ping
* feat(sshnpd): deprecate -u in favor of -h
* ci: Release automation
* ci: Automate tagging of latest releases
* docs(automated): Update docs from Gitbook
* chore: deprecate -h, only -f needed for list-devices
* feat: NoPorts policy plane aka delegated authorization
* fix: srv binary missing message, add more detail
* fix: a bunch of small universal.sh bugs

## v5.1.1-rc.1

* fix: the rest of universal installer
* chore: remove legacy scripts
* chore: add slim build to promote script
* docs(automated): Update docs from Gitbook
* fix: sudo suggest

## v5.1.0

* Added npt (No Ports tunnel) client which allows the creation of a No Ports tcp
  tunnel without ssh.
* New universal.sh installer for macos and linux included with the release (docs
  will be available on docs.noports.com soon)
* This new installer will help guide you through installing no ports for either
  client, device or both
* The client will also have an ease of use script called np.sh, which will be
  installed to `$HOME/.local/bin`
* chore: added msix config
* chore: Release v5.0.2
* fix: profiles are refreshed when first sync after onboarding is completed
* fix: bool fields remains the value the user selected
* docs(automated): Update docs from Gitbook
* 776 onboarding widget too large for the minimum desktop size
* Sshnp gui with composition
* docs(automated): Update docs from Gitbook
* chore: improve installer config documentation
* fix: dependency hell
* feat: have the daemon support multiple manager atSigns
* chore: show the correct params in the config file
* docs(automated): Update docs from Gitbook
* feat: updated faq.md
* docs(automated): Update docs from Gitbook
* feat: create slim version of sshnpd docker container that connects to hosts
  sshd
* feat: npt (NoPorts Tunnel) - noports but without ssh
* build: update socket_connector dependency to published version 2.1.0
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs: Update README.md logo
* docs: Update README.md logo
* fix: Correct handling of mixed-case device names
* fix: testing feedback fixes implemented
* fix: 786 no ports desktop enhancements
* ci: ensure that dependencies are being properly kept up to date
* docs(automated): Update docs from Gitbook
* fix: No port desktop 1.0.0+4
* docs(automated): Update docs from Gitbook
* test: e2e tests iteration 2
* feat: npt: use different session keys for each socket pair
* ci: universal.sh tagged version build output
* feat: universal versioned installer
* test: fix flaking e2e test (DRAFT)
* feat: Updated bundle file to mention comma separated list of atsigns …
* docs: Link scorecard badge to viewer
* @sachins-geekyants made their first contribution in https://github.com/atsign-
  foundation/noports/pull/698
* @jenmonroe made their first contribution in https://github.com/atsign-
  foundation/noports/pull/810

## v5.1.0-rc.11

* chore: added msix config
* chore: Release v5.0.2
* fix: profiles are refreshed when first sync after onboarding is completed
* fix: bool fields remains the value the user selected
* docs(automated): Update docs from Gitbook
* 776 onboarding widget too large for the minimum desktop size
* Sshnp gui with composition
* docs(automated): Update docs from Gitbook
* chore: improve installer config documentation
* fix: dependency hell
* feat: have the daemon support multiple manager atSigns
* chore: show the correct params in the config file
* docs(automated): Update docs from Gitbook
* feat: updated faq.md
* docs(automated): Update docs from Gitbook
* feat: create slim version of sshnpd docker container that connects to hosts
  sshd
* feat: npt (NoPorts Tunnel) - noports but without ssh
* build: update socket_connector dependency to published version 2.1.0
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs: Update README.md logo
* docs: Update README.md logo
* fix: Correct handling of mixed-case device names
* fix: testing feedback fixes implemented
* fix: 786 no ports desktop enhancements
* ci: ensure that dependencies are being properly kept up to date
* docs(automated): Update docs from Gitbook
* fix: No port desktop 1.0.0+4
* docs(automated): Update docs from Gitbook
* test: e2e tests iteration 2
* feat: npt: use different session keys for each socket pair
* ci: universal.sh tagged version build output
* feat: universal versioned installer
* test: fix flaking e2e test (DRAFT)
* feat: Updated bundle file to mention comma separated list of atsigns …
* @sachins-geekyants made their first contribution in https://github.com/atsign-
  foundation/noports/pull/698
* @jenmonroe made their first contribution in https://github.com/atsign-
  foundation/noports/pull/810

## v5.1.0-rc.9

* chore: added msix config
* chore: Release v5.0.2
* fix: profiles are refreshed when first sync after onboarding is completed
* fix: bool fields remains the value the user selected
* docs(automated): Update docs from Gitbook
* 776 onboarding widget too large for the minimum desktop size
* Sshnp gui with composition
* docs(automated): Update docs from Gitbook
* chore: improve installer config documentation
* fix: dependency hell
* feat: have the daemon support multiple manager atSigns
* chore: show the correct params in the config file
* docs(automated): Update docs from Gitbook
* feat: updated faq.md
* docs(automated): Update docs from Gitbook
* feat: create slim version of sshnpd docker container that connects to hosts
  sshd
* feat: npt (NoPorts Tunnel) - noports but without ssh
* build: update socket_connector dependency to published version 2.1.0
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs: Update README.md logo
* docs: Update README.md logo
* fix: Correct handling of mixed-case device names
* fix: testing feedback fixes implemented
* fix: 786 no ports desktop enhancements
* ci: ensure that dependencies are being properly kept up to date
* docs(automated): Update docs from Gitbook
* fix: No port desktop 1.0.0+4
* docs(automated): Update docs from Gitbook
* test: e2e tests iteration 2
* feat: npt: use different session keys for each socket pair
* ci: universal.sh tagged version build output
* feat: universal versioned installer
* test: fix flaking e2e test (DRAFT)
* feat: Updated bundle file to mention comma separated list of atsigns …
* @sachins-geekyants made their first contribution in https://github.com/atsign-
  foundation/noports/pull/698
* @jenmonroe made their first contribution in https://github.com/atsign-
  foundation/noports/pull/810

## v5.1.0-rc.8

* chore: added msix config
* chore: Release v5.0.2
* fix: profiles are refreshed when first sync after onboarding is completed
* fix: bool fields remains the value the user selected
* docs(automated): Update docs from Gitbook
* 776 onboarding widget too large for the minimum desktop size
* Sshnp gui with composition
* docs(automated): Update docs from Gitbook
* chore: improve installer config documentation
* fix: dependency hell
* feat: have the daemon support multiple manager atSigns
* chore: show the correct params in the config file
* docs(automated): Update docs from Gitbook
* feat: updated faq.md
* docs(automated): Update docs from Gitbook
* feat: create slim version of sshnpd docker container that connects to hosts
  sshd
* feat: npt (NoPorts Tunnel) - noports but without ssh
* build: update socket_connector dependency to published version 2.1.0
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs: Update README.md logo
* docs: Update README.md logo
* fix: Correct handling of mixed-case device names
* fix: testing feedback fixes implemented
* fix: 786 no ports desktop enhancements
* ci: ensure that dependencies are being properly kept up to date
* docs(automated): Update docs from Gitbook
* fix: No port desktop 1.0.0+4
* docs(automated): Update docs from Gitbook
* test: e2e tests iteration 2
* feat: npt: use different session keys for each socket pair
* ci: universal.sh tagged version build output
* feat: universal versioned installer
* test: fix flaking e2e test (DRAFT)
* feat: Updated bundle file to mention comma separated list of atsigns …
* @sachins-geekyants made their first contribution in https://github.com/atsign-
  foundation/noports/pull/698
* @jenmonroe made their first contribution in https://github.com/atsign-
  foundation/noports/pull/810

## v5.1.0-rc.6

* chore: added msix config
* chore: Release v5.0.2
* fix: profiles are refreshed when first sync after onboarding is completed
* fix: bool fields remains the value the user selected
* docs(automated): Update docs from Gitbook
* 776 onboarding widget too large for the minimum desktop size
* Sshnp gui with composition
* docs(automated): Update docs from Gitbook
* chore: improve installer config documentation
* fix: dependency hell
* feat: have the daemon support multiple manager atSigns
* chore: show the correct params in the config file
* docs(automated): Update docs from Gitbook
* feat: updated faq.md
* docs(automated): Update docs from Gitbook
* feat: create slim version of sshnpd docker container that connects to hosts
  sshd
* feat: npt (NoPorts Tunnel) - noports but without ssh
* build: update socket_connector dependency to published version 2.1.0
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs: Update README.md logo
* docs: Update README.md logo
* fix: Correct handling of mixed-case device names
* fix: testing feedback fixes implemented
* fix: 786 no ports desktop enhancements
* ci: ensure that dependencies are being properly kept up to date
* docs(automated): Update docs from Gitbook
* fix: No port desktop 1.0.0+4
* docs(automated): Update docs from Gitbook
* test: e2e tests iteration 2
* feat: npt: use different session keys for each socket pair
* ci: universal.sh tagged version build output
* feat: universal versioned installer
* test: fix flaking e2e test (DRAFT)
* feat: Updated bundle file to mention comma separated list of atsigns …
* @sachins-geekyants made their first contribution in https://github.com/atsign-
  foundation/noports/pull/698
* @jenmonroe made their first contribution in https://github.com/atsign-
  foundation/noports/pull/810

## v5.1.0-rc.5

* chore: added msix config
* chore: Release v5.0.2
* fix: profiles are refreshed when first sync after onboarding is completed
* fix: bool fields remains the value the user selected
* docs(automated): Update docs from Gitbook
* 776 onboarding widget too large for the minimum desktop size
* Sshnp gui with composition
* docs(automated): Update docs from Gitbook
* chore: improve installer config documentation
* fix: dependency hell
* feat: have the daemon support multiple manager atSigns
* chore: show the correct params in the config file
* docs(automated): Update docs from Gitbook
* feat: updated faq.md
* docs(automated): Update docs from Gitbook
* feat: create slim version of sshnpd docker container that connects to hosts
  sshd
* feat: npt (NoPorts Tunnel) - noports but without ssh
* build: update socket_connector dependency to published version 2.1.0
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs(automated): Update docs from Gitbook
* docs: Update README.md logo
* docs: Update README.md logo
* fix: Correct handling of mixed-case device names
* fix: testing feedback fixes implemented
* fix: 786 no ports desktop enhancements
* ci: ensure that dependencies are being properly kept up to date
* docs(automated): Update docs from Gitbook
* fix: No port desktop 1.0.0+4
* docs(automated): Update docs from Gitbook
* test: e2e tests iteration 2
* feat: npt: use different session keys for each socket pair
* ci: universal.sh tagged version build output
* @sachins-geekyants made their first contribution in https://github.com/atsign-
  foundation/noports/pull/698
* @jenmonroe made their first contribution in https://github.com/atsign-
  foundation/noports/pull/810

## v5.0.2

* docs(automated): Update docs from Gitbook
* fix: Handle problems caused by the tmux function in install.sh masking the
  tmux binary itself
* chore: Updated dependencies and fixed analyzer issues
* fix: remove sudoer assumption in install.sh; fix bugs in remove / rename part
  of install_single_binary
* 758 provide more useful messages in the UI when a session is being created
* docs(automated): Update docs from Gitbook
* ci: apple silicon builds + codesigning + notarization

## v5.0.1

* build: add srv.exe to windows tarball
* fix: ephemeral key management plus a few other fixes

## v5.0.0

* test: Added unit and widget test to SSHNP_GUI
* chore: socket-authenticator-option merge renames
* fix: artifact upload action
* feat: SSHNP Desktop App
* chore: qol install.sh
* fix: terminal session and private key issues
* fix: adjust src not dest for new root script
* chore: update app for release on test flight
* refactor(BREAKING CHANGE): Rename sshrv to srv
* feat(BREAKING CHANGE): add -x flag
* fix: x flag
* ci: allow local multi build
* feat: rv authentication and extra e2ee
* feat: add usageLineLength so terminal resizes usage correctly
* feat: v5 args tweaking
* fix: empty session and tunnel username are treated as null.
* fix: settings screen shows a grey box
* docs(automated): Update Gitbook docs
* docs(automated): Update docs from Gitbook
* feat: update pure dart variant for new features 1) rvd auth 2) encrypt rvd
  traffic
* ci: Restrict token permissions in gitbook workflow
* fix: profile form updated to two column layout
* feat: provide a way to listen to progress and logger messages
* fix: placeholder navigation destination and empty terminal nav destination
* fix: reset stdin linemode on exit
* fix: terminal can be closed if session is hung
* fix: windows initial ssh connection timeout code
* feat: make it possible to run multiple concurrent sshnp CLI processes
* chore: breaking arg changes to cli client
* fix: Allow windows bug (windows signal not monitored and delete of storage not
  possible)
* Corrected order of STDIO changes to keep WIndows 10 happy
* @atsignbot made their first contribution in https://github.com/atsign-
  foundation/noports/pull/729

## v4.0.5

* chore: Release v4.0.4
* ci: Initial version of build-publish workflow for python-sshnpd
* fix: Ensure dist files are placed for upload
* fix: Ensure dist files are placed for upload
* feat: sshnpd: add --storage-path option
* fix: sshnpd/rvd installer tweaks
* docs: Delete duplicated files by Gitbook
* chore: rename the repo to "noports"
* chore: organize packages
* fix: properly bind ephemeral port to localPort variable for unsigned …

## v4.0.4

* fix: check ssh public keys correctly
* fix: added correct checks to ssh public key checks

## v4.0.3

* fix: sometimes check if error is SshnpError before treating it like one
* fix: dart client authentication
* chore: Release v4.0.2
* fix: change list-devices back to flag type

## v4.0.2

* chore: remove latest from deprecation message in legacy install scripts
* feat: add new package-windows script
* chore: Release v4.0.0
* fix: don't dump stack trace when printing usage

## v4.0.1

* fix: sshnp no longer dumps it's stack trace when printing the usage
  information.

## v4.0.0

* `-U`, `--tunnel-user-name` - The user you are trying to connect as isn't
  always the same as the user running sshnpd, this option allows you to manually
  specify that username.
* `-P`, `--local-sshd-port` - The port that the local sshd is listening on
  (defaults to 22)
* `--remote-sshd-port` - The port that the remote sshd is listening on (defaults
  to 22)
* `--idle-timeout` - The timeout duration (in seconds) to wait before closing
  the initial tunnel session due to inactivity, this time can be adjusted to
  accomodate network latency (defaults to 15 seconds).
* `--legacy-daemon` - Connect to a v3 client using the legacy connection scheme.
* refactor: installers
* feat: implement direct ssh
* chore: Docker chores
* chore: Repo maintenance
* fix: sshnpd installer merge bug
* docs: move UnderTheHood.md to the root /docs
* fix: exit on any container != 0
* fix: add -s and -u to the e2e test installer sshnpd command
* fix: e2e tests
* feat: Add sshnp option for local sshd to run on alternative port than 22
* fix: small bug in params
* feat: Add support for GUI sshnp client
* chore: add new params to sshnp-config-template.env
* fix: remove old device info if a device is restarted with -u off
* feat: More Installer requirements checks
* chore: disable unreliable checks in sshnpd installer
* fix: sshnp -o flag should not prepend -o to the output option
* fix: sshnp result
* feat: SSHNPD Python
* deps: sshnoports sdk python configuration
* ci: E2e test improvements
* ci: Split e2e tests
* fix: allow ints as options in sshnp_params.dart
* fix: build_dart_binaries in install_sshnp
* chore: make empty string the default for the ssh public key instead of 'false'
* chore: various changes to get the gui app working
* fix: Fixed runtime error if running sshnp with invalid arguments (e.g. no
  arguments)
* ci: Verify tags before building
* docs: python sshnpd
* feat: Merge GUI MVP into trunk
* feat: SSHNP Params Controller
* refactor: fix volume paths
* docs: How installer works + Gitbook setup
* fix: integer parsing
* feat(gui): checkin 2023-09-07 changes
* ci: alternate local sshd port (-P) end-to-end test
* chore: Dependabot for sshnp_gui and Python SDK
* fix: send ssh public key
* fix: gui namespace
* feat: better thread management
* docs: ci docs
* Fix Overflow errors
* ci: allow dockerhub image name to be selected for promotion
* feat: sshnp pure dart for direct ssh
* fix: Dockerfile(s) location for Dependabot
* ci: dont run alternate port test on forks
* fix: Locations for pub and Docker were mixed up
* ci: improve sshnpd health check
* ci: alternate_port_test improvements and remove testing for v3.2.0
* fix: sshnpd: remove ephemeral public key from authorized_keys after 15 seconds
* ci: prod rvd tests
* ci: alternate_port_test, sshrvd healthcheck, prod_tests
* fix: manual tool volumes
* ci: prod tests fail-fast
* feat: sshnp gui core MVP
* fix: bug in thread cleanup for python sshnpd
* chore: tidying poetry and workflow stuff
* ci: retry prod test 3 times
* ci: fix false positives in end-to-end tests
* test: update sshnp_test unit tests with update expect values
* refactor: add noports_core package
* feat: Release v4.0.0 rc.6
* refactor: noports core
* refactor: Remove file system bindings
* feat: Release v4.0.0 rc.7
* fix: Make sshnpd.py executable
* ci: Restrict token permissions
* fix: Uptake notify ephemeral changes
* chore: upgrade dependencies for at_onboarding_cli 1.4.0
* refactor: SSHNPParams unit tests preparation
* feat: client side Windows support
* test: Mock tests for SshnpCore
* refactor: wrap all dart:io calls
* test: Unit tests for Sshrvd Channel
* chore(draft): Release v4.0.0 rc.8
* feat: Add OpenSSF best practices badge and osv-scanner
* test: Ssh Key managment
* feat: add tunnelUsername parameter
* test: SshnpdChannel
* feat: python sshnpd direct ssh
* ci: Make go modules for osv-scanner cacheable
* test: sshnpd_channel subclasses
* chore: move ssh-client & legacy-daemon from core to cli only
* docs: Update README.md logo
* feat: refactor so that sshnpdpy can be packed with poetry build
* ci: no snooping rvd build + windows build configuration
* feat: pure dart interactive ssh -> gkc
* feat: New bundles to replace templates in releases
* feat: Add support for pure dart interactive shell
* @Xlin123 made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/259
* @sitaram-kalluri made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/546

## v4.0.0-rc.8

* feat: Release v4.0.0 rc.7
* fix: Make sshnpd.py executable
* ci: Restrict token permissions
* fix: Uptake notify ephemeral changes
* chore: upgrade dependencies for at_onboarding_cli 1.4.0
* refactor: SSHNPParams unit tests preparation
* feat: client side Windows support
* test: Mock tests for SshnpCore
* refactor: wrap all dart:io calls
* @sitaram-kalluri made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/546

## v4.0.0-rc.7

* feat: Release v4.0.0 rc.6
* refactor: noports core
* refactor: Remove file system bindings

## v4.0.0-rc.6

* Maintenance and dependency updates.

## v3.4.2

* Maintenance and dependency updates.

## v3.4.1

* Maintenance and dependency updates.

## v3.4.0

* Config files : `--config-file <file>` allows you to specify a file which can
  contain preconfigured information.
* The template for a config file is available [here](https://github.com/atsign-
  foundation/sshnoports/blob/trunk/packages/sshnoports/templates/config/sshnp-
  config-template.env).
* List devices : `--list-devices` allows you to list out devices and their
  versions, your sshnpd devices must be updated to v3.4.0 and have the -u flag
  set.
* The custom binary installed by the client installer now allows you to pass all
  arguments available on the main sshnp binary.
* The sshnpd installer now allows you to easily rename your devices
* feat: implemented #202
* refactor: make sshnp more modular
* fix: fixed typo which reintroduced a bug in SSHNP.getSshrvCommand
* fix: fix `Unable to find ssh public key file : false` if -s option is not
  provided
* feat: Updated docker file, removed errors and put in place error checking
* feat: use `USER` env var in `Dockerfile`
* fix: sshnp exit if atSign DNE, sshnpd wait for atSign to exist
* fix: Installer improvements and bug fixes
* fix: sshnpd updater patches
* docs: minor change in readme
* fix: remove sysctl
* fix: pass all options on sshnp@device to sshnp binary
* fix: grep bug
* refactor: make sshnpd more modular
* refactor: packages dir
* feat: Create autobug.yaml
* fix: sshnp exit 1 on error
* chore: use same utils for everything
* feat: config files
* fix: Add a better validator for device name to install_sshnpd
* ci: test/end2end_tests
* test: e2e test housekeeping
* test: more e2e test coverage - backwards compatibility
* test: local-local-local rvd test
* refactor: Refactoring Round 2
* chore: Better error messages
* fix: multibuild (+ reduced build duration)
* feat: allow the selection of a release version with installer
* ci: fix dockerhub_sshnpd
* ci: catch compilation errors
* fix: dependency upgrades + cleanup error messages in sshnp
* feat: notarization script
* ci: dockerhub
* ci: wait time without sync 2 -> 4
* ci: Matrix e2e tests
* fix: LateInitializationError sshrvdPort
* ci: fixed "without sync" tests
* docs: add noports.com to root README
* feat: make sshnpd execute ssh command via Process.start
* chore: Updated to Socket_Connector Package
* chore: handle errors for SSHNP Params when it reads config files
* fix: Correcting typo/bug in sshnp
* fix: do pub get instead of pub upgrade
* feat: use runZonedGuarded in program mains
* refactor: manual tool documentation & QOL
* feat: cease using internet_connection_checker
* refactor: sshnpd container - move test.txt as a volume
* feat: ping/heartbeat (list devices)
* feat: rootDomain option in ArgParser
* fix: install npd
* ci: extend wait duration for <=3.2.0 npd
* fix: Update launch.json
* feat: add config file reader for sshnp
* ci: copy license into releases
* docs: Added a 'how it all works' page
* docs: Update UnderTheHood.md
* feat: device renaming for sshnpd via installer
* chore: use comma for list delimiter in sshnp config
* docs:  Added detailed sequence diagram for the control plane interactions
* format: Update output formatting of sshnp --list-devices
* ci: limit max-parallel to 8
* docs: fix some typos in 'under the hood' doc
* feat: Add workflows to do SAST and dependency review
* ci: Increase wait times
* refactor: refactor sshnpd_impl.dart for future feature velocity
* fix: Fix behaviour for various flags
* feat: Update sshnpd-service-template and improve renaming / modification
* docs: updated UnderTheHood.md to accurately reflect 4.0.0.rc-2
* ci: e2e tests for the installer
* chore: set version to 3.4.0
* fix: use `-f` instead of `-o ForkAfterAuthentication=yes`
* fix: sshnpd headless template ARGS behaviour
* @purnimavenkatasubbu made their first contribution in
  https://github.com/atsign-foundation/sshnoports/pull/208
* @HamdaanAliQuatil made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/233

## v4.0.0-rc.2

* Maintenance and dependency updates.

## v4.0.0-rc.1

* feat: implemented #202
* refactor: make sshnp more modular
* fix: fixed typo which reintroduced a bug in SSHNP.getSshrvCommand
* fix: fix `Unable to find ssh public key file : false` if -s option is not
  provided
* feat: Updated docker file, removed errors and put in place error checking
* feat: use `USER` env var in `Dockerfile`
* fix: sshnp exit if atSign DNE, sshnpd wait for atSign to exist
* fix: Installer improvements and bug fixes
* fix: sshnpd updater patches
* docs: minor change in readme
* fix: remove sysctl
* fix: pass all options on sshnp@device to sshnp binary
* fix: grep bug
* refactor: make sshnpd more modular
* refactor: packages dir
* feat: Create autobug.yaml
* fix: sshnp exit 1 on error
* chore: use same utils for everything
* feat: config files
* fix: Add a better validator for device name to install_sshnpd
* ci: test/end2end_tests
* test: e2e test housekeeping
* test: more e2e test coverage - backwards compatibility
* test: local-local-local rvd test
* refactor: Refactoring Round 2
* chore: Better error messages
* fix: multibuild (+ reduced build duration)
* feat: allow the selection of a release version with installer
* ci: fix dockerhub_sshnpd
* ci: catch compilation errors
* fix: dependency upgrades + cleanup error messages in sshnp
* feat: notarization script
* ci: dockerhub
* ci: wait time without sync 2 -> 4
* ci: Matrix e2e tests
* fix: LateInitializationError sshrvdPort
* ci: fixed "without sync" tests
* docs: add noports.com to root README
* feat: make sshnpd execute ssh command via Process.start
* chore: Updated to Socket_Connector Package
* chore: handle errors for SSHNP Params when it reads config files
* fix: Correcting typo/bug in sshnp
* fix: do pub get instead of pub upgrade
* feat: use runZonedGuarded in program mains
* refactor: manual tool documentation & QOL
* feat: cease using internet_connection_checker
* refactor: sshnpd container - move test.txt as a volume
* feat: ping/heartbeat (list devices)
* feat: rootDomain option in ArgParser
* fix: install npd
* ci: extend wait duration for <=3.2.0 npd
* fix: Update launch.json
* feat: add config file reader for sshnp
* ci: copy license into releases
* docs: Added a 'how it all works' page
* docs: Update UnderTheHood.md
* feat: device renaming for sshnpd via installer
* chore: use comma for list delimiter in sshnp config
* docs:  Added detailed sequence diagram for the control plane interactions
* format: Update output formatting of sshnp --list-devices
* ci: limit max-parallel to 8
* docs: fix some typos in 'under the hood' doc
* feat: Add workflows to do SAST and dependency review
* ci: Increase wait times
* refactor: refactor sshnpd_impl.dart for future feature velocity
* fix: Fix behaviour for various flags
* @purnimavenkatasubbu made their first contribution in
  https://github.com/atsign-foundation/sshnoports/pull/208
* @HamdaanAliQuatil made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/233

## v3.3.0

* V3.3.0 Speeds up the sshnp client by removing the need for sync at startup,
  connection to hosts as a result are typically made in around 7 seconds.
* RiscV binaries should still be considered in beta as they depend on Dart for
  RiscV which is itself in beta
* fix: add armv7l for rpi to the ARCH list
* fix: download updater from trunk so we can do less releases
* feat: remove sync wait; fix: upgrade dependencies to take up some bug fixes
* build: update version to 3.3.0 in version.dart to match pubspec.yaml

## v3.2.0

* v3.2.0 Fixes issues related to the PATH allowing it to be run from any
  directory.
* v3.2.0 Reorganizes existing and adds new templates to the `templates/`
  directory in the release archives.
* v3.2.0 Includes an installer for Atsign's noports hosted sshrv, which you can
  purchase a license for at [noports.com](https://noports.com)
* Renamed MacOSX releases to follow [Atsign's standard naming
  conventions](https://github.com/atsign-
  foundation/operations/blob/trunk/decisions/2023-03-dart-naming-convention-for-
  releases.md)
* RiscV binaries should still be considered in beta as they depend on Dart for
  RiscV which is itself in beta

## v3.1.2

* v3.1.2 Synchronizes atSign data before starting daemons and command line
  tools. This prevents issues found in the v3.1.0 and v3.1.1 pre-release
  versions.
* v3.1.2 has small updates and corrections from v3.1.0/v3.1.1 to installation
  scripts and the README.md
* v3.1.2 includes the concept of rendezvous points using sshrv and sshrvd. Using
  sshrvd you can place rendezvous services in the right place in you network for
  the lowest latency and fastest experience. Just but specifying the atSign of
  the sshrvd both sshnpd (directly) and sshnp (via sshrv) meet at the rendezvous
  point. This negates the need for ngrok and complex TCP NAT/Firewall rules at
  the client/sshnp point. Making things crazy simple to use!
* v3.1.2 also now defaults to the use of ECC keys (ED25519) inline with Apple,
  but if you hosts still want RSA ssh keys that's fine you will have to use the
  --rsa option on sshnp.
* v3.1.2 can be used with v3.0.0 versions of sshnpd but all features will not be
  available until you upgrade fully.
* RiscV binaries should still be considered in beta as they depend on Dart for
  RiscV which is itself in beta
* MacOSX binaries. Signed then notarized by Apple (Apple only likes zip)

## v3.1.1

* feat: Updated a few errors with scripts files and updated instructions
* fix:make scripts executable
* fix:typo in script

## v3.1.0

* fix: Set provenance to false for Docker builds
* feat: Updated ReadMe so the atsign.com website is more obvious so fol…
* feat: automate binaries
* feat: Add notification to workflow
* feat: v3.1.0 Includes rendezvous point atSign service migration to ECC ssh
  keys and more

## v3.0.0

* Maintenance and dependency updates.

## v2.0.2

* fix: Updated version number to 2.0.2

## v2.0.1

* Maintenance and dependency updates.

## v2.0.0

* fix: typo in README.md in the directory location of atKeys
* feat: Migrated to release to initiate Docker image build
* feat: Ack notification of sshnpd daemon back to sshnp client

## v1.1.4

* Maintenance and dependency updates.

## v1.1.3

* Maintenance and dependency updates.

## v1.1.2

* Maintenance and dependency updates.

## v1.1.0

* Example command lines to use packaged filenames
* Decrypt notification
* @cconstab made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/9

## v1.0.3

* Docs fixes
* @cpswan made their first contribution in https://github.com/atsign-
  foundation/sshnoports/pull/5

## v1.0.2

* Maintenance and dependency updates.

## v1.0.0

* Maintenance and dependency updates.

## v0.0.3

* Maintenance and dependency updates.

## v0.0.2

* Maintenance and dependency updates.

## v0.0.1

* Maintenance and dependency updates.
