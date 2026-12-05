# 7.0.0

- **BREAKING CHANGE**: srvd with an enrollment learns that enrollment's grants
  in `init()`, which throws when it cannot learn them or when they do not
  include `sshrvd:rw`
- **BREAKING CHANGE**: a daemon with an enrollment learns that enrollment's
  grants in `init()`, which throws when it cannot learn them
- **BREAKING CHANGE**: `RelaySelector.selectBestRelay` with an enrollment
  learns that enrollment's grants first, and throws when it cannot
- feat: the daemon's start log line names the session locks it takes
- fix: the daemon warns in each session when its atServer refuses it a session
  lock that its enrollment's grants cover
- fix: `SshnpdParams.fromArgs` given an option it does not know throws an
  `ArgumentError` naming that option
- feat: srvd takes each side's relay auth mode from what the client told it,
  never from how long a socket stays silent, so a legacy client or daemon
  whose first bytes arrive late is no longer refused
- feat: a session request can name both sides' relay auth modes in
  `relayAuthModes`
- fix: srvd refuses at once, before allocating ports, a request whose
  `relayAuthModes` is malformed or that names ESCR for a side with no
  `relayAuthAesKey`
- fix: `RelayAuthVerifierESCR`, `RelayAuthVerifierLegacy` and
  `RelayAuthVerifierAuto` fail `verifySocketAuth` at once, and destroy the
  socket, when it closes or errors before authenticating
- **BREAKING CHANGE**: `SrvdParams` no longer takes `relayAuthDetectWindowMs`
- **BREAKING CHANGE**: against this srvd, a v5.18.0 to v5.18.2 client given
  `--relay-auth-mode escr` fails at connect when its daemon authenticates to
  the relay but cannot do ESCR
- **BREAKING CHANGE**: against this srvd, a v5.18.0 to v5.18.2 client's default
  session with a daemon that can do ESCR fails if its auth_modes notification
  does not reach srvd in time
- feat: npt, sshnp and NoPorts Desktop name both sides' relay auth modes in
  `relayAuthModes`, so against this srvd `--relay-auth-mode escr` with a
  daemon that can't do ESCR uses ESCR on the client's side and legacy on the
  daemon's, and a session no longer waits on the `auth_modes` notification
- feat: the client records each daemon device's ping answer on its own
  atServer for 30 days; with no record, it waits for the daemon's ping before
  asking srvd for ports
- feat: an attempt whose daemon's relay auth support has changed since it was
  last seen fails before the daemon is sent its session request, saying what
  changed and whether the client's record of the daemon was updated, and the
  next attempt uses the new answer
- fix: `SshnpdChannel.featureCheck` fails at once with an `SshnpError` naming
  the daemon and device when the heartbeat answering its ping is not a JSON
  object
- **BREAKING CHANGE**: removed `SshnpdChannel.cachedPingResponse`,
  `SshnpdChannel.locallyCachedPingResponseKey` and
  `SrvdChannel.cachedDaemonPublicSigningKeyUri`
- feat: `SrvdParams.telemetryCollectorAtsign` (`--telemetry-collector-atsign`)
  sends srvd's session telemetry to a collector Atsign
- feat: `SrvdParams.reportedSigningKeyCheckSecs`
  (`--reported-signing-key-check-secs`, 3 by default): srvd ends a session it
  reports within 10 seconds of the enrollment one of its sides signed with
  being revoked, with at most 8 of those lookups at once to one Atsign, and
  each Atsign's re-checks get a fair share of them however many sessions
  other Atsigns have
- feat: srvd closes a session's sockets at once when it ends the session
  because the enrollment one of its sides signed with was revoked
- feat: `Srvd.stop` closes every session's connections and returns within
  `Srvd.stopBound`, 12 seconds
- fix: srvd refuses a session request whose session id is not a UUID
- fix: srvd refuses a session request whose device-side Atsign is not a valid
  Atsign, and tells a client why it refused a malformed request, so the client
  fails at once instead of waiting out its timeout
- fix: `Npt.done` now completes when startup fails, instead of never
  completing. `run` and `runInline` close the session on their way out when
  they throw, so callers may always await `done` without having to call
  `close` themselves first. A caller that awaited `done` after a failed
  startup previously waited forever. See #2789.
- fix: `Npt.close` cancels the notification subscriptions its daemon and relay
  channels opened, which previously stayed attached to the `AtClient` for the
  life of the process. A client that retried a session repeatedly accumulated
  one set of listeners per attempt.
- fix: an npt session whose daemon feature check, or relay signing key
  publish, failed before the relay answered no longer raises an unhandled
  error, which killed the npt binary.
- fix: a `runInline` still starting when `Npt.close` is called closes its
  tunnel and throws.
- fix: `Npt.close` cancels both its daemon and relay channels' subscriptions
  even when cancelling one of them fails, and logs such a failure rather than
  throwing it.
- fix: an sshnp session whose daemon feature check fails no longer raises an
  unhandled error.
- fix: `LocalSshKeyUtil.authorizePublicKey` creates `~/.ssh/authorized_keys`,
  readable only by its owner, when it is missing, so sshnpd no longer fails
  direct ssh sessions with `PathNotFoundException` on a device without one
- feat: `LocalSshKeyUtil.addPublicKey` adds a parsed `AuthorizedPublicKey` to
  `authorized_keys` as one line starting `from="127.0.0.1,::1"`, and creates
  the file when it is missing
- feat: `AuthorizedPublicKey`, exported from `sshnp_foundation.dart`, parses
  an ssh public key sent as `<type> <key data>[ <comment>]`
- **BREAKING CHANGE** build: depends on the at_client 4.0.0 set: at_client
  4.0.0, at_client_cli 1.0.0 in place of at_onboarding_cli and
  at_cli_commons, at_auth 4.0.0, at_lookup 4.0.0 and at_utils 4.0.0, so the
  at_client types in noports_core's API are at_client 4's
- build: requires socket_connector 2.7.0, so a tunnel connection closes once
  data has waited two minutes for one of its ends to read it, and a closing
  connection ends within 30 seconds even when an end has stopped reading
- **BREAKING CHANGE** refactor: `ActivateFlows.activate` requires a
  `storage`
- feat: npp logs manager RPC rule changes and refused senders to the event
  logging Atsign
- fix: npp saves a manager RPC delete, so the rule isn't loaded again on the
  next start
- fix: npp checks a manager RPC put before saving it, so a rejected put saves
  nothing
- fix: npp makes one manager RPC change at a time, so two puts can't share an
  id
- feat: `NppOperationHooks` has pre-delete hooks, `NppCache` has `checkPut*`,
  and `npp.dart` exports npp's rule loaders and hooks
- fix: npp assigns every new rule a random id
- fix: deleting an npp client, client group or service also deletes the client
  group members and service ACLs naming it, and the answer lists them
- fix: npp answers a daemon delete with an error while a service names the
  daemon, saying how many do
- fix: npp answers a put naming a rule it doesn't hold with an error, and
  saves nothing
- fix: npp's warning for a stored rule it doesn't load says where the rule is
  stored and how to remove it
- fix: a manager RPC delete also removes a stored rule npp didn't load because
  it names a rule that isn't stored
- fix: a manager RPC delete naming an id npp doesn't hold is answered with an
  error naming it
- fix: npp answers a manager RPC delete whose value doesn't name its rule's id
  as a string, or a put or delete whose value isn't a JSON object, with an
  error saying what it must hold
- fix: tightened how npp loads its stored rules
- fix: tightened how npp_atserver loads its policy groups
- fix: the sshnpd doctor's daemon check counts only a process running `sshnpd`
  or `atsc sshnpd` without `--doctor`, never itself
- fix: the sshnpd doctor warns that a running service's process may be
  restarting or hidden, instead of reporting it stopped
- fix: `sshnpd --doctor` reports a check it cannot complete as a warning
  naming the error, and runs the remaining checks
- **BREAKING CHANGE**: srv is found beside the running program only when that
  program is atsc (`atsc.exe` on Windows, in any case); a program named sshnp,
  sshnpd or npt no longer finds `srv` or `sshrv` beside it
- feat: `heartbeatDeviceName`, exported from `npa.dart`, gives the device a
  daemon heartbeat's key names
- fix: np_admin names a heartbeat's device only from its key, never from its
  payload, and names none when the key does not name a valid device

# 6.16.0

- build: depends on the at_client_sdk release candidates: at_client
  3.15.0-rc6, at_auth 4.0.0-rc5, at_lookup 3.7.0-rc3, at_cli_commons
  3.1.2-rc3 and at_onboarding_cli 2.0.0-rc6, plus at_commons 5.21.0 and
  at_utils 3.4.2
- build: requires socket_connector 2.6.1, so `Srvd.stop()` and `Npt.close()`
  also end the connections already open through their tunnels
- **BREAKING CHANGE** refactor: `signAndWrapAndJsonEncode` is async,
  `SshnpParams.sessionKP` is an `RsaKeyPair`, and `Activate` takes an
  `ActivateFlows` rather than an `AtOnboardingService`
- **BREAKING CHANGE** feat: `SrvdParams` requires `relayAuthDetectWindowMs`
  and `signingKeyCheckSecs`, and `ClientParams` implementations must add
  `relayAuthModeExplicit`
- **BREAKING CHANGE** feat: `SshnpdParams` requires `clientKeyCheckSecs`
  and `requireEnrollmentSignature`, `SshnpdOption` has two new values, and
  `Sshnpd` implementations must add `clientKeyCheckInterval` and
  `requireEnrollmentSignature`
- **BREAKING CHANGE** feat: `Sshnpd.stop()` and `Srvd.stop()` shut down
  what `init()` and `run()` started, so implementations must add `stop()`
- **BREAKING CHANGE** feat: `RelayAuthenticatorESCR` requires `signingAlgo`
- **BREAKING CHANGE** fix: `NPARequestHandler` implementations must add
  `hasRulesFor`
- **BREAKING CHANGE** feat: `NPA` implementations must add `sendEvent` and
  `flushEvents`
- feat: ESCR relay authentication works for an enrollment that holds signing
  keys of its own or authenticates with ML-DSA-65, which srvd now verifies
  as well as RSA-2048
- feat: srvd checks every 5 minutes (by default) whether either side's
  enrollment has been revoked, superseded, deleted or expired, and ends the
  session if so, for each side that authenticated with ESCR
- feat: srvd looks up signing keys straight from each key's atServer over
  HTTPS, so one slow or unresponsive atServer no longer holds up other
  sessions. srvd now connects out to atServers itself, and asks its own
  atServer instead when it can't reach one that way (or it predates HTTP
  GET, c3.6.0), except when re-checking a key
- feat: sshnp and npt sign each session request with the client's
  enrollment key, and sshnpd ends a signed session once that enrollment is
  revoked, superseded, deleted or expired, checking every 10 seconds by
  default. New sshnpd `--client-key-check-secs` (0 turns the check off) and
  `--require-enrollment-signature` (refuse requests that aren't signed)
  options. A session that outlives a restart of sshnpd is no longer checked.
  sshnpd looks the key up straight from the client's atServer over HTTPS,
  so it needs outbound access to that atServer for the check
- feat: srvd works out each side's relay-auth mode (ESCR or legacy) for
  itself, so the client and the daemon can each use the strongest one they
  support. New `srvd --relay-auth-detect-window-ms` option (default 500).
- feat: `relayAuthMode` now defaults to ESCR, used wherever the relay and the
  daemon support it. Against an older relay both sides stay on legacy, so
  daemons that predate ESCR keep working. An explicit `--relay-auth-mode escr`
  forces ESCR wherever it can, and is refused up front when it can't (an
  older relay with a daemon that predates ESCR). The full matrix is in
  `docs/reference/relay-auth-modes.md`.
- feat: `escrSigningKeyPair`, the key and algorithm ESCR relay auth signs
  with, and `loadEnvelopeSigningKey`, which reads the envelope signing key up
  front
- refactor: `verifyEnvelopeSignature` accepts only rsa2048 signatures from
  2048-bit keys, which is what every NoPorts release sends, and so do the
  relay verifiers when they verify RSA
- refactor: moved off at_chops's deprecated compatibility API. Nothing
  changes on the wire, and released versions can still exchange session
  keys with this one
- fix: the two-port relay path issues a fresh ESCR challenge for every
  connection, so a captured response can't be replayed onto a later
  connection in the same session.
- fix: sshnpd refuses a session request whose session id isn't a UUID, and
  `SshnpSessionRequest` and `NptSessionRequest` throw an `ArgumentError` for
  one. New `isValidSessionId` makes the same check
- fix: `LocalSshKeyUtil.deauthorizePublicKey` no longer removes other
  `authorized_keys` lines that happen to contain the session id
- fix: srvd accepts an ESCR-authenticated socket only when it is signed by
  the atSign of the side it claims
- fix: `srvd --manager` accepts session requests only from the manager
  itself
- fix: a long-running srvd no longer keeps a receive port open for every
  session it has relayed
- fix: srvd refuses a port 443 session request it can't serve (payload
  mode, or a side that won't authenticate) as soon as it arrives
- fix: sshnpd no longer leaves a session's ephemeral key in
  `authorized_keys`, or drops a new session's key, when sessions start and
  end at the same moment
- fix: `Npt.close()` closes the tunnel an inline npt opened, which used to
  keep accepting connections and then threw a `StateError` when it ended
- fix: sshnpd authorizes a direct ssh session's ephemeral key under the
  `homeDirectory` it was given, rather than always under `$HOME`
- fix: `npp_atserver` keeps running when a notification can't be read
- test: more test coverage for policy service
- fix: npt and sshnp act on the first response from the relay they asked,
  and ignore later responses and any from another atSign
- fix: sshnpd discards malformed policy configs
- fix: regex consistency
- fix: srvd takes a session's event logging config only from the session's
  daemon
- fix: sshnp and npt act on the daemon's first response and ignore any later
  ones
- fix: `--list-devices` credits each heartbeat to the daemon that sent it,
  and skips malformed ones
- feat: npevents adds the sending atSign to each event it prints
- fix: sessions work when the client, daemon and relay share an atSign
- test: the in-process harness runs every role as one atSign
- fix: policy services answer only daemons that have rules, and each only
  about itself
- fix: `--list-devices` lists a daemon on the client's own atSign
- feat: npp logs rulesLoaded, heartbeat and stopped events to the event
  logging Atsign

# 6.15.0

- feat: srv/srvd now carry tunnel traffic through at_chops's OpenSSL-backed
  AES-CTR cipher via FFI, using hardware acceleration (AES-NI on x86,
  ARMv8 Crypto Extensions on arm64) when libcrypto is available, falling
  back to the pure-Dart cipher otherwise

# 6.14.2

- fix: `WrappedSSHSocket.close()`/`destroy()` now tears down the
  `StreamController` feeding its AES-CTR encrypter, instead of only closing
  the underlying socket. The FFI-backed cipher only disposes on that
  controller's `onDone`/`onCancel`/`onError`, so the native
  `EVP_CIPHER_CTX` previously leaked until GC on a teardown that went
  through `close()`/`destroy()` rather than `sink.close()`.
- fix: srvd's daemon-multi control-channel path now disposes its AES-CTR
  cipher on connection close too, instead of leaking an `EVP_CIPHER_CTX`
  and its native buffers per connection

# 6.14.1

- fix: the relay auth stream wrappers (the srv-side relay authenticator and
  both srvd-side relay auth verifiers) now forward pause/resume from their
  `StreamController` to the socket subscription, so backpressure applied by
  the consumer of the wrapped stream reaches the socket and closes the TCP
  window instead of buffering without bound in the wrapper
- build: socket_connector bumped to ^2.6.0, which bounds in-process relay
  buffering with flush-gated backpressure (4 MiB high-water mark per
  direction), enables TCP keep-alive on relayed sockets, and fixes a race in
  2.5.0 where the backpressure flush could collide with a write and close a
  relay side mid-stream, or stall one direction for good

# 6.14.0

- fix: share event logging config once as cached key instead of on every
  heartbeat
- fix: daemon policy config logs downgraded from SHOUT to INFO to stop
  flooding Windows Event Viewer

# 6.13.0

- feat: added `binaryName` and `formatCliHelp` to utils, for generating
  help2man-friendly `--help` output (#2650)
- feat: added a `--version` flag to `NPAParams.parser`

# 6.12.2

- fix: close stdin in srv process, fixes fd leak

# 6.12.1

- fix: `RelaySelector.selectBestRelay` no longer hangs or throws when the
  daemon never responds to a `relay_latency_request` (e.g. pre-5.15.0
  daemons, which don't implement it). It now falls back to client-only
  latency selection after `deviceLatencyTimeout` (default 20s, down from an
  unbounded 60s+ wait). See #2752.

# 6.12.0

- feat: npp policy next iteration

# 6.11.0

- feat: remove persistent caching of public keys

# 6.10.4

- build(deps): take up at_client 3.10.0

# 6.10.3

- fix: In the RelayAuthVerifiers, catch in the same place all the exceptions
  which can be thrown during parsing and processing

# 6.10.2

- fix: Require authenticated connection when sshnpd is sending its periodic
  "am I alive" heartbeat. This forces issuing of a `from:` request, which in
  turn means that a connection via a proxy service is made successfully.
  Also, reduce frequency of this heartbeat from every 15 seconds to every 90
  seconds.

# 6.10.1

fix: remove late from `AtEventConfig? elc` in NPAImpl

# 6.10.0

- feat: enable redundancy support for Policy Services
- fix: ENABLE_SNOOP build environment variable was not being passed correctly in srvd

# 6.9.0

- feat: add support for config file to sshnpd
- feat: add support for password-protected atKeys to sshnp, npt, sshnpd, srvd
- fix: normalize atSign before constructing defaultAtKeysFilePath

# 6.8.1

- build(deps): at_client -> 3.8.0, at_cli_commons -> 3.0.0

# 6.8.0

- feat: Enable npt clients to choose which local IP address to bind to,
  supporting both ipv4 and ipv6, and defaulting to `localhost` on ipv4/ipv6
  as per the host's preference

# 6.7.0

- build(deps): Remove dependency on fork of args package. Output alias info
  explicitly via the option's or flag's help text.

# 6.6.1
- fix: better srvd exception handling

# 6.6.0
- feat: twin keys for control socket and data sockets
- fix: enable daemons and policy service to use the same atSign

# 6.5.0
- feat: New ESCR (Encrypted Signed Challenge-Response) relay socket
  authentication
- feat: Ability to have relay sessions where both sides are connecting to
  port 443
- feat: Ability to send heartbeats over the npt control socket to let network
  intermediaries know that it is active.
# 6.4.0
- feat: have srvd use ephemeral local storage for its AtClient by default
- feat: have srvd listen for PublicKeyChanged events
# 6.3.0
- feat: enable multiple instances of relays for load balancing and resilience
# 6.2.1
- fix: multiple enhancements for stability of `npt` under heavy concurrent load
# 6.2.0
- feat: allow hyphens in device name
# 6.1.1
- build[deps]: upgrade: \
  at_client to 3.2.2 | at_onboarding_cli to 1.6.4 | at_utils to 3.0.19 | at_commons to 5.0.0
# 6.1.0
- feat: npt: added 'keep-alive' flag, and an adjustable session timeout (#1110)
- fix: sshnpd: ensure required directories exist (#1139)
- feat: all: set a 1-minute ttln (notification time-to-live) (#1095)
- feat: sshnp: No double ssh when sockets are encrypted (#1090)
- feat: sshnpd: make daemon storage location map to its device name (#1080)
- feat: sshnpd: add more type validation for session requests (#1063)
- fix: sshnp: various arg parsing issues (#1047)
- feat: sshnpd: add '--sshpublickey-permissions' option (#1004)
- fix: sshnpd,sshnp,npt: better error message if srv binary can't be
  located (#988)

# 6.0.7
- feat: include allowed services in device ping
- chore: deprecate -h and --host in favor of -r and --srvd
- feat: allow --list-devices to work without requiring -t or -r

# 6.0.6
- feat: SrvImplDart: supply a logger to SocketConnector so that the Srv can
  control what happens with any log messages that SocketConnector emits

# 6.0.5
- fix: Strict validation of device name as alphanumeric snake case
- feat: Increase device name max length from 15 to 36

# 6.0.4
- build: upgrade at_chops dependency to ^2.0.0

# 6.0.3
- chore: downgrade at_commons dependency from ^4.0.1 to ^4.0.0
- chore: downgrade at_client dependency from ^3.0.75 to ^3.0.73
- chore: downgrade at_chops dependency from ^2.0.0 to ^1.0.7

# 6.0.2
- chore: Uptake at_commons ^4.0.1 (was ^3.0.56)
- fix: lint errors related to the new version of at_commons
- chore: make SrvImpl throw an SshnpError instead of an Exception

# 6.0.1
- fix: ensure that directories for key creation exist before trying to create them
- fix: ensure that temporary keys are deleted after use
- ci: add srv.exe to the release on Windows

# 6.0.0
- Added ability to authenticate to the socket rendezvous, and made this the
  default behaviour.
- Added ability to end-to-end encrypt all traffic via the socket rendezvous (
  SR), and made this the default behaviour. This provides a good general defense
  against compromise by man-in-the-middle attacks if the two ends are
  communicating via the SR. The encryption is implemented by exchanging a
  symmetric key via an ephemeral encryption keypair generated by the client
  for every session.
- Added ability to "ping" a daemon for info about it, including which
  features the daemon supports.
- By default, sshnp now immediately drops into a prompt for clients that don't
  support sshnp.canRunShell(). `-x` flag allows the ssh command to be output
  instead of executing ssh immediately.
- Renamed everything sshrvd and sshrv to srvd and srv respectively

# 5.0.4

- refactor: move the `findLocalPortIfRequired` function to `EphemeralPortBinder`, a mixin on `SshnpCore`
- fix: call `callFindLocalPortIfRequired` during the initialization of the unsigned sshnp client

# 5.0.3
- feat: Add `--storage-path` option to sshnpd to allow users to specify where
  it keeps any locally stored data

# 5.0.2

- fix: Add more supported ssh public key types to the send ssh public key filters for sshnpd.

# 5.0.1

- fix: Add more supported ssh public key types to the send ssh public key filters for sshnp.

# 5.0.0

- **BREAKING CHANGE** fix: changed `list-devices` arg from String option to boolean flag.

# 4.0.1

- fix(Pure Dart SSH client): send a keep alive to the server to prevent SSHAuthAbortError

# 4.0.0

- Initial release
