# 7.0.0

- **BREAKING CHANGE**: every program built on noports_core uses post-quantum
  encryption and authentication by default
- **BREAKING CHANGE**: a client built on this version cannot yet reach a C or
  Arduino daemon; use a NoPorts v5 client for those
- **BREAKING CHANGE**: the daemon no longer answers the reverse ssh requests
  that `sshnp --legacy-daemon` sent, up to v5.0.x
- **BREAKING CHANGE**: with an enrollment, `Sshnpd.init()` and `Srvd.init()`
  throw when they cannot learn its grants
- **BREAKING CHANGE**: `relayAuthMode` defaults to ESCR
- **BREAKING CHANGE**: srv is found beside the running program only when that
  program is atsc
- **BREAKING CHANGE**: `SshnpdParams`, `SrvdParams` and `NPAParams` have new
  required parameters, `postQuantum` among them, and `Sshnpd`, `Srvd` and
  `NPA` have new members, `stop()` among them
- **BREAKING CHANGE**: `authorizerAtsign` is `policyAtsign`, `loggingAtsign`
  is `eventLoggingAtsign`, and `daemonAtsigns` is removed
- **BREAKING CHANGE**: removed `getLocallyCachedPK` (use `getRemotePK`) and
  the cached ping and signing key members of `SshnpdChannel` and
  `SrvdChannel`
- **BREAKING CHANGE**: removed `Srvd.wellFormedRequest`
- **BREAKING CHANGE** build: at_client 4.3.1 and at_client_cli 1.1, so the
  at_client types in noports_core's API are at_client 4's
- feat: `PostQuantumOptions` says whether a program works with programs that
  have not been upgraded, and which post-quantum key types it uses
- feat: new libraries `commands.dart` (activate, issue-keys and at_activate),
  `npp.dart` (the npp policy service) and `events.dart`
- feat: `RelaySelector` chooses the fastest relay for a session, and
  `SshnpdDoctor` checks a device's sshnpd set-up
- feat: sshnp and npt sign each session request with the client's enrollment
  key, and the daemon and srvd end a session once that enrollment is revoked
- feat: srvd applies ESCR relay authentication to each side separately
- feat: `SrvdParams.telemetryCollectorAtsign` sends srvd's session telemetry
  to a collector Atsign
- fix: srvd and the daemon refuse a session id that is not a UUID
- fix: `Npt.done` completes when startup fails, and `Npt.close` closes an
  inline tunnel
- fix: the daemon decides a policy ask as soon as its answer arrives, and
  when it cannot send the ask it refuses the request, naming the cause
- fix: srvd logs one warning, saying why, for a notification that is not one
  of its requests, where it used to log an error and a stack trace
- feat: a tunnel relays the answer a server sends after its client has
  finished sending: the Dart client, relay and daemon keep a half-closed
  connection open for up to 2 minutes with nothing relayed, and
  `SrvdParams.halfCloseTimeoutSecs` sets the relay's wait, 0 to 120 seconds
- build: socket_connector 2.8.0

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
