Feature: A device's enrollment covers only its own keys
  A new device enrollment asks for access only to namespaces that start with
  the device's name and a dot, and end with ".sshnp", so it cannot read or
  write another device's keys. Devices enrolled the old way, with access to
  all of "sshnp", keep working unchanged.

  Every key name ends in a namespace, such as "sshnp" or "relays.sshnp", and
  an enrollment lists the namespaces it may read and write (":rw" is both).
  "The new release" is the first release with these changes; "today's" key
  names are the ones every release before it uses.

  In these scenarios "pump" and "valve" are two devices on one device Atsign,
  @d; @c is a client and @r a relay. A "narrow" enrollment has access only to
  namespaces that start with its device's name and a dot, such as
  "pump.sshnp"; a "wide" one has access to all of "sshnp".

  Threats:
  - Impersonation and forgery: a narrow enrollment cannot read or write
    another device's keys, so no device can act for another device whose
    siblings on its Atsign are all enrolled narrow (scenarios 2, 3, 5, 15,
    18, 25, 26). The Atsign's primary keys and any wide enrollment can still
    reach every device's keys, as they can today. A client could change the
    list of relay namespaces it passes to the daemon (scenario 22), but the
    client already decides which relay it uses.
  - Replay: nothing new. Policy checks keep their request ids and request
    lock, now kept apart by who asked, the namespace and the id; the relay
    takes only the first logging config for a session, as today.
  - Denial of service: scenarios 9, 12, 13, 16, 17, 25, 26.
  - Races: scenarios 8, 11, 12, 21. A relay lists only "sshrvd" until it has
    read its own enrollment, so for a session asked for in that window a
    narrow daemon is told "sshrvd" alone (scenario 23).

  # Enrolling a device

  Scenario: 1 A device's enrollment asks only for its own namespaces
    Given the device name "pump"
    When "noports activate" enrols it as a device
    Then the enrollment asks for exactly "pump.sshnp:rw",
      "pump.devices.policy.sshnp:rw" and "pump.sessions.relays.sshnp:rw"

  @impersonation
  Scenario: 2 issue-keys refuses an enrollment that asks for more than its device's namespaces
    Given a pending enrollment for device "pump" that asks for "sshnp:rw"
    When "noports issue-keys" runs for "pump"
    Then it does not approve it, and names the namespace and access it did
      not offer

  @forgery @impersonation
  Scenario: 3 Enrolling refuses a device name that is also a key label, or has a dot in it
    Given the device name "relays", "policy", "__e" or "a.b"
    When "noports activate" enrols it as a device
    Then it refuses, naming the rule the name breaks
    And a daemon already enrolled under such a name keeps running as today

  # Which key names a daemon uses

  Scenario: 4 A wide daemon on the new release uses today's key names
    Given a daemon for "pump" enrolled with "sshnp:rw,sshrvd:rw"
    And a policy service with event logging
    When it handles a session
    Then its policy check, its report to the policy service, its session
      lock, its events and its logging config for the relay all use today's
      key names

  @impersonation
  Scenario: 5 A narrow device cannot answer for another device
    Given "pump" enrolled narrow, and "valve" on the same Atsign
    When pump's enrollment sends "heartbeat.valve.sshnp" to "@c"
    Then the atServer refuses it
    And pump's daemon is never given "npt_request.valve.sshnp"

  Scenario: 6 A narrow daemon with no policy service needs only its first namespace
    Given "pump" enrolled narrow, and run with managers but no policy service
    When a manager starts a session
    Then the session runs, and every key the daemon sends ends ".pump.sshnp"

  Scenario: 7 A narrow daemon uses key names that carry its device's name
    Given "pump" enrolled narrow, with a policy service and event logging
    When it handles a session through relay "@r"
    Then it reports as "report.pump.devices.policy.sshnp",
      locks the session with "<sid>.session_mutexes.pump.sshnp",
      asks its policy check as "request.<id>.auth_checks.__rpcs.pump.sshnp",
      sends events as "<rand>.events.logging.pump.sshnp"
      and sends its logging config to "@r" as
      "logging.<sid>.pump.sessions.relays.sshnp"

  @race
  Scenario: 8 A daemon that cannot read its own enrollment keeps today's key names
    Given a daemon whose enrollment cannot be read when it starts
    When it starts
    Then it uses today's key names, and warns once
    And it tries again each time it reports to its policy service, and
      switches once the read succeeds

  @dos
  Scenario: 9 A daemon whose enrollment does not cover its keys refuses to start
    Given a daemon for "pump" whose enrollment covers neither the "pump" key
      names nor today's
    When it starts
    Then it logs the namespace and access it needs, and exits

  Scenario: 10 A daemon logs whether it runs wide or narrow
    Given any daemon
    When it has read its enrollment at start
    Then it logs "wide" or "narrow", and the namespaces and access its
      enrollment holds

  # Session lock

  @race
  Scenario: 11 Two daemons for one device, one wide and one narrow, handle a session once
    Given two daemons for "pump" on the new release, one wide and one narrow
    When one session request arrives
    Then exactly one of them handles it

  @race @dos
  Scenario: 12 A narrow daemon never handles a session without holding its lock
    Given a narrow daemon whose session lock is refused as unauthorised
    When a session request arrives
    Then it declines the request, and logs why

  # Messages that are not requests

  @dos
  Scenario: 13 A daemon sends no policy check for a message that is not a request
    Given a Dart or C daemon for "pump" with a policy service
    When a notification arrives whose type is not a single label (one word,
      with no dots), such as "ack.<id>.auth_checks.__rpcs.pump.sshnp", or is
      junk from anyone
    Then it sends no policy check for it

  # Policy service

  Scenario: 14 The policy service answers checks under both key names
    Given a policy service on the new release
    When "pump" asks under "__rpcs.pump.sshnp" and a wide daemon asks under
      "__rpcs.sshnp"
    Then each gets its answer under the namespace it asked in

  @impersonation
  Scenario: 15 The policy service refuses a check under one device's name about another device
    Given a policy service on the new release
    When a check asked under "__rpcs.pump.sshnp" names the device "valve"
    Then it refuses the check, and logs that it did

  @dos
  Scenario: 16 A narrow daemon behind an older policy service says why clients are refused
    Given a policy service on a release before this one
    When a narrow daemon asks it a policy check
    Then the daemon refuses every client but its managers once its wait runs
      out
    And logs that no answer came under "pump.sshnp"

  @dos
  Scenario: 17 The policy service shares an events config for each device, up to a limit
    Given a policy service with event logging
    When "report.pump.devices.policy.sshnp" asks for an event logging config
    Then it shares "config.events.logging.pump.sshnp" with "@d"
    And it shares at most 1,000 device names per Atsign, per run of the
      policy service
    And the shared "config.events.logging.sshnp" stays as today

  # Relay

  @impersonation
  Scenario: 18 The relay takes a session's logging config only from that session's daemon
    Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw"
    And a session a client asked for in "sshrvd", whose port request named
      the device "pump"
    When the session's daemon Atsign sends
      "logging.<sid>.pump.sessions.relays.sshnp"
    Then the relay attaches it to that session
    And it ignores the same message from any other Atsign, or naming any
      other device

  Scenario: 19 A relay's discovery answer lists the namespaces it serves
    Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw"
    When a client's discovery request asks for "namespaces"
    Then it answers "sshrvd" and "relays.sshnp"
    And a relay enrolled with only "sshrvd:rw" answers "sshrvd", and ignores
      messages in "relays.sshnp"

  Scenario: 20 A client choosing among several relays uses relays.sshnp only when the chosen relay lists it
    Given a client on the new release choosing among several relays
    And its own enrollment can send and receive its relay messages in
      "relays.sshnp"
    When it asks the relay it chose for ports, and that relay lists
      "relays.sshnp"
    Then the request, the reply and the relay authentication modes all use
      "relays.sshnp"
    And they use "sshrvd" when the chosen relay does not list it, when the
      user names one relay, or when its enrollment cannot send and receive
      there

  @race
  Scenario: 21 Old and new relay instances on one Atsign handle a request once
    Given an old and a new relay instance on one Atsign
    When a client that can only take one reply asks for ports in "sshrvd"
    Then exactly one instance handles it

  Scenario: 22 A relay's port answer lists the namespaces it serves
    Given a relay enrolled with "sshrvd:rw" and "relays.sshnp:rw"
    When a client asks it for ports, in either namespace
    Then its answer lists "sshrvd" and "relays.sshnp"
    And the client passes that list on to the daemon in its session request
    And from a relay whose answer lists none, as on older releases, the
      client passes "sshrvd" alone

  Scenario: 23 A narrow daemon whose relay does not serve relays.sshnp says so
    Given "pump" enrolled narrow
    When a session request says its relay "@r" does not serve "relays.sshnp"
    Then it sends no logging config to "@r", and logs a warning naming "@r"
      and the session
    And when the request has no list, it sends
      "logging.<sid>.pump.sessions.relays.sshnp" as scenario 7 says

  # Events

  Scenario: 24 The events receiver records events under both key names
    Given an events receiver on the new release
    When events arrive as "<rand>.events.logging.sshnp" and
      "<rand>.events.logging.pump.sshnp"
    Then it records both, the second with the device "pump"

  # Heartbeat readers

  @forgery @dos
  Scenario: 25 np_admin names a heartbeat's device from its key
    Given np_admin's policy service
    When a heartbeat from "@d" arrives as "report.pump.devices.policy.sshnp"
      or as "Pump.devices.policy.sshnp", whatever device its payload names
    Then its daemon event names the device "pump"
    And when the payload names another device, it logs a warning naming
      both, once for that Atsign and device, for an Atsign it has rules for
      and up to 1,000 Atsign and device pairs, then logs once that it has
      stopped

  @forgery @dos
  Scenario: 26 NoPorts Desktop names a heartbeat's device from its key
    Given NoPorts Desktop watching its policy logs
    When a heartbeat from "@d" arrives as "report.pump.devices.policy.sshnp"
      or as "Pump.devices.policy.sshnp", whatever device its payload names
    Then its log entry names the device "pump"
    And when the payload names another device, it logs that, naming both,
      once for that Atsign and device, up to 1,000 Atsign and device pairs,
      then logs once that it has stopped
