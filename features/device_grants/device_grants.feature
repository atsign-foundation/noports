Feature: A device's enrollment covers only its own keys
  A new device enrollment asks for access only to namespaces that start with
  the device's name and a dot, and end with ".sshnp", so it cannot read or
  write another device's keys. Devices enrolled the old way, with access to
  all of "sshnp", keep working, and from the new release their daemons use
  the same key names as a narrow device's, unless the device has a name
  that enrolling refuses (scenario 29).

  Every key name ends in a namespace, such as "sshnp" or "relays.sshnp", and
  an enrollment lists the namespaces it may read and write (":rw" is both).
  "The new release" is the first release with these changes; "today's" key
  names are the ones every release before it uses.

  In these scenarios "pump" and "valve" are two devices on one device Atsign,
  @d; @c is a client and @r a relay. A "narrow" enrollment has access only to
  namespaces that start with its device's name and a dot, such as
  "pump.sshnp"; a "wide" one has access to all of "sshnp".

  A daemon on the new release names its keys for its device whatever its
  enrollment holds, and never reads its own grants. The Dart daemon writes
  every key these scenarios name. The C daemon takes no session lock and
  sends no events or logging config; the Arduino daemon also sends no report
  to the policy service. A scenario about a key applies to the daemons that
  write it.

  Upgrade the policy service, the events receiver and the relays to the new
  release before any daemon. Older ones do not read the daemon's key names:
  behind an older policy service each policy check takes 5 seconds longer
  (scenario 16) and the daemon sends no events (scenario 32); an older
  events receiver records none of the daemon's events (scenario 27); an
  older relay logs no events for the daemon's sessions (scenario 23).
  Upgrade every daemon of a device before enrolling one of them narrow
  (Races). A client on the new release waits 25 seconds for a daemon's
  response (scenario 35); a client on an earlier release waits 15, which
  the 5 second delay fits inside.

  Threats:
  - Forgery and impersonation, who can write under a device's name: on @d,
    only an enrollment holding "pump.sshnp", one holding all of "sshnp", or
    the Atsign's primary keys can write a key ending ".pump.sshnp"; the
    atServer decides it from the writer's enrollment (scenarios 2, 5). A wide
    enrollment and the primary keys reach every device's keys today, so the
    new names give them nothing. No device can act for another device whose
    siblings on its Atsign are all enrolled narrow (scenarios 2, 3, 5, 15,
    18, 25, 26).
  - Forgery, who can answer a policy check: a daemon takes an answer only
    from its policy Atsign, which the atServer attests as the sender, and
    only for one of the check's two request ids (scenario 34). It cannot
    tell which enrollment on the policy Atsign sent it. So a device keyfile
    enrolled on the policy Atsign, which that Atsign's owner approved, can
    answer: one holding all of "sshnp" any check, as today, and one
    enrolled narrow as "pump" only the checks of devices named "pump". The
    rule for operators is that a service's Atsign hosts no devices and
    every device has its own name; nothing here enforces it.
  - Impersonation, a daemon made to act for another device: under
    "__rpcs.sshnp" the policy service takes the device from the request, not
    from the key, as today. Only a wide daemon can ask there, and a wide
    enrollment can already ask under any device's name; a narrow daemon's
    second ask is refused (scenario 33), so scenario 15 holds for every
    narrow device.
  - Impersonation, a replica on an older release: it holds all of "sshnp",
    so it can do what any wide enrollment can, and no more than today.
  - Impersonation, the names in scenario 29: they are the names enrolling
    refuses (scenario 3), because a narrow grant for one would cover other
    keys; "relays.sshnp", for one, is the namespace a relay's enrollment
    holds. A device with such a name can never be enrolled narrow, so its
    daemon keeps today's names and puts nothing under them.
  - Replay: each ask has its own new request id, and both stay live until
    the check ends. The first answer to either decides, and a later or
    repeated answer is ignored (scenario 34). A late answer to the first
    ask can decide after the second is sent; it comes from the same policy
    Atsign, which decides either way. An answer to an earlier check names an
    id the daemon has forgotten, as today. The relay takes only the first
    logging config for a session, as today. A replayed report makes the
    policy service share an events config again at most once every 12
    hours for each Atsign and device.
  - Denial of service: any Atsign can send a daemon a request and cause a
    policy check, as today. A device-named daemon's check that has no
    decision after 5 seconds sends one more ask, and never a third; every
    check gives up 15 seconds after its first ask, where today it gives up
    after 10 (scenario 33). In the C
    and Arduino daemons an acknowledgement no longer extends the wait; today
    it does, to 30 seconds at most. So a stranger's request to a daemon
    whose policy service is silent holds the C daemon, which handles
    nothing else while it waits, for 15 seconds and not 10, and holds the
    Arduino daemon's one pending check as long.
    What bounds repeats is as today: each of those two remembers an
    unanswered check as a refusal for 15 seconds, so one Atsign can hold it
    for 15 seconds in every 30; the Dart daemon shares one check among a
    client's requests, for 20 seconds from its first ask where today it is
    15. Nothing bounds how many different Atsigns ask, as today. A narrow
    daemon makes one refused lock write for each session, logged once
    (scenario 31), and one refused ask for each check that has no decision
    after 5 seconds. Scenarios 12, 13, 16, 17, 33. The policy service
    shares an events config only on a report from an Atsign it has rules
    for, again at most once every 12 hours for each Atsign and device, and
    for at most 1,000 devices per Atsign (scenario 17), so its writes are
    bounded by the Atsigns it has rules for, times their devices, times two
    a day.
  - Races: scenarios 11, 12, 21, 30, 31, 34. A narrow daemon and a replica
    on an older release share no lock, since the first cannot write today's
    and the second does not take the device's, so both may handle one
    session, and in that case the session fails, as it did between replicas
    before session locks; the device's operator runs both. A lock that
    cannot be taken for any other reason does not stop the daemon handling
    the session; where the atServer or the connection is down the response
    cannot be sent either, and the client gives up after 25 seconds. Each
    replica asks its own policy check before the lock, and a check's wait
    ends inside the lock's 30 seconds, so a slower replica still finds the
    lock held. The second ask races the answer to the first: whichever
    answer comes first decides, and both come from the policy Atsign. A
    report that comes while an events config share is under way finds that
    share's time already set, so one share serves both; a share that fails
    puts the earlier time back, so the next report tries again. An events
    config expires 24 hours after it is shared and is shared again after 12,
    which leaves room for the two atServers' clocks to differ (scenario 32).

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

  # Which key names a daemon uses

  Scenario: 4 A wide daemon on the new release names its keys for its device, and takes today's session lock too
    Given a daemon for "pump" on the new release, enrolled with
      "sshnp:rw,sshrvd:rw"
    And a policy service and an events receiver on the new release, with
      event logging
    When it handles a session through relay "@r"
    Then its policy check, its report to the policy service, its events and
      its logging config for "@r" use the key names scenario 7 lists
    And it takes the session lock "<sid>.session_mutexes.pump.sshnp", then
      "<sid>.session_mutexes.sshnp"

  @impersonation
  Scenario: 5 A narrow device cannot answer for another device
    Given "pump" enrolled narrow, and "valve" on the same Atsign
    When pump's enrollment sends "heartbeat.valve.sshnp" to "@c"
    Then the atServer refuses it
    And pump's daemon is never given "npt_request.valve.sshnp"

  Scenario: 6 A narrow daemon with no policy service needs only its first namespace
    Given "pump" enrolled narrow, and run with managers but no policy service
    When a manager starts a session
    Then the session runs, and every key the atServer accepts from the daemon,
      other than the Atsign Protocol's own shared and public keys, ends
      ".pump.sshnp"

  Scenario: 7 A narrow daemon uses key names that carry its device's name
    Given "pump" enrolled narrow, with a policy service and event logging
    When it handles a session through relay "@r"
    Then it reports as "report.pump.devices.policy.sshnp",
      locks the session with "<sid>.session_mutexes.pump.sshnp",
      asks its policy check as "request.<id>.auth_checks.__rpcs.pump.sshnp",
      sends events as "<rand>.events.logging.pump.sshnp"
      and sends its logging config to "@r" as
      "logging.<sid>.pump.sessions.relays.sshnp"

  @impersonation
  Scenario: 29 A daemon whose device name enrolling refuses keeps today's key names
    Given a daemon on the new release, enrolled with "sshnp:rw,sshrvd:rw",
      whose device name has a dot in it, starts with "__", or is one of
      "policy", "__rpcs", "logging", "relays", "session_mutexes",
      "profiles", "cached_pks", "policy_v2" and "heartbeat"
    And a policy service with event logging
    When a session request arrives that names the relay "@r"
    Then the daemon asks its policy check only as
      "request.<id>.auth_checks.__rpcs.sshnp",
      takes only the session lock "<sid>.session_mutexes.sshnp",
      reports as "<device>.devices.policy.sshnp",
      sends events as "<rand>.events.logging.sshnp"
      and sends its logging config to "@r" as
      "logging.<sid>.sessions.sshrvd"

  # Session lock

  @race
  Scenario: 11 Two daemons for one device, one wide and one narrow, handle a session once
    Given two daemons for "pump" on the new release, one wide and one narrow
    When one session request arrives
    Then exactly one of them handles it

  @race
  Scenario: 30 Two wide daemons for one device, one on an older release, handle a session once
    Given two daemons for "pump", both wide, one on the new release and one
      on a release before it that takes session locks
    When one session request arrives
    Then exactly one of them handles it

  @race @dos
  Scenario: 12 A daemon whose enrollment cannot write its device's lock declines the session
    Given a daemon for "pump" whose enrollment cannot write
      "<sid>.session_mutexes.pump.sshnp"
    When a session request arrives
    Then it declines the request, and logs that the atServer refused the lock
      as unauthorised

  @race
  Scenario: 31 A narrow daemon handles a session under its device's lock alone
    Given "pump" enrolled narrow
    When a session request arrives, and the atServer refuses
      "<sid>.session_mutexes.sshnp" as unauthorised
    Then the daemon handles the session, holding
      "<sid>.session_mutexes.pump.sshnp"
    And it logs, once for each run of the daemon, that it takes its device's
      lock alone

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
    When "pump" asks under "__rpcs.pump.sshnp" and a daemon on a release
      before this one asks under "__rpcs.sshnp"
    Then each gets its answer under the namespace it asked in

  @impersonation
  Scenario: 15 The policy service refuses a check under one device's name about another device
    Given a policy service on the new release
    When a check asked under "__rpcs.pump.sshnp" names the device "valve"
    Then it refuses the check, and logs that it did

  @dos
  Scenario: 16 A daemon whose policy check has no decision after 5 seconds asks again under today's key name
    Given a wide daemon for "pump" on the new release
    And a policy service on a release before this one
    When a client that is not one of the daemon's managers sends a request
    Then the daemon asks as "request.<id>.auth_checks.__rpcs.pump.sshnp"
    And 5 seconds later, having no decision, it logs that none has come
      under "__rpcs.pump.sshnp", and asks again, with a new request id, as
      "request.<id>.auth_checks.__rpcs.sshnp"
    And the policy service's answer to the second ask decides the request

  @replay @forgery @race
  Scenario: 34 The first answer to either ask decides a policy check
    Given a daemon for "pump" that has asked twice, and a policy service on
      the new release that has decided neither ask yet
    When the policy service answers the first ask, and then the second
    Then the first answer decides the request, and the daemon ignores the
      second
    And an answer from any Atsign but the policy Atsign, or naming a request
      id that is neither of the check's two, decides nothing

  @dos
  Scenario: 33 A daemon whose second ask is refused, or whose asks both go unanswered, refuses the client
    Given a daemon for "pump" whose first ask, under "__rpcs.pump.sshnp", has
      had no decision after 5 seconds
    When the atServer refuses its second ask as unauthorised, as it does a
      narrow daemon's, and the first ask stays unanswered; or both asks are
      sent and neither is answered
    Then the daemon refuses the request 15 seconds after its first ask, and
      asks no third time
    And it logs that no answer came under "__rpcs.pump.sshnp", and either
      that it could not ask under "__rpcs.sshnp" or that no answer came
      there either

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

  Scenario: 23 A daemon sends its logging config in its device's relay namespace, whatever the relay serves
    Given a daemon for "pump" on the new release, with event logging
    And a relay "@r" that does not serve "relays.sshnp", being on a release
      before this one or enrolled with only "sshrvd:rw"
    When a session request names the relay "@r"
    Then the daemon sends "logging.<sid>.pump.sessions.relays.sshnp" to "@r",
      sends nothing as "logging.<sid>.sessions.sshrvd", and logs nothing
      about whether "@r" serves "relays.sshnp"
    And "@r" logs no events for the session

  # Events

  Scenario: 24 The events receiver records events under both key names
    Given an events receiver on the new release
    When events arrive as "<rand>.events.logging.sshnp" and
      "<rand>.events.logging.pump.sshnp"
    Then it records both, the second with the device "pump"

  Scenario: 27 An events receiver older than the new release records none of a daemon's events
    Given a daemon for "pump" on the new release, with a policy service on
      the new release and event logging
    And an events receiver on a release before this one
    When the daemon logs a session event as "<rand>.events.logging.pump.sshnp"
    Then the receiver records nothing for it, and neither side logs that
    And the relay's events for the session, sent as
      "<rand>.events.logging.sshnp", are still recorded when the relay had
      the session's logging config

  Scenario: 32 A daemon behind an older policy service sends no events
    Given a daemon for "pump" on the new release
    And a policy service on a release before this one, with event logging
    And no policy service on this release has shared
      "config.events.logging.pump.sshnp" with the daemon in the last 24 hours
    When the daemon starts, and its report asks for an event logging config
    Then the policy service shares only "config.events.logging.sshnp"
    And the daemon, finding no "config.events.logging.pump.sshnp", sends no
      events and no logging config to any relay, and says once, at info,
      that it has no event logging config

  # Heartbeat readers

  @forgery
  Scenario: 25 np_admin names a heartbeat's device from its key
    Given np_admin's policy service
    When a heartbeat from "@d" arrives as "report.pump.devices.policy.sshnp"
      or as "Pump.devices.policy.sshnp", whatever device its payload names
    Then its daemon event names the device "pump"

  @forgery
  Scenario: 26 NoPorts Desktop names a heartbeat's device from its key
    Given NoPorts Desktop watching its policy logs
    When a heartbeat from "@d" arrives as "report.pump.devices.policy.sshnp"
      or as "Pump.devices.policy.sshnp", whatever device its payload names
    Then its log entry names the device "pump"

  # Client

  Scenario: 35 A client waits 25 seconds for a daemon's response
    Given a client on the new release, and a daemon that does not respond
    When the client sends a session request
    Then it waits 25 seconds before it reports that the daemon did not
      respond
