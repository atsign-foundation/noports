## 1.2.4

- fix: when sshnpd refuses its arguments it prints the error and
  `Run sshnpd --help for usage.` to stderr, not the usage text; a
  `--root-domain` with no host, a host over 253 characters or a bad port is
  refused at startup
- fix: sshnpd refuses an integer option with an empty value or a value over
  2147483647, and a yes/no option given a value with `=` (`--verbose=true`); a
  command line with one of these no longer starts
- build(deps): bump atsdk to at_c v0.4.7: whether a connection's hooks can
  run is re-evaluated at every hook site, so a hook that disables or
  replaces its connection's hooks mid-call — as sshnpd's pre-write hooks do —
  no longer leaves the rest of that call using the freed hooks (at_c#758);
  also a corrected parenthesis in atkey to_string's shared_by check, no
  behaviour change (at_c#756)

## 1.2.3

- fix: sshnpd no longer uses a whole core, deaf to Ctrl-C, after its worker
  connection to the atServer is reset. The atsdk tried a write that had
  failed for good again and again without end; the write now fails, and the
  daemon reconnects (at_c#750)
- fix: sshnpd's monitor stays connected once it has been reconnected. From
  at_c v0.4.5 a monitor that got no notification within its first read
  timeout was closed again, so after one reconnect the daemon reconnected
  round after round, backing off to 30 seconds, and heard requests for only
  about 3 seconds in each round (at_c#751)

## 1.2.2

- fix: sshnpd accepts session requests from NoPorts v6 clients. It can't
  verify their ML-DSA-65 enrollment signature, so it treats the request as it
  does one with no enrollment signature: the session opens, and isn't ended
  when the client's enrollment is revoked. With
  `--require-enrollment-signature` it refuses them
- build(deps): bump atsdk to at_c v0.4.5: a line from the atServer is capped
  at 10,240,000 bytes (settable at build time) instead of being read until
  memory runs out; a read that fails part-way through a line closes its
  connection, so later commands don't read stale replies; an atKeys file
  with a null field is read, not crashed on (at_c#745, at_c#747)
- fix: a policy check whose monitor connection closes mid-wait denies at
  once. It used to keep reading the closed connection, an error logged every
  time round, until its wait ran out; at_c v0.4.5 closes the monitor after
  any failed read, which made that spin easier to reach

## 1.2.1

- fix: sshnpd stopped answering requests, until restarted, once a reconnect
  of its worker connection had failed: the atsdk took the reconnect hook off
  and, when the attempt had timed out part-way through authenticating, left
  the connection open, so every later command read the reply to the one
  before it. Fixed by at_c v0.4.3 (at_c#737, #3122)
- feat: `-S` / `--sshpublickey-permissions`, as in the Dart sshnpd
- fix: sshnpd builds the `authorized_keys` line for a client's ssh public key
  itself, and starts on a device with no `~/.ssh/authorized_keys`, creating
  it when it first adds a key
- build(deps): bump atsdk to at_c v0.4.4 to get Mbed-TLS 3.6.8

## 1.2.0

- fix: sshnpd backs off 1, 2, 4, 8, 16 then 30 s between monitor reconnect
  attempts, counting one whose connection the atServer drops at once as
  well as one it refuses, rather than retrying every second through an
  outage; the main loop keeps reaping session children and answering the
  policy service through the pause (#3082)
- fix: refuse a session request whose session id isn't a UUID, as the Dart
  daemon does
- fix: refuse a session request from a requester whose public key isn't
  RSA-2048, as the Dart daemon does
- fix: republish the public signing key when it holds a key other than
  the daemon's, as the Dart daemon does
- feat: end a session once its client's enrollment is revoked, superseded,
  deleted or expires (checked every `--client-key-check-secs`, default 10),
  and refuse a request whose enrollment signature doesn't verify, as the
  Dart daemon does; `--require-enrollment-signature` also refuses unsigned
  requests. Requests signed with ML-DSA are refused for now
- feat: the daemon connects out to clients' own atServers over HTTPS to
  check their signing keys, and links libcurl to do it
- fix: stop an srv that hasn't reached the relay within 15 seconds, rather
  than leaving it running
- fix: reuse a client's policy decision for 15 seconds, as the Dart daemon
  does; `--policy-cache-size` sets how many clients' decisions are kept
  (default 8, at most 64, 0 to check every request)
- fix: ignore a client's requests for 2 seconds after a policy check whose
  decision isn't kept
- fix: deny a request the policy service hasn't answered within 30 seconds
  of asking, however often it acknowledges
- fix: keep the monitor connection when a notification can't be decrypted
- fix: log a notification's key, not its content, at debug
- build(deps): bump atsdk to at_c v0.4.2, so a connect that fails part-way
  releases its TLS socket and fd instead of leaking them on every retry
  (at_c#735, #3082)
- build(deps): Bump libcurl to 8.23.0

## 1.1.1

- fix: srv segfault on connection teardown (pthread_join clobbered tid)
- fix: C daemon filters device atSign out of the manager atSign list
- fix: handle the case where the only manager atSign is the device atSign
- fix: sshnpd + srv code review findings (24 fixes: bounds checks, leak
  fixes, error-path hardening, log hygiene)
- build(deps): bump atsdk to at_c v0.4.1 for the atauth/onboarding
  code-review fixes (at_c#715)
- build: musl test toolchain moved into a dependabot-tracked Dockerfile

## 1.1.0

- fix: validate --root-domain port with strtol instead of atoi
- fix: don't log an error when the public signing key doesn't exist yet 
- fix: bring the monitor filters to exact Dart daemon parity
- fix: anchor the device name in the devices.policy monitor filter alternative
- fix: filter the policy-mode monitor server side like the Dart daemon
- fix: don't treat policy service traffic as session requests
- feat: support 'proxy:' root domains in csshnpd
- feat: tell clients why a session request was denied (Dart daemon parity)
- feat: policy service (--policy-manager) support in csshnpd
- feat: ESCR relay authentication in csshnpd and c srv (supportsRamEscr)
- feat: adjustableTimeout support in csshnpd
- fix: log a summary after sharing username keys with manager atSigns
- fix: sshnpd C daemon manager list handling and exact -m authorization
- fix: stop leaking buffer and socket fd when a side thread is cancelled
- feat: Add twinned session key (twinKeys) support to C sshnpd and srv

## 1.0.20

- fix: only manager Atsigns can establish sshnp connections with csshnpd
- fix: ssh public key validation in csshnpd
- fix: trailing comma parsing
- fix: is_manager_atsign NULL checks
- feat: normalize manager atSign format
- chore: warn when a permit open is denied
- chore: move is_manager_atsign authorization check earlier in daemon
- test: unit test gaps for csshnpd

## 1.0.19

- build(deps): Bump at_c to use MbedTLS 3.6.7

## 1.0.18

- build(deps): Bump at_c to use MbedTLS 3.6.6

## 1.0.17

- build(deps): Bump at_c to use MbedTLS 3.6.5

## 1.0.16

- build(deps): Bump at_c to use cJSON 1.7.19

## 1.0.15

- feat: Add SBOM using Conan lock file

## 1.0.14

- build(deps): Bump at_c to use MbedTLS 3.6.4

## 1.0.13

- feat: csshnpd root-domain implementation

## 1.0.12

- fix: convert device name to lower case to comply with Dart
- build(deps): Bump at_c to support cjson patch

## 1.0.11

- build(deps): Bump to at_c 0.4.3 to get mbedtls 3.6.3.1

## 1.0.10

- fix: CMake search paths for cross compile

## 1.0.9

- feat: add support for linking against shared third party dependencies

## 1.0.8

- fix: version number in version.h

## 1.0.7

- fix: switch statement fallthrough warning

## 1.0.6

- fix: more build warnings for openwrt upstream

## 1.0.5

- chore: stricter compile options to match openwrt upstream
- fix: build warnings for openwrt upstream

## 1.0.4

- chore: change source packaging format
  - If you are using 1.0.3 from GitHub releases (non-source code),
    then there is no need to upgrade

## 1.0.3

- fix: uptake segfault bug fix in atsdk

## 1.0.2

- chore: uptake atsdk changes

## 1.0.1

- fix: remove the background thread used to update device_info (now synchronous)

## 1.0.0

- fix: memory leaks on the main daemon process

## 0.4.1

- feat: add Dart compliant at_activate binary in place of existing ones

## 0.4.0

- breaking: reimplement at_activate to conform to dart interface
  - only onboard supported with this new interface

## 0.3.4

- ci: Use TARGETARCH so armv7 builds on arm64 runner

## 0.3.3

- ci: Move armv7 build back to amd64 runner

## 0.3.2

- chore: Fix version numbers

## 0.3.1

- chore: explicitly link cjson
- ci: Use arm64 runners for arm builds

## 0.3.0

- feat: Add at_activate

## 0.2.6

- fix: stabilize monitor connection
  - automatic failover / reconnect after ~40 seconds of down time

## 0.2.5

- fix: uptake some fixes in monitor

## 0.2.4

- fix: Disabled clang-tidy missing-includes, as it malformed header includes
- fix: Restore the malformed headers

## 0.2.3

- Update to atSDK v0.3.1 with type fixes

## 0.2.2

- Fix 32bit support for device_info

## 0.2.1

- Bump at_c to v0.3.0 to have more explicit int types

## 0.2.0

- Beta release of C sshnpd

## 0.1.0

- Initial alpha version of C sshnpd

