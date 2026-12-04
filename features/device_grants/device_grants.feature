Feature: A device's enrollment covers only its own keys
  A new device enrollment asks for access only to namespaces that start with
  the device's name and a dot, and end with ".sshnp", so it cannot read or
  write another device's keys. Devices enrolled the old way, with access to
  all of "sshnp", keep working, and their daemons keep today's key names;
  from the new release they also take a session lock named for their device
  (scenario 4).

  Every key name ends in a namespace, such as "sshnp" or "relays.sshnp", and
  an enrollment lists the namespaces it may read and write (":rw" is both).
  "The new release" is the first release with these changes; "today's" key
  names are the ones every release before it uses.

  In these scenarios "pump" and "valve" are two devices on one device Atsign,
  @d; @c is a client and @r a relay. A "narrow" enrollment has access only to
  namespaces that start with its device's name and a dot, such as
  "pump.sshnp"; a "wide" one has access to all of "sshnp".

  A daemon names its keys for its device only when it knows its enrollment
  is narrow; otherwise it uses today's key names. A Dart daemon with a
  policy service reads its own enrollment's grants from its atServer when
  it starts (scenarios 36, 37); without a policy service it writes none of
  the keys that depend on them. The C and Arduino daemons do not read
  theirs, so each is told: the C daemon by the option "--narrow-enrollment",
  the Arduino daemon by "narrow_enrollment" in its configuration, and each
  takes its enrollment as wide unless told (scenarios 38, 39). In these
  scenarios a "narrow daemon" is one that knows its enrollment is narrow,
  and a "wide daemon" is any other. The session lock does not follow this:
  every daemon takes its device's lock first, unless its device has a name
  that enrolling refuses (scenarios 4, 29, 31).

  The Dart daemon writes every key these scenarios name. The C daemon takes
  no session lock and sends no events or logging config; the Arduino daemon
  also sends no report to the policy service. A scenario about a key applies
  to the daemons that write it.

  A wide daemon on the new release works with a policy service, an events
  receiver and relays on any release, as today's daemons do (scenario 40).
  Before a device is enrolled narrow, upgrade its policy service and its
  events receiver to the new release, its relays to r5.20.0 or later, and
  every daemon of that device (Races). Older ones do not read a narrow
  daemon's key names: an older policy service never answers its policy
  checks, so the daemon refuses every client but its managers (scenario
  16), and shares it no events config it can read (scenario 32); an older
  events receiver records none of its events (scenario 27); a relay older
  than r5.20.0 logs no events for its sessions (scenario 23).

  Threats:
  - Forgery and impersonation, who can write under a device's name: on @d,
    only an enrollment holding "pump.sshnp", one holding all of "sshnp", or
    the Atsign's primary keys can write a key ending ".pump.sshnp"; the
    atServer decides it from the writer's enrollment (scenarios 2, 5). A wide
    enrollment and the primary keys reach every device's keys today, so the
    new names give them nothing. No device can act for another device whose
    siblings on its Atsign are all enrolled narrow (scenarios 2, 3, 5, 15,
    18, 25, 26).
  - Forgery and impersonation, a daemon that misjudges its enrollment: what
    a daemon believes only chooses which names it writes. The atServer
    checks every write against the enrollment itself, so a daemon that
    misjudges can only fail, never write a key its enrollment does not
    cover. One that takes a narrow enrollment as wide has its report and
    its asks refused (scenario 33). One that takes a wide enrollment as
    narrow uses names that an older policy service, events receiver or
    relay does not read. Who can cause it: for the Dart daemon, its own
    atServer, which answers the grants read and already decides every
    write, or whoever can stop that answer arriving, who can stop
    everything else the daemon sends; for the C daemon whoever starts it,
    and for the Arduino daemon whoever writes its stored configuration,
    each of whom holds the device's keys.
  - Impersonation, a narrow device acting for another device: a narrow
    enrollment can write only keys in its own device's namespaces
    (scenario 5), and the policy service refuses a check asked under one
    device's name about another (scenario 15). Under "__rpcs.sshnp" the
    policy service takes the device from the request, not from the key, as
    today; a narrow daemon never asks there, and the atServer refuses a
    narrow enrollment that does (scenario 33). A wide daemon asks only
    there, as today, and a wide enrollment can already ask under any
    device's name.
  - Forgery, who can answer a policy check: a daemon takes an answer only
    from its policy Atsign, which the atServer attests as the sender, and
    only for the check's own request id, under the namespace it asked in
    (scenario 34). It cannot tell which enrollment on the policy Atsign
    sent it. So a device keyfile enrolled on the policy Atsign, which that
    Atsign's owner approved, can answer:
    one holding all of "sshnp" any check, as today, and one enrolled narrow
    as "pump" only the checks of narrow daemons for devices named "pump".
    The rule for operators is that a service's Atsign hosts no devices and
    every device has its own name; nothing here enforces it.
  - Impersonation, a replica on an older release: it holds all of "sshnp",
    so it can do what any wide enrollment can, and no more than today.
  - Impersonation, the names in scenario 29: they are the names enrolling
    refuses (scenario 3), because a narrow grant for one would cover other
    keys; "relays.sshnp", for one, is the namespace a relay's enrollment
    holds. A daemon with such a name never names a key or a lock for its
    device, whatever its enrollment holds, so it puts nothing under them.
  - Replay: an answer decides a check only if it names the request id of
    the check's latest ask, as today. An answer naming any other id, such
    as an earlier check's, decides nothing, and a repeated answer is
    ignored (scenario 34). An enrollment's grants cannot change
    once it is approved, so an old answer to the grants read says what a
    new one would. The relay takes only the first logging config for a
    session, as today. A replayed report makes the policy service share a
    device's events config again at most once every 12 hours for each Atsign
    and device; it shares the config every device of an Atsign reads once for
    each Atsign in a run of the policy service, as today.
  - Denial of service: any Atsign can send a daemon a request and cause a
    policy check, as today. The daemon gives up on a check as today: 10
    seconds after the ask, or in the C and Arduino daemons 10 seconds after
    the latest ask or the policy service's last acknowledgement, and 30
    seconds after the first ask at most. When an ask cannot be sent, the C
    and Arduino daemons do not send it again and give up on the check at
    once; the Dart daemon sends it up to 4 times, with the same request id.
    An answer that arrives meanwhile decides the check at once. When no send
    is confirmed and no answer has come, it refuses the request, naming the
    cause, about 6 seconds after the ask when each send fails at once, or at
    10 seconds, without the cause, when sends hang. As today, the Arduino
    daemon also sends a pending check's ask again, with a new request id,
    each time a notification from the policy service cannot be decrypted;
    only the policy service can cause that, within the same 30 seconds. What
    bounds repeats is as today: the C and Arduino daemons each remember an
    unanswered check as a refusal for 15 seconds, and the Dart daemon shares
    one check among a client's requests for 15 seconds.
    Nothing bounds how many different Atsigns ask, as today. The grants
    read is one request from the Dart daemon to its own atServer when it
    starts, given up after 10 seconds; no other party can cause it. A
    narrow device's clients, other than its managers, are all refused
    while its policy service is on an older release (scenario 16), and
    while its daemon takes its enrollment as wide (scenario 33), which
    lasts until that daemon is started again knowing. A narrow daemon makes
    one refused lock write in each run, or one for each session request
    already under way when the first is refused, logged once (scenario 31).
    A daemon logs the policy service's answer to another daemon's check no
    higher than debug, so the checks any Atsign can cause on one device do
    not fill the log of another on its Atsign (scenario 43). Scenarios 12,
    13, 16, 17, 31, 33, 37, 43. The policy service shares an events
    config only on a report from an Atsign it has rules for: the one every
    device of an Atsign reads once for each Atsign in a run, as today, and a
    device's own at most once every 12 hours, for at most 1,000 devices per
    Atsign (scenario 17), so its writes are bounded by the
    Atsigns it has rules for, times their devices, times two a day.
  - Races: scenarios 11, 12, 21, 30, 31, 36. A daemon decides whether it is
    narrow once, before it handles its first request, and keeps the answer
    for its whole run, so no session and no policy check uses both sets of
    names; an enrollment's grants cannot change once it is approved, so the
    answer cannot go stale. A narrow daemon and a replica on an older
    release share no lock, since the first cannot write today's and the
    second does not take the device's, so both may handle one session, and
    in that case the session fails, as it did between replicas before
    session locks; the device's operator runs both. A lock that cannot be
    taken for any other reason does not stop the daemon handling the
    session; where the atServer or the connection is down the response
    cannot be sent either, and the client gives up after 15 seconds, as
    today. Each replica asks its own policy check before the lock, and a
    check's wait ends inside the lock's 30 seconds, so a slower replica
    still finds the lock held. A report that comes while an events config
    share is under way finds that share's time already set, so one share
    serves both; a share that fails puts the earlier time back, so the next
    report tries again. A device's own events config expires 24 hours after it
    is shared and is shared again after 12, which leaves room for the two
    atServers' clocks to differ (scenario 32); the config every device of an
    Atsign reads does not expire, as today.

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

  Scenario: 4 A wide daemon on the new release keeps today's key names, and takes its device's session lock too
    Given a wide daemon for "pump" on the new release, enrolled with
      "sshnp:rw,sshrvd:rw"
    And a policy service with event logging
    When it handles a session through relay "@r"
    Then it reports as "pump.devices.policy.sshnp",
      asks its policy check as "request.<id>.auth_checks.__rpcs.sshnp",
      fetches its events config as "config.events.logging.sshnp",
      sends events as "<rand>.events.logging.sshnp"
      and sends its logging config to "@r" as "logging.<sid>.sessions.sshrvd"
    And it takes the session lock "<sid>.session_mutexes.pump.sshnp", then
      "<sid>.session_mutexes.sshnp"

  @race
  Scenario: 36 A Dart daemon with a policy service reads its own grants when it starts, to learn whether its enrollment is narrow
    Given a Dart daemon for "pump" with a policy service
    When it starts
    Then it reads its own enrollment's grants from its atServer once, before
      it handles any request
    And it is a narrow daemon only when its grants let it write
      "request.<id>.auth_checks.__rpcs.pump.sshnp" and do not let it write
      "request.<id>.auth_checks.__rpcs.sshnp"; otherwise it is a wide daemon:
      | its grants                                              | it is  |
      | "sshnp:rw,sshrvd:rw"                                    | wide   |
      | "sshnp:rw" alone                                        | wide   |
      | "*:rw"                                                  | wide   |
      | none: it runs on its Atsign's primary keys              | wide   |
      | the three namespaces scenario 1 lists for "pump"        | narrow |
      | "pump.sshnp:rw" alone                                   | narrow |
      | the three namespaces scenario 1 would list for "valve"  | wide   |
      | "sshnp:r"                                               | wide   |
    And it logs once which it is, with the namespaces and access its
      enrollment holds, and stays so for the whole run
    And a Dart daemon with no policy service does not read its grants

  @dos
  Scenario: 37 A Dart daemon that cannot read its grants uses today's key names
    Given a Dart daemon for "pump" with a policy service, whose grants read
      fails: its atServer gives no answer within 10 seconds, answers with an
      error, or lists no record for its enrollment
    When it starts
    Then it starts as a wide daemon, and says once, at a level it prints by
      default, that it could not read its grants, why, and that a narrow
      enrollment's keys will be refused under today's names
    And it does not read its grants again during that run

  Scenario: 38 The C daemon takes its enrollment as wide unless it is started with "--narrow-enrollment"
    Given a C daemon for "pump" with a policy service
    When it is started without "--narrow-enrollment"
    Then it is a wide daemon: it reports as "pump.devices.policy.sshnp" and
      asks its policy check as "request.<id>.auth_checks.__rpcs.sshnp"
    And started with "--narrow-enrollment" it is a narrow daemon: it reports
      as "report.pump.devices.policy.sshnp" and asks as
      "request.<id>.auth_checks.__rpcs.pump.sshnp"
    And either way it logs at start which it is

  Scenario: 39 The Arduino daemon takes its enrollment as wide unless its configuration sets "narrow_enrollment"
    Given an Arduino daemon for "pump" with a policy service
    When its configuration does not set "narrow_enrollment"
    Then it is a wide daemon: it asks its policy check as
      "request.<id>.auth_checks.__rpcs.sshnp"
    And with "narrow_enrollment" set it is a narrow daemon: it asks as
      "request.<id>.auth_checks.__rpcs.pump.sshnp"
    And either way it logs at start which it is

  Scenario: 40 A wide daemon on the new release works with an older policy service, events receiver and relay
    Given a wide daemon for "pump" on the new release
    And a policy service with event logging, an events receiver and a relay
      "@r", each on a release before this one
    When a client that is not one of the daemon's managers starts a session
      through "@r"
    Then the policy service's answer to the daemon's one ask decides the
      request, with no added wait
    And the daemon gets its events config, the events receiver records the
      daemon's events, and "@r" logs events for the session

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
    Given a narrow daemon for "pump", with a policy service and event logging
    When it handles a session through relay "@r"
    Then it reports as "report.pump.devices.policy.sshnp",
      locks the session with "<sid>.session_mutexes.pump.sshnp",
      asks its policy check as "request.<id>.auth_checks.__rpcs.pump.sshnp",
      sends events as "<rand>.events.logging.pump.sshnp"
      and sends its logging config to "@r" as
      "logging.<sid>.pump.sessions.relays.sshnp"

  @impersonation
  Scenario: 29 A daemon whose device name enrolling refuses never names a key or a lock for its device
    Given a daemon on the new release, enrolled with "sshnp:rw,sshrvd:rw",
      whose device name has a dot in it, starts with "__", or is one of the
      labels in this table:
      | label           |
      | policy          |
      | __rpcs          |
      | logging         |
      | relays          |
      | session_mutexes |
      | profiles        |
      | cached_pks      |
      | policy_v2       |
      | heartbeat       |
    And a policy service with event logging
    When a session request arrives that names the relay "@r"
    Then the daemon asks its policy check only as
      "request.<id>.auth_checks.__rpcs.sshnp",
      takes only the session lock "<sid>.session_mutexes.sshnp",
      reports as "<device>.devices.policy.sshnp",
      sends events as "<rand>.events.logging.sshnp"
      and sends its logging config to "@r" as
      "logging.<sid>.sessions.sshrvd"
    And it does the same whatever its enrollment holds, and whether or not
      it is told its enrollment is narrow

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
      "<sid>.session_mutexes.pump.sshnp" (for a daemon whose name keeps the
      shared names, its device's lock is today's)
    When a session request arrives
    Then it declines the request, and logs that the atServer refused the lock
      as unauthorised

  @race @dos
  Scenario: 31 A narrow daemon handles a session under its device's lock alone
    Given "pump" enrolled narrow
    When a session request arrives, and the atServer refuses
      "<sid>.session_mutexes.sshnp" as unauthorised
    Then the daemon handles the session, holding
      "<sid>.session_mutexes.pump.sshnp"
    And it logs, once for each run of the daemon, that it takes its device's
      lock alone
    And for the rest of that run it takes only its device's lock, and sends
      no write for "<sid>.session_mutexes.sshnp"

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
    When a narrow daemon for "pump" asks under "__rpcs.pump.sshnp" and a
      wide daemon, on this release or one before it, asks under
      "__rpcs.sshnp"
    Then each gets its answer under the namespace it asked in

  @impersonation
  Scenario: 15 The policy service refuses a check under one device's name about another device
    Given a policy service on the new release
    When a check asked under "__rpcs.pump.sshnp" names the device "valve"
    Then it refuses the check, and logs that it did

  @dos
  Scenario: 16 A narrow daemon behind an older policy service refuses its clients, and says why
    Given a narrow daemon for "pump" on the new release
    And a policy service on a release before this one
    When a client that is not one of the daemon's managers sends a request
    Then the daemon asks once, as
      "request.<id>.auth_checks.__rpcs.pump.sshnp", and under no other name
    And 10 seconds later, having no answer, it refuses the request, and logs
      that no answer came under "__rpcs.pump.sshnp"

  @replay @forgery
  Scenario: 34 Only the policy Atsign's answer to a check's own request id decides it
    Given a narrow daemon for "pump" that has asked a policy check as
      "request.<id>.auth_checks.__rpcs.pump.sshnp", and has no decision yet
    When an answer arrives from any Atsign but the policy Atsign, or from
      the policy Atsign naming any other request id, such as an earlier
      check's
    Then it decides nothing, and the check goes on waiting
    And the policy Atsign's first answer naming "<id>" under the namespace
      its check asked in decides the request, and the daemon ignores a
      repeat of it

  @dos
  Scenario: 43 A daemon logs no warning for the policy service's answer to another daemon's check
    Given a wide daemon for "pump" and a daemon for "valve", wide or narrow,
      on one Atsign, each with a policy service
    When the policy Atsign's answer to a check valve's daemon asked reaches
      pump's daemon, whether or not pump's daemon is waiting on a check
    Then pump's daemon decides nothing by it, and logs it no higher than
      debug
    And a C or Arduino daemon warns only of an answer that names the request
      id of the check it is waiting on, under a namespace it did not ask in,
      and of a notification shaped like an answer from an Atsign other than
      the policy Atsign

  @dos @impersonation
  Scenario: 33 A narrow device whose daemon takes its enrollment as wide is refused by its atServer
    Given "pump" enrolled narrow, with a policy service on the new release
    And its daemon is a wide daemon: a C daemon started without
      "--narrow-enrollment", an Arduino daemon whose configuration does not
      set "narrow_enrollment", or a Dart daemon that could not read its
      grants
    When a client that is not one of the daemon's managers sends a request
    Then the atServer refuses the daemon's ask,
      "request.<id>.auth_checks.__rpcs.sshnp", as unauthorised
    And the daemon refuses the request, asks under no other name, and logs
      "__rpcs.sshnp" as where it asked or could not ask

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

  Scenario: 23 A narrow daemon sends its logging config in its device's relay namespace, whatever the relay serves
    Given a narrow daemon for "pump" on the new release, with event logging
    And a relay "@r" that does not serve "relays.sshnp", being older than
      r5.20.0 or enrolled with only "sshrvd:rw"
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

  Scenario: 27 An events receiver older than the new release records none of a narrow daemon's events
    Given a narrow daemon for "pump" on the new release, with a policy
      service on the new release and event logging
    And an events receiver on a release before this one
    When the daemon logs a session event as "<rand>.events.logging.pump.sshnp"
    Then the receiver records nothing for it, and neither side logs that
    And the relay's events for the session, sent as
      "<rand>.events.logging.sshnp", are still recorded when the relay had
      the session's logging config

  Scenario: 32 A narrow daemon behind an older policy service sends no events
    Given a narrow daemon for "pump" on the new release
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
