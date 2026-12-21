Feature: Device enrollments: all of "sshnp" by default, a device's own namespaces by choice
  A device enrollment has access to all of "sshnp" unless its operator
  chooses otherwise. A device needs that to open a tunnel to another device,
  because a client names its session request for the device it is asking. So
  the devices on one Atsign can read and write each other's keys under
  "sshnp": the Atsign is the trust boundary, and devices that must not trust
  each other each get an Atsign of their own. An operator can instead enrol a
  device that runs only a daemon, and never opens a tunnel, for its own
  namespaces alone: those that start with the device's name and a dot, and
  end with ".sshnp". Devices enrolled either way keep working together;
  daemons with access to all of "sshnp" keep today's key names, and from the
  new release they also take a session lock named for their device
  (scenario 4).

  Every key name ends in a namespace, such as "sshnp" or "relays.sshnp", and
  an enrollment lists the namespaces it may read and write (":rw" is both).
  "The new release" is the first release with these changes; "today's" key
  names are the ones every release before it uses.

  In these scenarios "pump" and "valve" are two devices on one device Atsign,
  @d; @c is a client and @r a relay. A "narrow" enrollment has access only to
  namespaces that start with its device's name and a dot, such as
  "pump.sshnp"; a "wide" one has access to all of "sshnp". The narrow
  enrollment for "pump" in these scenarios holds "pump.sshnp:rw",
  "pump.devices.policy.sshnp:rw" and "pump.sessions.relays.sshnp:rw".

  A device name cannot name a namespace of its own when it has a dot in it
  (such as "a.b"), starts with "__" (such as "__e"), or is one of the labels
  in the table of scenario 29, such as "policy" or "relays": a narrow
  enrollment for such a name would cover keys that are not the device's.

  A daemon names its keys for its device only when it knows its enrollment
  is narrow; otherwise it uses today's key names. A Dart daemon whose device
  name can name a namespace of its own learns its own enrollment's grants
  when it starts: from its keys when they record them, and otherwise from
  its atServer (scenarios 36, 37). Without a policy service it writes none
  of the keys that depend on whether it is narrow. A relay learns the
  namespaces it serves, and a client that chooses among relays whether it
  can use "relays.sshnp", the same way (scenarios 19, 20). One that cannot
  learn its grants does not start (scenarios 37, 44). No daemon, relay or
  client takes an option or a configuration field that says what its
  enrollment holds.
  The C and Arduino daemons do not yet read theirs, so each is a wide daemon
  whatever its enrollment holds (scenarios 38, 39), and a device enrolled
  narrow needs the Dart daemon. In these scenarios a "narrow daemon" is a
  Dart daemon whose grants show its enrollment narrow for its device, and a
  "wide daemon" is any other. The session lock does not follow this: every
  daemon takes its device's lock first, unless its device has a name that
  cannot name a namespace of its own, and a Dart daemon that takes its
  device's lock takes the lock every device shares only when its grants let
  it write it
  (scenarios 4, 29, 31).

  The Dart daemon writes every key these scenarios name. The C daemon takes
  no session lock and sends no events or logging config; the Arduino daemon
  also sends no report to the policy service. A scenario about a key applies
  to the daemons that write it. A scenario about a narrow daemon applies to
  the Dart daemon alone.

  A wide daemon on the new release works with a policy service, an events
  receiver and relays on any release, as today's daemons do (scenario 40).
  Before a device is enrolled narrow, upgrade its policy service and its
  events receiver to the new release, its relays to v6.0.0 or later, and
  every daemon of that device (Races). Older ones do not read a narrow
  daemon's key names: an older policy service never answers its policy
  checks, so the daemon refuses every client but its managers (scenario
  16), and shares it no events config it can read (scenario 32); an older
  events receiver records none of its events (scenario 27); a relay older
  than v6.0.0 logs no events for its sessions (scenario 23).

  Threats:
  - Forgery and impersonation, who can write under a device's name: on @d,
    only an enrollment holding "pump.sshnp", one holding all of "sshnp", or
    the Atsign's primary keys can write a key ending ".pump.sshnp"; the
    atServer decides it from the writer's enrollment (scenario 5). A wide
    enrollment and the primary keys reach every device's keys today, so the
    new names give them nothing. No device can act for another device whose
    siblings on its Atsign are all enrolled narrow (scenarios 2, 5, 15,
    18, 25, 26).
  - Forgery and impersonation, a daemon that misjudges its enrollment: what
    a daemon believes only chooses which names it writes. The atServer
    checks every write against the enrollment itself, so a daemon that
    misjudges can only fail, never write a key its enrollment does not
    cover.
    A C or Arduino daemon takes every enrollment as wide, so one given a
    narrow enrollment has its report and its asks refused in every run
    (scenario 33). Only a Dart daemon can take a wide enrollment as narrow,
    and it then uses names that an older policy service, events receiver or
    relay does not read. Who can cause it: whoever writes the grants its
    keys record, which is the tool that enrolled it, writing what the
    enrollment asked for, or someone who already holds its keys; and, for
    keys that record none, its own atServer, which already decides every
    write. The same holds for a relay and for a client that chooses among
    relays (scenarios 19, 20, 36, 37, 44). A daemon that wrongly leaves out
    the lock every device shares can only handle a session that an older
    replica also handles, which fails, as between replicas before session
    locks; the same parties can cause it.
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
  - Impersonation, the names in scenario 29: they are the names that cannot
    name a namespace of their own, because a narrow grant for one would
    cover other keys; "relays.sshnp", for one, is the namespace a relay's
    enrollment holds. A daemon with such a name never names a key or a lock
    for its device, whatever its enrollment holds, so it puts nothing under
    them. Nothing refuses a narrow enrollment under such a name: whoever
    approves it already holds the Atsign, and the docs say which names
    cannot be used.
  - Replay: an answer decides a check only if it names the request id of
    the check's latest ask, as today. An answer naming any other id, such
    as an earlier check's, decides nothing, and a repeated answer is
    ignored (scenario 34).
    An enrollment's grants cannot change once it is approved, so the grants
    a program's keys record, an older copy of those keys, and an old answer
    from its atServer all say what a new answer would. The relay takes only
    the first logging config for a session, as today. A replayed report makes the policy service share a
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
    Nothing bounds how many different Atsigns ask, as today.
    A Dart daemon whose device name can name a namespace of its own and a
    relay learn their grants when they start, and a client that chooses
    among relays before it measures any. Keys that record them answer with
    no request.
    Keys that record none cost one request to the program's own atServer,
    given up after 10 seconds; no other party can cause it and nothing
    repeats it, and a program that gets no answer does not start (scenarios
    20, 37, 44). A narrow device's clients, other than its managers, are all
    refused while its policy service is on an older release (scenario 16),
    and while its daemon takes its enrollment as wide (scenario 33), which
    lasts, for a C or Arduino daemon, in every run. A narrow daemon sends no
    write for the lock every device shares (scenario 31).
    A daemon logs the policy service's answer to another daemon's check no
    higher than debug, so the checks any Atsign can cause on one device do
    not fill the log of another on its Atsign (scenario 43). Scenarios 12,
    13, 16, 17, 31, 33, 37, 43, 44. The policy service shares an events
    config only on a report from an Atsign it has rules for: the one every
    device of an Atsign reads once for each Atsign in a run, as today, and a
    device's own at most once every 12 hours, for at most 1,000 devices per
    Atsign (scenario 17), so its writes are bounded by the
    Atsigns it has rules for, times their devices, times two a day.
  - Races: scenarios 11, 12, 19, 21, 30, 31, 36. A daemon decides whether it is
    narrow, and whether it takes the lock every device shares, once, before
    it handles its first request, and keeps both answers for its whole run,
    so no session and no policy check uses both sets of names; an
    enrollment's grants cannot change once it is approved, so the answer
    cannot go stale.
    A relay decides the namespaces it serves the same way, before it serves
    anything, and they do not change while it runs. A narrow daemon and a
    replica on an older release share no lock, since the first cannot write today's and the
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

  Scenario: 1 A device's enrollment asks for all of "sshnp" unless its operator names others
    Given the device name "pump"
    When "noports activate" enrols it as a device
    Then the enrollment asks for exactly "sshnp:rw", "sshrvd:rw" and
      "noports:rw"

  @impersonation
  Scenario: 2 A narrow device cannot ask another device for a session
    Given a narrow enrollment for "pump" on @d
    When a client using it asks device "valve" for a session
    Then its atServer refuses its ping, which is named for "valve", and the
      client reports the refusal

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
  Scenario: 36 A Dart daemon learns its own grants when it starts, to learn whether its enrollment is narrow and whether it takes the lock every device shares
    Given a Dart daemon for "pump", with or without a policy service
    When it starts
    Then it learns its own enrollment's grants once, before it handles any
      request: from its keys when they record them, sending its atServer no
      request for them, and otherwise from its atServer
    And it is a narrow daemon only when its grants let it write
      "request.<id>.auth_checks.__rpcs.pump.sshnp" and do not let it write
      "request.<id>.auth_checks.__rpcs.sshnp"; otherwise it is a wide daemon
    And it takes the lock every device shares only when its grants let it
      write "<sid>.session_mutexes.sshnp":
      | its grants                                              | it is  | shared lock |
      | "sshnp:rw,sshrvd:rw"                                    | wide   | yes         |
      | "sshnp:rw" alone                                        | wide   | yes         |
      | "*:rw"                                                  | wide   | yes         |
      | none: it runs on its Atsign's primary keys              | wide   | yes         |
      | an empty list                                           | wide   | no          |
      | a narrow enrollment for "pump"                          | narrow | no          |
      | "pump.sshnp:rw" alone                                   | narrow | no          |
      | a narrow enrollment for "valve"                         | wide   | no          |
      | "sshnp:r"                                               | wide   | no          |
    And it logs once which it is and which locks it takes, with the
      namespaces and access its enrollment holds, and stays so for the
      whole run
    And a Dart daemon whose device name cannot name a namespace of its own
      does not read its grants (scenario 29)

  @dos
  Scenario: 37 A Dart daemon that cannot learn its grants does not start
    Given a Dart daemon for "pump", with or without a policy service, whose
      keys record no grants for its enrollment
    And its atServer gives no answer to its request for them within 10
      seconds, answers with an error, or answers with anything but a list
      of namespaces and access
    When it starts
    Then it does not start, and says why
    And it does not run as a wide daemon instead
    And a daemon whose keys record its grants starts whatever its atServer
      would answer

  Scenario: 38 The C daemon is a wide daemon whatever its enrollment holds
    Given a C daemon for "pump" with a policy service
    When it is started with keys for a narrow enrollment for "pump", or for
      "sshnp:rw,sshrvd:rw"
    Then it is a wide daemon: it reports as "pump.devices.policy.sshnp" and
      asks its policy check as "request.<id>.auth_checks.__rpcs.sshnp"
    And it logs at start that it uses the key names every device shares,
      whatever its enrollment holds

  Scenario: 39 The Arduino daemon is a wide daemon whatever its enrollment holds
    Given an Arduino daemon for "pump" with a policy service
    When it starts, whatever its enrollment holds
    Then it is a wide daemon: it asks its policy check as
      "request.<id>.auth_checks.__rpcs.sshnp"
    And it logs at start that it uses the key names every device shares,
      whatever its enrollment holds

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
  Scenario: 29 A daemon whose device name cannot name a namespace of its own never names a key or a lock for its device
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
    And it does the same whatever its enrollment holds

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
    Given "pump" enrolled narrow, with or without a policy service
    When its Dart daemon starts
    Then it learns from its grants that it cannot write
      "<sid>.session_mutexes.sshnp", and logs once that it takes its
      device's lock alone
    And when a session request arrives it handles the session, holding
      "<sid>.session_mutexes.pump.sshnp"
    And in no session of that run does it send a write for
      "<sid>.session_mutexes.sshnp"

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
    And a C or Arduino daemon warns of an answer that names the request id
      of the check it is waiting on, under a namespace it did not ask in,
      and of a notification shaped like an answer from an Atsign other than
      the policy Atsign
    And a C daemon also warns of any notification from an Atsign other than
      the policy Atsign that it drops while it waits, and an Arduino daemon
      of a ping or session request it refuses while its check is in flight

  @dos @impersonation
  Scenario: 33 A narrow device whose daemon is a wide daemon is refused by its atServer
    Given "pump" enrolled narrow, with a policy service on the new release
    And its daemon is a C or Arduino daemon, which is a wide daemon
      whatever its enrollment holds
    When a client that is not one of the daemon's managers sends a request
    Then the atServer refuses the daemon's ask,
      "request.<id>.auth_checks.__rpcs.sshnp", as unauthorised
    And the daemon refuses the request, asks under no other name, and logs
      "__rpcs.sshnp" as where it asked or could not ask
    And it says that it uses only the key names every device shares, and
      that a device enrolled narrow needs the Dart daemon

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

  Scenario: 19 A relay learns the namespaces it serves from its own grants when it starts, and lists them
    Given a relay whose grants let it write every relay key in "sshrvd" and
      in "relays.sshnp", as "sshrvd:rw" with "relays.sshnp:rw" does, or
      "sshrvd:rw" with "sshnp:rw", or its Atsign's primary keys
    When it starts
    Then it learns its own enrollment's grants once, before it serves
      anything: from its keys when they record them, and otherwise from its
      atServer
    And it serves "sshrvd" and "relays.sshnp" for its whole run, and answers
      a client's discovery request for "namespaces" with both
    And a relay whose grants let it write every relay key in "sshrvd" and
      not every relay key in "relays.sshnp" serves "sshrvd" alone, ignores
      messages in "relays.sshnp", and says once, at a level it prints by
      default, that its enrollment needs "relays.sshnp:rw", naming the keys
      its grants do not cover
    And a relay whose grants do not let it write every relay key in
      "sshrvd" does not start, and names the keys its grants do not cover

  @dos
  Scenario: 44 A relay that cannot learn its grants does not start
    Given a relay whose keys record no grants for its enrollment, and whose
      request to its atServer for them fails in one of the ways scenario 37
      lists
    When it starts
    Then it does not start, and says why
    And it serves nothing and starts no timer

  Scenario: 20 A client choosing among several relays uses relays.sshnp only when the chosen relay lists it
    Given a client on the new release choosing among several relays
    And its own enrollment can send and receive its relay messages in
      "relays.sshnp"
    When it asks the relay it chose for ports, and that relay lists
      "relays.sshnp"
    Then the request, the reply and the relay authentication modes all use
      "relays.sshnp"
    And it learns its own enrollment's grants once, before it measures any
      relay: from its keys when they record them, and otherwise from its
      atServer
    And they use "sshrvd" when the chosen relay does not list it, when the
      user names one relay, or when its enrollment cannot send and receive
      there
    And a client whose keys record no grants, and whose request for them
      fails in one of the ways scenario 37 lists, stops before it measures
      any relay, and says why
    And a client whose user names one relay does not read its grants

  @race
  Scenario: 21 Old and new relay instances on one Atsign handle a request once
    Given an old and a new relay instance on one Atsign
    When a client that can only take one reply asks for ports in "sshrvd"
    Then exactly one instance handles it

  Scenario: 23 A narrow daemon sends its logging config in its device's relay namespace, whatever the relay serves
    Given a narrow daemon for "pump" on the new release, with event logging
    And a relay "@r" that does not serve "relays.sshnp", being older than
      v6.0.0 or enrolled with only "sshrvd:rw"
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
