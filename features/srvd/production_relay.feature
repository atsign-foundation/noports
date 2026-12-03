# Words:
#   production relay  a relay started inside the test job from the image that the
#                     tag atsigncompany/srvd:latest names when the job starts,
#                     which is the image the production relay hosts run. It is
#                     named by digest and runs the srvd the image holds. It
#                     is never a relay that is in service.
#   branch X          X built from the checkout under test
#   released X        X from the `v` release GitHub marks Latest when the job
#                     starts
#   earlier X         X from an earlier release that the relay pack's version
#                     lists name: v5.13.0 and v5.14.13 today
#   default auth      the client is given no --relay-auth-mode flag
#   pqActive keys     keys enrolled with `at_activate enroll --posture pqActive`;
#                     the keyfile holds an ML-DSA-65 client data signing key and
#                     the enrolment's published signing-key record offers it
#   session works     npt prints a local port, and `ssh -p <port>` through it runs a
#                     command on the daemon's host and exits 0
#
# Scenarios 1 to 6, 10 and 14 are new. 7 to 9 restate what tests/npe2e
# relay_tests runs today; 9 also tightens its check. 11 to 15 are about naming
# what the job tests.

Feature: Sessions through the production relay and through the branch relay

  The end-to-end tests run sessions against two relays: the one built from the
  branch, and the production relay. Each of daemon, client and relay is held at
  its released (or production) build in turn while the others come from the
  branch, so a change in any one of them that stops sessions with what is
  already deployed turns a pull request red. One scenario runs both relays with
  pqActive keys on both sides, whose relay authentication is several times the
  size of any other.

  Everything runs inside the test job, on the virtual environment. No program
  under test is given the production atDirectory or a production relay's atSign.

  Not in this feature:
    one side pqActive   A session in which only one side's keys are pqActive.
                        It is followed up apart from the relays.
    C daemon, pqActive  The C daemon signs relay authentication with RSA-2048
                        and refuses requests signed with ML-DSA, so scenario 10
                        has a Dart daemon only.
    Arduino daemon      No container rig exists for it.

  Threats (each is a scenario below, or one line saying why it does not arise):
    race           One job resolves the production relay's image and the
                   released version once each and runs them by digest and by
                   tag, so a promotion or a release that lands while the job
                   runs cannot mix two builds in it (scenarios 11, 12 and 14).
                   Each job has its own virtual environment and its own Docker
                   daemon, so no two runs share a relay atSign or an image tag;
                   a run on a shared machine names its branch images with a tag
                   of its own (NPE2E_CURRENT_IMAGE_TAG). Programs from the
                   branch and from a release share one atSign's keys in a run,
                   and the pack's first session, a branch client's, uses them
                   before any other, so every scenario with a released program
                   already runs after the branch has written to that atSign's
                   atServer. Scenario 10 keeps to atSigns of its own, so what a
                   pqActive enrolment writes reaches no other scenario.
    replay         The tests add no challenge, nonce or token of their own. An
                   older image put back behind the tag is the forgery line.
    dos            The registry, GitHub's release list and the production relay
                   are things the job waits on. Each lookup, the relay's start
                   and every session are bounded, and the job fails when a
                   bound is hit (scenario 13). Scenario 10 sends a relay
                   authentication response of about 11 KB, which a relay must
                   read whole before it has verified anything; the limit on
                   that read belongs to the relay's own tests.
    forgery        "This image is what production runs" is the registry tag's
                   word, and "this is the Latest release" is GitHub's. Whoever
                   can move either also moves what the production relay hosts
                   run or what users download, so they already hold more than a
                   check here would deny them. Nothing is built.
    impersonation  The production relay runs as a virtual-environment atSign
                   with keys enrolled for the run. It never holds a production
                   atSign's keys (scenario 15).

  Background:
    Given a virtual environment (an atDirectory and its atServers) started inside the job
    And a daemon atSign, a client atSign and one relay atSign per relay, all from that environment
    And the keys of each of those atSigns are enrolled for the run by the branch's `at_activate`, with no `--posture` flag
    And the client atSign is the daemon's manager

  # ---------------------------------------------------------------------------
  # The production relay with both ends from the branch: every mode
  # ---------------------------------------------------------------------------

  # 1
  Scenario Outline: A branch client and a branch daemon open a session through the production relay (<mode>)
    Given the production relay is running <relay flags>
    And a branch Dart daemon is running
    When the branch client runs `npt -r <the production relay's atSign> --remote-port 22 --exit-when-connected` <client flags>
    Then the session works
    And the production relay's own log records that session's port request

    Examples:
      | mode                       | client flags                        | relay flags   |
      | default auth, normal ports | with no relay flags                 | with no flags |
      | ESCR auth, normal ports    | with `--relay-auth-mode escr`       | with no flags |
      | ESCR auth, port 443        | with `--relay-auth-mode escr --443` | with `--443`  |
      | default auth, relay on 443 | with no relay flags                 | with `--443`  |

  # 2
  Scenario Outline: A branch client and a branch C daemon open a session through the production relay (<mode>)
    Given the production relay is running with no flags
    And a branch C daemon is running
    When the branch client runs `npt -r <the production relay's atSign> --remote-port 22 --exit-when-connected` <client flags>
    Then the session works
    And the production relay's own log records that session's port request

    Examples:
      | mode                       | client flags                  |
      | default auth, normal ports | with no relay flags           |
      | ESCR auth, normal ports    | with `--relay-auth-mode escr` |

  # 3
  Scenario: sshnp from the branch opens a session through the production relay
    Given the production relay is running with no flags
    And a branch Dart daemon is running
    When the branch client runs `sshnp -r <the production relay's atSign> -x` and then the ssh command sshnp prints, with a command to run on the daemon's host
    Then the command's output comes back and ssh exits 0
    And the production relay's own log records that session's port request

  # ---------------------------------------------------------------------------
  # The production relay with one end held at its released build: default mode
  # ---------------------------------------------------------------------------

  # 4
  Scenario: A branch client reaches a released daemon through the production relay
    Given the production relay is running with no flags
    And a released Dart daemon is running
    When the branch client runs `npt -r <the production relay's atSign> --remote-port 22 --exit-when-connected`
    Then the session works

  # 5
  Scenario: A released client reaches a branch daemon through the production relay
    Given the production relay is running with no flags
    And a branch Dart daemon is running
    When the released client runs `npt -r <the production relay's atSign> --remote-port 22 --exit-when-connected`
    Then the session works

  # 6. A control, not a test of the branch: no program in the session is built
  # from the checkout. Its keys are still the ones the branch's `at_activate`
  # enrolled (Background), on atSigns the other scenarios share.
  Scenario: Control: a released client reaches a released daemon through the production relay
    Given the production relay is running with no flags
    And a released Dart daemon is running
    When the released client runs `npt -r <the production relay's atSign> --remote-port 22 --exit-when-connected`
    Then the session works
    And the job's report names the client, daemon and relay build of every result, so this one's failure reads as the production relay, the rig or the enrolled keys

  # ---------------------------------------------------------------------------
  # The branch relay (run today by tests/npe2e relay_tests; restated so the two
  # relays sit in one specification)
  # ---------------------------------------------------------------------------

  # 7 and 8 restate four of the five cases the relay pack runs today, for each
  # earlier release in its lists. The fifth case is scenario 9. The pack also
  # runs earlier relays (v5.10.0 and v5.14.13) with branch programs; those are
  # not restated here.

  # 7
  Scenario Outline: An earlier client and an earlier daemon open a session through the branch relay (<mode>)
    Given the branch relay is running <relay flags>
    And an earlier Dart daemon is running
    When the earlier client runs `npt -r <the branch relay's atSign> --remote-port 22 --exit-when-connected` <client flags>
    Then the session works

    Examples:
      | mode                       | client flags                        | relay flags   |
      | default auth, normal ports | with no relay flags                 | with no flags |
      | ESCR auth, normal ports    | with `--relay-auth-mode escr`       | with no flags |
      | ESCR auth, port 443        | with `--relay-auth-mode escr --443` | with `--443`  |
      | default auth, relay on 443 | with no relay flags                 | with `--443`  |

  # 8. Run for each of the four modes of scenario 7.
  Scenario Outline: The <client build> client and the <daemon build> daemon open a session through the branch relay
    Given the branch relay is running
    And the <daemon build> Dart daemon is running
    When the <client build> client runs `npt -r <the branch relay's atSign> --remote-port 22 --exit-when-connected`
    Then the session works

    Examples:
      | client build | daemon build |
      | branch       | earlier      |
      | earlier      | branch       |
      | branch       | branch       |

  # 9. Today's check accepts any non-zero exit, its 90-second time limit
  # included. The Thens below are what it should check, so agreeing this
  # scenario changes that check.
  Scenario: A client that uses only port 443 is refused by a branch relay that is not in 443 mode
    Given the branch relay is running with no flags
    And a branch Dart daemon is running
    When the branch client runs `npt -r <the branch relay's atSign> --remote-port 22 --exit-when-connected --relay-auth-mode escr --443`
    Then npt exits non-zero before its time limit and prints no local port
    And the relay's log says the client requested port 443 and this relay is not bound to port 443

  # ---------------------------------------------------------------------------
  # Keys whose relay authentication is large
  # ---------------------------------------------------------------------------

  # 10. The production rows test the relay users reach; the branch rows say
  # which party changed when a production row is red. No program's log names
  # the algorithm a response was signed with, so the Given checks the keyfile
  # and the published record, and the last Then checks the mode, read from the
  # relay's log.
  Scenario Outline: A branch client and a branch daemon with pqActive keys open a session through the <relay> relay (<mode>)
    Given a second client atSign and a second daemon atSign from the virtual environment, used by no other scenario
    And both are enrolled by the branch's `at_activate enroll --posture pqActive`
    And each keyfile holds an ML-DSA-65 client data signing key, and each enrolment's published signing-key record offers it
    And the second client atSign is the second daemon atSign's manager
    And the <relay> relay is running <relay flags>
    And a branch Dart daemon is running with the second daemon atSign's keys
    When the branch client, with the second client atSign's keys, runs `npt -r <the relay's atSign> --remote-port 22 --exit-when-connected` <client flags>
    Then the session works
    And the <relay> relay's own log records that session's port request
    And each side of that session authenticated to the relay with ESCR

    Examples:
      | relay      | mode                    | client flags                        | relay flags   |
      | production | ESCR auth, normal ports | with `--relay-auth-mode escr`       | with no flags |
      | production | ESCR auth, port 443     | with `--relay-auth-mode escr --443` | with `--443`  |
      | branch     | ESCR auth, normal ports | with `--relay-auth-mode escr`       | with no flags |
      | branch     | ESCR auth, port 443     | with `--relay-auth-mode escr --443` | with `--443`  |

  # ---------------------------------------------------------------------------
  # Naming what the job tests
  # ---------------------------------------------------------------------------

  # 11
  Scenario: The job names the production relay by digest before any session starts
    Given `atsigncompany/srvd:latest`, the tag the production relay hosts follow, names an image
    When the job starts
    Then it resolves that tag to a digest once
    And it prints the tag, the digest and the time in the job's summary
    And it prints the digest `atsigncompany/srvd:prod` names beside it, and marks the summary when the two differ, without failing
    And every production relay container in the job runs the image with the digest of `latest`, pulled by digest
    And the job never builds a stand-in when that pull fails

  # 12
  @race
  Scenario: The first run after a promotion tests the newly promoted image
    Given a run that used the production relay with digest A
    And a promotion has since moved the tag to digest B
    When the next run starts, on any pull request or on trunk
    Then its production relay has digest B
    And its summary shows B, so a result that changed between two runs of one commit can be traced to the promotion

  # 13
  @dos
  Scenario Outline: A run cannot identify what it is to test
    Given <what is missing>
    When the job starts
    Then the job fails within its time limit, naming what it could not resolve
    And no scenario that needs it is reported as passed or skipped

    Examples:
      | what is missing                                                             |
      | the registry does not answer                                                |
      | the tag names no image for the runner's platform                            |
      | GitHub does not answer, or the release it marks Latest is not a `v` release |

  # 14
  Scenario: The job names the released version before any session starts
    Given GitHub marks one `v` release of this repository Latest
    When the job starts
    Then it resolves that release's tag once
    And it prints the tag in the job's summary, beside the production relay's digest
    And every released client and released daemon in the job is built from that tag's release

  # 15
  @impersonation
  Scenario: The production relay runs only inside the test environment
    Given the job has resolved the production relay
    When it starts the production relay
    Then the relay is given the virtual environment's atDirectory and a relay atSign from that environment, with keys enrolled for this run
    And no container in the job is given the production atDirectory or a production relay's atSign
