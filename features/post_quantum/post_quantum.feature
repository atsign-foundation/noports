Feature: NoPorts programs use post-quantum encryption
  From v6 every Dart NoPorts program (the daemon, the relay, npt, sshnp, the
  policy service, np_admin, the npp commands, npevents and the desktop app)
  encrypts what it sends with post-quantum keys.
  By default every one of them but the desktop app (scenarios 36 and 37)
  may also send with the encryption v5 uses, to a peer that has no
  post-quantum key, so that a program upgraded before its peers still
  reaches them; sshnp and npt say so each time they do.
  "--no-allow-legacy-encryption" makes a program refuse instead ("strict"),
  and "--allow-legacy-encryption" says the default. The enrolling commands
  send nothing to another Atsign's programs, take neither option and keep
  "--posture" (scenario 39). The C
  and Arduino daemons are not part of this feature: they hold no
  post-quantum key, and a v6 client's ML-DSA-65 signature is one they cannot
  verify (features/sshnpd/unverifiable_enrollment_signature.feature).

  In these scenarios a "v6" program is one from this release and a "v5"
  program is any earlier Dart release. @c is a client Atsign, @d a device
  Atsign with devices "pump" and "valve", @r a relay Atsign, @p a policy
  Atsign and @e an events Atsign. A "narrow" daemon's enrollment covers only
  its device's namespaces, a "wide" one all of "sshnp". A daemon's "device
  key" is the post-quantum key its Atsign publishes at "<device>.sshnp"; an
  "Atsign-wide key" is the one at "sshnp".

  Programs can be upgraded to v6 in any order. Every program on one Atsign
  is given the same "--kems"; every list holds ML-KEM-1024, so two v6
  programs always have a KEM in common.

  A program that refuses to start waits five seconds before it exits, so a
  service manager that restarts it does not reach its start limit: with the
  units NoPorts ships (restart after 3 seconds, systemd's default of 5
  starts in 10 seconds) a refusal comes at most twice in 10 seconds.

  Races: two programs sharing one keyfile replace its enrollment one at a
  time, under at_client's lock file beside the keyfile. A client that asked
  for a daemon's device key just before the daemon published it may be told
  for up to 30 seconds that the daemon has none. During those 30 seconds a
  program that allows legacy sends legacy.
  Replay: what each signature covers and every check against replay stay as
  they are.
  Denial of service: a stranger sending legacy requests to a strict program
  gets no answer, and costs it one warning line a minute per sender,
  remembered for a bounded number of senders (scenario 21). A program that
  allows legacy, the default, answers such a request as it answers any
  other.
  Forgery and impersonation: a peer cannot make a strict program send
  legacy. Otherwise, a peer can make the answers to its own requests
  legacy, which it can already read; and whoever can remove a device key
  from @d's atServer can make clients that allow legacy send legacy to that
  device, and already holds @d's atServer. A client that sends legacy says
  so (scenario 12a), and a strict v6 daemon answers none of it (scenario
  21), nor does a strict v6 relay.
  An enrollment on @d whose access does not cover "pump.sshnp" cannot
  publish, replace or delete @d's key there: the atServer refuses the
  write. A wide enrollment on @d can, as it can already read and write
  every device's keys.

  The conveyor (scenarios 44 to 55) answers a request for a key's private
  half only when an approved enrollment of its own Atsign with access to
  the key's namespace signed it, and seals the answer to that enrollment's
  own key. A replayed request gets the same answer, sealed to the same
  enrollment. Only such an enrollment can make the conveyor work, and it
  already holds more. A request the conveyor is not notified of is
  answered when the conveyor next starts.

  # Options

  Scenario Outline: 1. A program that does not allow legacy sends only post-quantum
    Given a v6 <program>
    When it sends to a peer that has no post-quantum key
    Then nothing is sent with legacy encryption

    Examples:
      | program                                                                 |
      | daemon, relay, policy service, np_admin, npp command or npevents started with "--no-allow-legacy-encryption" |
      | sshnp or npt started with "--no-allow-legacy-encryption"                |

  Scenario Outline: 2. A program that allows legacy sends legacy to a peer with no post-quantum key
    Given a v6 <program>
    When it sends to a peer that has no post-quantum key
    Then the message is sent with legacy encryption

    Examples:
      | program                                                       |
      | program of any kind started with neither option               |
      | program of any kind started with "--allow-legacy-encryption"  |

  Scenario Outline: 2a. Every program allows legacy unless started strict
    When a v6 <program> is started with <options>
    Then legacy encryption <is or is not> allowed
    And its start line of scenario 6 says so

    Examples:
      | program  | options                         | is or is not |
      | sshnp    | neither option                  | is           |
      | npt      | neither option                  | is           |
      | daemon   | neither option                  | is           |
      | relay    | neither option                  | is           |
      | np_admin | neither option                  | is           |
      | sshnp    | "--no-allow-legacy-encryption"  | is not       |
      | npt      | "--no-allow-legacy-encryption"  | is not       |
      | daemon   | "--no-allow-legacy-encryption"  | is not       |
      | relay    | "--no-allow-legacy-encryption"  | is not       |
      | np_admin | "--no-allow-legacy-encryption"  | is not       |
      | sshnp    | "--allow-legacy-encryption"     | is           |

  Scenario: 3. A program mints ML-KEM-1024 and X-Wing keys unless told otherwise
    Given a v6 program started without "--kems"
    When its post-quantum start-up has completed
    Then its enrollment and its namespace keys each hold an ML-KEM-1024 key and an X-Wing key
    And it seals to a peer's ML-KEM-1024 key when the peer has one, else to its X-Wing key

  Scenario: 4. A program started with "--kems ml-kem-1024" mints and seals to ML-KEM-1024 only
    Given a v6 program started with "--kems ml-kem-1024"
    When its post-quantum start-up has completed
    Then it mints no X-Wing key
    And a send to a peer that offers only an X-Wing key is refused, strict or not, naming "--kems"

  Scenario Outline: 5. "--kems" takes these lists
    When a v6 program is started with "--kems <list>"
    Then it <outcome>

    Examples:
      | list               | outcome                                              |
      | ml-kem-1024,x-wing | starts, preferring ML-KEM-1024                       |
      | x-wing,ml-kem-1024 | starts, preferring X-Wing                            |
      | ml-kem-1024        | starts, with ML-KEM-1024 only                        |
      | ml-kem-1024,xwing  | starts, reading "xwing" as "x-wing"                  |
      | x-wing             | does not start, and says a list must hold ml-kem-1024 |
      | ml-kem-768         | does not start, and names "ml-kem-768" and the values it accepts |

  Scenario: 6. A program says at start what it will send
    When a v6 program starts
    Then one log line names its posture, whether legacy encryption is allowed, and its KEMs

  # Start-up

  Scenario: 7. A program's first v6 start replaces its keyfile's enrollment
    Given a keyfile made by a v5 program
    When a v6 program starts with it for the first time
    Then the keyfile holds a new enrollment with an ML-DSA-65 key and the same access
    And the program runs on that enrollment

  Scenario: 8. A program's first v6 start records its grants in its keyfile
    Given an enrolled keyfile that records no grants
    When a v6 program has started with it once
    Then the keyfile records the enrollment's grants
    And its second start asks its atServer for no enrollment record

  Scenario Outline: 9. A program publishes the keys its peers seal to before it serves
    When a v6 <program> has started
    Then its Atsign publishes post-quantum keys at <namespaces>

    Examples:
      | program                                             | namespaces                 |
      | daemon for "pump", narrow                           | "pump.sshnp"               |
      | daemon for "pump", wide                             | "pump.sshnp" and "sshnp"   |
      | daemon for "pump", on a keyfile made from primary keys | "pump.sshnp" and "sshnp" |
      | relay enrolled for "sshrvd" and "relays.sshnp"      | "sshrvd" and "relays.sshnp" |
      | relay with access to every namespace, started with a collector Atsign | "sshrvd", "relays.sshnp" and "at_telemetry" |
      | client                                              | "sshnp" and "sshrvd"       |
      | policy service                                      | "sshnp"                    |

  Scenario Outline: 10. A program that cannot complete its post-quantum start-up does not start
    Given a v6 program for which <what went wrong>
    Then it does not start
    And it says <what it says>
    And it exits five seconds later

    Examples:
      | what went wrong                                             | what it says                                         |
      | post-quantum start-up has not completed after 30 seconds    | that its post-quantum start-up did not complete in time |
      | its keyfile cannot be written, so its enrollment is not replaced | that it could not write its keyfile              |
      | a key of scenario 9 is not published                        | which key it could not publish                       |

  # Client to daemon

  Scenario Outline: 11. A v6 client seals its session traffic to a v6 daemon's device key
    Given a v6 <daemon> daemon for "pump" on @d and a v6 <client> on @c
    When the client opens a session to "pump"
    Then its ping, latency ask, session request and ssh public key are sealed to @d's key at "pump.sshnp"
    And the session opens

    Examples:
      | daemon | client |
      | narrow | npt    |
      | wide   | npt    |
      | narrow | sshnp  |
      | wide   | sshnp  |

  Scenario Outline: 12. By default, a v6 client reaches a v5 daemon
    Given a v5 daemon for "pump" on @d and a v6 <client> on @c started by default
    When the client opens a session to "pump"
    Then its session request is sent with legacy encryption
    And it prints the went-legacy line for "pump" on @d
    And the session opens

    Examples:
      | client |
      | npt    |
      | sshnp  |

  Scenario: 12a. A v6 client says, without "-v", when a send went legacy
    Given a v6 client on @c started by default, without "-v"
    When it sends anything to a peer with legacy encryption
    Then it prints one line for that peer, naming it ("device "pump" on @d", "relay @r"), saying that it has no post-quantum key, so it has not been upgraded to v6, and that "--no-allow-legacy-encryption" refuses such sends
    And it prints that line once per peer, however many sends go to the peer
    And a send sealed to a post-quantum key prints no such line

  Scenario Outline: 12b. A v6 client whose keyfile a v6 program has already replaced still reaches a v5 daemon
    Given a keyfile on @c made by a v5 client, which a v6 <client> has started with once, so it holds a v6 enrollment
    And a <daemon> for "pump" on @d
    When the v6 <client> opens a session to "pump" by default
    Then the session opens, its session request sent with legacy encryption
    And it prints the went-legacy line for "pump" on @d

    Examples:
      | client | daemon                                                  |
      | npt    | v5.20.0 daemon                                          |
      | npt    | v5.20.0 daemon started with "--require-enrollment-signature" |
      | sshnp  | v5.20.0 daemon                                          |
      | npt    | v5.13.0 daemon                                          |

  Scenario: 13. By default, a v6 client reaches a v5 daemon whose Atsign has a v6 daemon beside it
    Given a v5 daemon for "pump" and a v6 wide daemon for "valve", both on @d, so @d publishes an Atsign-wide key
    And a v6 client on @c started by default
    When the client opens a session to "pump"
    Then its session request is sent with legacy encryption, not sealed to @d's Atsign-wide key
    And it prints the went-legacy line for "pump" on @d
    And the session opens

  Scenario Outline: 14. A strict v6 client stops at once on a v5 daemon and says how to reach it
    Given a v5 daemon for "pump" on @d and a v6 <client> on @c started with "--no-allow-legacy-encryption"
    When the client opens a session to "pump"
    Then it stops without waiting for an answer
    And it says that "pump" has no post-quantum key and that leaving out "--no-allow-legacy-encryption" allows the session

    Examples:
      | client |
      | npt    |
      | sshnp  |

  Scenario: 14a. A v6 client says why a strict daemon whose device name cannot carry a post-quantum key does not answer
    Given a v6 daemon for "logging" on @d started with "--no-allow-legacy-encryption", so @d publishes no key at "logging.sshnp"
    And a v6 client on @c started by default
    When the client opens a session to "logging"
    Then its session request is sent with legacy encryption, and the daemon does not answer it
    And the client's went-legacy line also says that a v6 daemon named "logging" cannot have a post-quantum key ("a device name may not be "logging", a label NoPorts keys use"), so it answers only while it allows legacy encryption, or once re-enrolled under another name
    And when no answer comes, the client stops at its usual timeout, repeating that reason

  Scenario: 14b. A v6 client reaches a daemon whose device name cannot carry a post-quantum key
    Given a v6 daemon for "logging" on @d started by default, so @d publishes no key at "logging.sshnp"
    And a v6 client on @c started by default
    When the client opens a session to "logging"
    Then its session request is sent with legacy encryption, and the daemon answers it
    And the session opens

  Scenario: 15. A v6 client signs its session requests with ML-DSA-65, strict or not
    Given a v6 client started with or without "--no-allow-legacy-encryption"
    When it sends a session request
    Then the request's enrollment signature is made with an ML-DSA-65 key

  # One Atsign for client and daemon

  Scenario: 16. A v6 client reaches a v6 daemon on its own Atsign
    Given a v6 client enrolled wide and a v6 daemon for "pump", both on @d
    When the client opens a session to "pump"
    Then its session request is sealed to @d's key at "pump.sshnp"
    And the session opens

  Scenario: 17. By default, a v6 client reaches a v5 daemon on its own Atsign
    Given a v6 client started by default and a v5 daemon for "pump", both on @d
    When the client opens a session to "pump"
    Then its session request is sent with legacy encryption
    And it prints the went-legacy line for "pump" on @d
    And the session opens

  Scenario: 18. A strict v6 client stops at once on a v5 daemon on its own Atsign
    Given a v6 client started with "--no-allow-legacy-encryption" and a v5 daemon for "pump", both on @d
    When the client opens a session to "pump"
    Then it stops at once with the words of scenario 14

  # Daemon answers

  Scenario: 19. A v6 daemon answers a legacy request with legacy encryption
    Given a v6 daemon for "pump" on @d started by default
    When a v5 client on @c sends it a session request
    Then its answer is sent with legacy encryption

  Scenario Outline: 20. A v6 daemon answers a post-quantum request with a post-quantum answer
    Given a v6 <daemon> daemon for "pump" on @d
    When a v6 client on @c, or on @d itself, sends it a session request sealed to its device key
    Then its answer is sealed to the key of the client's Atsign, pinned to "sshnp"

    Examples:
      | daemon |
      | narrow |
      | wide   |

  Scenario: 21. A v6 daemon with "--no-allow-legacy-encryption" does not answer a legacy request
    Given a v6 daemon for "pump" on @d started with "--no-allow-legacy-encryption"
    When a v5 client sends it session requests
    Then it sends no answer
    And it logs a warning naming the client at most once a minute

  # Relays

  Scenario Outline: 22. A v6 client's relay requests are post-quantum, under the names v5 relays read
    Given a v6 relay on @r and a v6 client on @c that uses the relay namespace "<namespace>"
    When the client sends the relay its <message>
    Then the message is sealed to @r's post-quantum key at "<namespace>"
    And the message's name is the one a v5 client sends

    Examples:
      | namespace    | message            |
      | sshrvd       | discovery ask      |
      | sshrvd       | port request       |
      | sshrvd       | auth modes message |
      | relays.sshnp | port request       |
      | relays.sshnp | auth modes message |

  Scenario Outline: 23. A v6 relay answers in the encryption the request came in
    Given a v6 relay on @r started by default
    When a <client> client asks it for ports in the relay namespace "<namespace>"
    Then its answer is <answer>

    Examples:
      | client | namespace    | answer                                     |
      | v5     | sshrvd       | sent with legacy encryption                |
      | v6     | sshrvd       | sealed to @c's post-quantum key at "sshrvd" |
      | v6     | relays.sshnp | sealed to @c's post-quantum key at "sshnp"  |

  Scenario: 24. A strict v6 client stops at once on a v5 relay
    Given a v5 relay on @r and a v6 client on @c started with "--no-allow-legacy-encryption"
    When the client asks the relay for ports
    Then it stops without waiting for an answer
    And it says that the relay has no post-quantum key and that leaving out "--no-allow-legacy-encryption" allows the session

  Scenario: 24a. By default, a v6 client reaches a v5 relay
    Given a v5 relay on @r and a v6 client on @c started by default
    When the client asks the relay for ports
    Then its request is sent with legacy encryption
    And it prints the went-legacy line for relay @r
    And it gets its ports

  # Policy services and events receivers

  Scenario Outline: 25. A v6 daemon's policy check is post-quantum both ways
    Given a v6 policy service on @p and a v6 <daemon> daemon for "pump" on @d
    When the daemon asks the policy service whether a client may connect
    Then the ask is sealed to @p's key at "sshnp"
    And the answer is sealed to @d's key at <answer key>

    Examples:
      | daemon | answer key   |
      | narrow | "pump.sshnp" |
      | wide   | "sshnp"      |

  Scenario: 26. A v6 policy service answers a v5 daemon with legacy encryption
    Given a v6 policy service on @p started by default
    When a v5 daemon asks it whether a client may connect
    Then its answer is sent with legacy encryption

  Scenario: 27. A v6 program's events are post-quantum
    Given a v6 events receiver on @e and a v6 daemon, relay or policy service that sends it events
    When the program sends an event
    Then the event is sealed to a post-quantum key of @e

  Scenario: 28. The npp commands and np_admin reach a v6 policy service
    Given a v6 policy service on @p
    When a v6 npp command or np_admin on @p asks it to change the policy
    Then the ask and its answer are post-quantum

  # Sends nobody asked for, while legacy is allowed

  Scenario: 29. By default, a daemon sends its device info and username legacy
    Given a v6 daemon started by default
    When it sends its device info and its username to a manager Atsign
    Then both are sent with legacy encryption

  Scenario: 30. With "--no-allow-legacy-encryption", a daemon sends its device info and username post-quantum or not at all
    Given a v6 daemon started with "--no-allow-legacy-encryption"
    When it sends its device info and its username to a manager Atsign, its own included
    Then both are sealed to the manager Atsign's key, pinned to "sshnp"
    And to a manager Atsign with no key there it sends neither, and logs a warning naming it

  Scenario: 31. By default, a v6 policy service, np_admin or npp command writes its own Atsign's records and the events config legacy
    Given a v6 policy service, np_admin or npp command on @p started by default
    When it writes its policy log, its heartbeat record, its user groups or its policy rules on @p, or the events config for a daemon
    Then each is written with legacy encryption

  Scenario: 32. With "--no-allow-legacy-encryption", a v6 policy service, np_admin or npp command writes those records post-quantum
    Given a v6 policy service, np_admin or npp command on @p started with "--no-allow-legacy-encryption"
    When it writes any record of scenario 31
    Then it is written with post-quantum encryption

  # End to end, against the released v5.20.0

  Scenario: 33. A v6 npt opens a session by default to a v5.20.0 daemon that requires enrollment signatures
    Given a v6 npt started by default and a v5.20.0 daemon started with "--require-enrollment-signature"
    When the client opens a session
    Then the session opens and carries data
    And the client prints the went-legacy line for the daemon

  Scenario: 34. A v5.20.0 npt opens a session to a v6 daemon started by default
    Given a v5.20.0 npt and a v6 daemon started by default
    When the client opens a session
    Then the session opens and carries data

  Scenario: 35. A strict v6 npt tells the user how to reach a v5.20.0 daemon
    Given a v6 npt started with "--no-allow-legacy-encryption" and a v5.20.0 daemon
    When the client opens a session
    Then it stops at once with the words of scenario 14

  # The desktop app (second PR)

  Scenario: 36. The desktop app refuses a v5 daemon while "Allow legacy encryption" is off
    Given the desktop app with "Allow legacy encryption" off
    When a profile connects to a v5 daemon
    Then the connection stops at once
    And the app says that turning on "Allow legacy encryption" allows it

  Scenario: 37. The desktop app reaches a v5 daemon while "Allow legacy encryption" is on
    Given the desktop app with "Allow legacy encryption" on
    When a profile connects to a v5 daemon
    Then the connection opens

  Scenario: 38. The desktop app's KEM setting is the "--kems" list
    Given the desktop app with its KEMs left at "ml-kem-1024,x-wing"
    When it has started
    Then it holds the keys of scenario 3

  # Enrolling and approving

  Scenario Outline: 39. The enrolling commands run at the post-quantum posture unless told otherwise
    When <command> is run without "--posture"
    Then it runs at posture pqActive

    Examples:
      | command                                          |
      | at_activate onboard                              |
      | at_activate enroll                               |
      | at_activate approve                              |
      | at_activate interactive                          |
      | any other at_activate command taking "--posture" |
      | noports activate, first activation               |
      | noports activate, enroll                         |
      | noports issue-keys                               |

  Scenario Outline: 40. A keyfile for a C or Arduino daemon is enrolled at the legacy posture
    When <command> is run with "--posture legacy"
    Then the keyfile it writes authenticates with an RSA key
    And a C daemon, an Arduino daemon or a v5 program can use it

    Examples:
      | command            |
      | at_activate enroll |
      | noports activate   |

  Scenario Outline: 41. The enrolling commands take "--kems"
    When <command> is run with "--kems ml-kem-1024"
    Then the enrollment it requests advertises an ML-KEM-1024 key and no X-Wing key
    And "--kems" is checked as in scenario 5

    Examples:
      | command                            |
      | at_activate onboard                |
      | at_activate enroll                 |
      | noports activate, first activation |
      | noports activate, enroll           |

  Scenario Outline: 41a. An approving command seals what it conveys by "--kems"
    When <command> is run with "--kems ml-kem-1024"
    Then it runs with ML-KEM-1024 as its only KEM, as a program of scenario 4 does

    Examples:
      | command                 |
      | at_activate approve     |
      | at_activate interactive |
      | noports issue-keys      |

  Scenario: 42. An approval conveys the Atsign's keys to the new enrollment
    Given a v6 keyfile of @c that holds the private half of @c's key at "sshnp"
    And a new enrollment of @c granted "sshnp", requested with a v6 enrolling command
    When it is approved from that keyfile with a v6 enrolling command
    Then the new keyfile holds that private half before its program first starts
    And its first session opens with no other program of @c running

  Scenario: 43. A program that does not hold a key's private half says what to do, and starts
    Given @c publishes a key at "sshnp" whose private half this program's keyfile does not hold
    When the program starts
    Then it warns, naming the key, that it cannot open what peers seal there
      until a program on a keyfile of @c that holds the key shares it, and to
      start one and then restart
    And the warning names the upgrade guide
    And it starts

  # The conveyor

  Scenario: 44. The conveyor publishes the keys NoPorts clients need when nobody has
    Given no program of @c has run v6
    And a keyfile of @c with read-write access to "sshnp" and "sshrvd"
    When "at_activate conveyor" starts on that keyfile
    Then @c publishes post-quantum keys at "sshnp" and "sshrvd", minted with the KEMs of scenario 3
    And it prints, for each, that it minted the key
    And it prints that other keyfiles of @c can now start NoPorts v6, and to keep it running until each has run v6 once

  Scenario: 45. The conveyor asks for a key it does not hold, and says what it is waiting for
    Given @c publishes a key at "sshnp" whose private half the conveyor's keyfile does not hold
    When "at_activate conveyor" starts on that keyfile
    Then it asks @c's other enrollments for that private half, and asks again every 60 seconds
    And it prints that it is waiting for "sshnp", and to run any NoPorts v6 client on the keyfile that first ran v6
    And it does not print that other keyfiles can start
    When a program on a keyfile that holds the key has run
    Then the conveyor holds the private half and prints that other keyfiles of @c can now start NoPorts v6

  Scenario: 46. A keyfile's first v6 session opens while the conveyor runs
    Given a conveyor of @c that has printed that other keyfiles can start
    And another keyfile of @c, granted "sshnp" and "sshrvd", that has never run v6
    When a v6 client starts on that keyfile, with no other program of @c running
    Then the conveyor sends that keyfile the private halves of @c's keys at "sshnp" and "sshrvd"
    And the conveyor prints which enrollment it answered, and for which key
    And the client's first session opens

  Scenario Outline: 47. The conveyor does not start on a keyfile that could not answer
    Given a keyfile of @c whose enrollment has <access>
    When "at_activate conveyor" starts on that keyfile
    Then it exits with status 1, saying it needs read-write access to "sshnp" and "sshrvd"
    And @c publishes no key

    Examples:
      | access                                  |
      | read-write "sshnp" only                 |
      | read-only "sshnp" and "sshrvd"          |
      | read-write "pump.sshnp" only            |

  Scenario: 48. The conveyor approves nothing
    Given a running conveyor of @c on a keyfile that may approve enrollments
    When an enrollment request for @c arrives
    Then the request stays pending

  Scenario: 49. The conveyor answers only enrollments of its own Atsign that have access to the key
    Given a running conveyor of @c that holds @c's key at "sshnp"
    When an enrollment of @c with no access to "sshnp" asks for that private half
    Then the conveyor sends it nothing

  Scenario: 50. The conveyor stops when interrupted
    Given a running conveyor
    When it receives an interrupt or a termination signal
    Then it exits with status 0

  Scenario: 51. The conveyor tries again when it cannot reach the atServer that holds its keyfile's grants
    Given a keyfile of @c that records no grants, whose enrollment has read-write access to "sshnp" and "sshrvd"
    And @c's atServer cannot be reached for the conveyor's first two tries
    When "at_activate conveyor" starts on that keyfile
    Then it says on stderr, after each of those tries, that it will try again in 3 seconds
    And at its third try it reads the keyfile's grants and carries on as scenario 44 describes
    And it prints that other keyfiles of @c can now start NoPorts v6

  Scenario: 52. The conveyor makes no more tries to read its keyfile's grants than "--mca" allows
    Given a keyfile of @c that records no grants
    And @c's atServer is never reached
    When "at_activate conveyor" starts on that keyfile with "--mca 2"
    Then it makes two tries to read the keyfile's grants
    And it exits with status 1
    And it opens no client and writes nothing

  Scenario: 53. The conveyor does not try again when the atServer refuses its keyfile's credential
    Given a keyfile of @c that records no grants, whose enrollment @c's atServer has revoked
    When "at_activate conveyor" starts on that keyfile
    Then it makes one try
    And it exits with status 1, saying the atServer refused the keys

  Scenario: 54. The conveyor stops when interrupted while it waits to try again
    Given a conveyor of @c that has said it will try again to reach @c's atServer
    When it receives an interrupt or a termination signal
    Then it exits with status 0
    And it makes no further try

  Scenario: 55. The conveyor does not try again when the atDirectory has no atServer for its Atsign
    Given a keyfile of @c that records no grants
    And the atDirectory has no atServer for @c
    When "at_activate conveyor" starts on that keyfile
    Then it makes one try
    And it exits with status 1
