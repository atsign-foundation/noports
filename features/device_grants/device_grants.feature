Feature: Device grants named for the device
  Every grant a new device enrollment needs starts with the device's name and
  ends with ".sshnp". Existing wide enrollments keep working unchanged.

  "pump" and "valve" are device names on one device Atsign @d; @c is a
  caller, @p a policy Atsign, @r a relay and @e an events Atsign. "Narrow" is
  an enrollment holding only grants that start "<device>."; "wide" holds
  "sshnp".

  Threats:
  - Impersonation and forgery: a narrow enrollment holds no grant that
    covers another device's keys, so no sibling can act for a device whose
    siblings on its Atsign are all narrow (scenarios 2, 3, 5, 15, 18). The
    primary enrollment and any wide enrollment on the Atsign still reach
    every device's keys: they already hold more.
  - Replay: nothing new. Auth checks keep AtRpc's request ids and request
    lock, which the new answering half keys by asker, namespace and id; the
    relay takes the first logging message per session, as today.
  - Denial of service: scenarios 9, 12, 13, 16, 17.
  - Races: scenarios 8, 11, 12, 21.

  # Enrolment

  Scenario: 1 A device enrolment asks only for the device's own grants
    Given the device name "pump"
    When "noports activate" enrols it as a device
    Then the enrollment request asks for exactly "pump.sshnp:rw",
      "pump.devices.policy.sshnp:rw" and "pump.sessions.relays.sshnp:rw"

  @impersonation
  Scenario: 2 issue-keys refuses an enrollment asking for more than the device's grants
    Given a pending enrollment for device "pump" asking for "sshnp:rw"
    When "noports issue-keys" runs for "pump"
    Then it does not approve it, and names the grant it did not offer

  @forgery @impersonation
  Scenario: 3 Enrolment refuses a device name that is a key label or holds a dot
    Given the device name "relays", "policy", "__e" or "a.b"
    When "noports activate" enrols it as a device
    Then it refuses, naming the rule the name breaks
    And a daemon already enrolled under such a name keeps running as today

  # The switch

  Scenario: 4 A wide daemon on the new release sends today's key shapes
    Given a daemon for "pump" enrolled with "sshnp:rw,sshrvd:rw"
    And a policy service with event logging
    When it handles a session
    Then its auth check, report, session mutex, events and relay logging
      use today's key shapes

  @impersonation
  Scenario: 5 A narrow device cannot answer for another device
    Given "pump" enrolled narrow and "valve" on the same Atsign
    When pump's enrollment notifies "heartbeat.valve.sshnp" to "@c"
    Then the atServer refuses it
    And pump's daemon is never handed "npt_request.valve.sshnp"

  Scenario: 6 A narrow daemon with no policy service needs only its first grant
    Given "pump" enrolled narrow and run with managers only
    When a manager starts a session
    Then the session runs, and every key the daemon sends ends ".pump.sshnp"

  Scenario: 7 A narrow daemon sends the device-named shapes
    Given "pump" enrolled narrow, with a policy service and event logging
    When it handles a session through relay "@r"
    Then it sends "report.pump.devices.policy.sshnp",
      takes "<sid>.session_mutexes.pump.sshnp",
      asks under "request.<id>.auth_checks.__rpcs.pump.sshnp",
      sends events as "<rand>.events.logging.pump.sshnp"
      and sends "logging.<sid>.pump.sessions.relays.sshnp" to "@r"

  @race
  Scenario: 8 A daemon that cannot read its own grants keeps today's shapes
    Given a daemon whose enrollment record cannot be read at start
    When it starts
    Then it sends today's key shapes and warns once
    And it retries each policy cycle and switches when the read succeeds

  @dos
  Scenario: 9 A daemon whose grants do not cover its keys refuses to start
    Given a daemon for "pump" whose grants cover neither "pump" keys nor today's
    When it starts
    Then it logs the grant it needs, and exits

  Scenario: 10 A daemon logs whether it runs wide or narrow
    Given any daemon
    When it has read its grants at start
    Then it logs "wide" or "narrow" and the grants it holds

  # Session mutex

  @race
  Scenario: 11 Replicas on the new release, one wide and one narrow, handle a session once
    Given two daemons for "pump" on the new release, one wide and one narrow
    When one session request arrives
    Then exactly one of them handles it

  @race @dos
  Scenario: 12 A narrow daemon never handles a session without its lock
    Given a narrow daemon whose session-mutex write is refused as unauthorised
    When a session request arrives
    Then it declines the request and logs why

  # Dispatch guard

  @dos
  Scenario: 13 A daemon sends no auth check for a message that is not a request
    Given a Dart or C daemon for "pump" with a policy service
    When a notification arrives whose type is not a single label,
      such as "ack.<id>.auth_checks.__rpcs.pump.sshnp" or junk from any sender
    Then it sends no auth check for it

  # Policy service

  Scenario: 14 The policy service answers both shapes
    Given a policy service on the new release
    When "pump" asks under "__rpcs.pump.sshnp" and a wide daemon asks under "__rpcs.sshnp"
    Then each is answered under the namespace it asked in

  @impersonation
  Scenario: 15 The policy service refuses a device-named check for another device
    Given a policy service on the new release
    When a request under "__rpcs.pump.sshnp" names the device "valve"
    Then it refuses the request, and logs the refusal

  @dos
  Scenario: 16 A narrow daemon behind an older policy service says why callers are refused
    Given a policy service before the new release
    When a narrow daemon asks an auth check
    Then it refuses non-manager callers after its timeout
    And logs that no answer came under "pump.sshnp"

  @dos
  Scenario: 17 The policy service shares an events config per device, up to a cap
    Given a policy service with event logging
    When "report.pump.devices.policy.sshnp" asks for an event logging config
    Then it shares "config.events.logging.pump.sshnp" with "@d"
    And it shares at most 1,000 device names per Atsign, per run of the policy service
    And the shared "config.events.logging.sshnp" stays as today

  # Relay

  @impersonation
  Scenario: 18 The relay takes a session's logging config only from the session's daemon
    Given a relay holding "sshrvd:rw" and "relays.sshnp:rw"
    And a session created by a caller in "sshrvd"
    And the caller's port request named the device "pump"
    When the session's daemon Atsign sends "logging.<sid>.pump.sessions.relays.sshnp"
    Then the relay attaches it to that session
    And the same message from any other Atsign, or naming any other device, is ignored

  Scenario: 19 A relay lists the namespaces it serves
    Given a relay holding "sshrvd:rw" and "relays.sshnp:rw"
    When a caller's discover asks for "namespaces"
    Then it answers "sshrvd" and "relays.sshnp"
    And a relay holding only "sshrvd:rw" answers "sshrvd" and ignores "relays.sshnp"

  Scenario: 20 A caller choosing its relay uses relays.sshnp only with one that lists it
    Given a caller on the new release that chooses among relays
    And its own grants write its relay keys in "relays.sshnp"
    When it requests ports from the relay it chose, which lists "relays.sshnp"
    Then the request, the reply and the auth modes use "relays.sshnp"
    And with a chosen relay that does not list it, a relay named alone, or grants that do not write it, they use "sshrvd"

  @race
  Scenario: 21 Old and new relay instances on one Atsign handle a request once
    Given an old and a new relay instance on one Atsign
    When a caller that cannot take multiple acks requests ports in "sshrvd"
    Then exactly one instance handles it

  # Events

  Scenario: 22 The events receiver records both topics
    Given an events receiver on the new release
    When events arrive as "<rand>.events.logging.sshnp" and "<rand>.events.logging.pump.sshnp"
    Then it records both, the second with the device "pump"
