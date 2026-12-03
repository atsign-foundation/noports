Feature: policy_tests runs the newest released client against the current daemons

  The policy pack in CI ran only the client built from the checkout, so a
  change to a daemon was never checked against the client people have
  installed. Two more policy jobs run the client from the full release with
  the highest version whose tag matches ^v[0-9]+\.[0-9]+\.[0-9]+$, skipping
  drafts and pre-releases, one against the current Dart daemon and one
  against the current C daemon. The five daemon jobs are unchanged and still
  run the current client. A job's name cannot carry a version resolved inside
  it, so these two are named for the released client and the job summary
  names the version.

  Races: each of the two jobs resolves the version itself, so a release
  landing between their resolve steps makes them test different clients; both
  are full releases, each job's summary names its own, and a re-run resolves
  again. Inside a job the policy tests still run one at a time.
  Replay: none added; each job enrols its own APKAM keys in its own virtual
  environment and revokes them when it ends, and the resolve step sends only
  a read of the releases list.
  DoS: one authenticated API call per job, bounded by the step's timeout; a
  failed or empty lookup fails the job, naming why, and the other jobs run on.
  A release published before its Linux archive turns these two jobs red until
  the archive is uploaded, which only someone who can publish a release can
  cause.
  Forgery: the client archive comes over HTTPS from this repository's
  releases, as the core and relay packs' released clients do; whoever can
  replace it can already edit this workflow. A tag that does not match the
  pattern is never chosen, and the chosen tag is checked again and reaches the
  pack through the environment, never as workflow text inside a script.
  Impersonation: none; the released client signs in as the same client atSign
  with keys enrolled by the current at_activate in the job's own virtual
  environment, and the resolver reads the same repository the pack downloads
  from.

  @race
  Scenario Outline: A released-client job runs one npp test and one npp_atserver test against a current daemon
    Given the newest full v release is v5.20.0
    When the policy job "<job>" runs
    Then it runs npp_test with client d:v5.20.0, daemon <daemon> and policy service d:current
    And it runs npp_atserver_test with client d:v5.20.0, daemon <daemon> and policy service d:v5.13.0
    And it plans no other test
    And its job summary names v5.20.0 as the released client
    And its artifact is named "npe2e_policy_tests_<shard>_artifacts"

    Examples:
      | job                                              | daemon    | shard                     |
      | npe2e (policy_tests, released client, d:current) | d:current | released-client-d-current |
      | npe2e (policy_tests, released client, c:current) | c:current | released-client-c-current |

  Scenario: The resolver picks the highest full v release
    Given the releases list, newest first, is
      | tag     | draft | pre-release |
      | v5.22.0 | yes   | no          |
      | v5.21.0 | no    | yes         |
      | v5.18.3 | no    | no          |
      | r5.20.0 | no    | no          |
      | v5.20.0 | no    | no          |
      | c1.2.1  | no    | no          |
    When a released-client job resolves the released client
    Then it runs client d:v5.20.0

  @forgery
  Scenario Outline: A release tag that is not a plain version is never chosen
    Given the newest full release is tagged "<tag>" and the next is v5.20.0
    When a released-client job resolves the released client
    Then it runs client d:v5.20.0
    And no step's script or command line contains "<tag>"

    Examples:
      | tag          |
      | v5.21.0$(id) |
      | v5.21.0;id   |
      | v5.21.0`id`  |

  @dos
  Scenario Outline: A failed lookup fails the job, naming why
    Given <failure>
    When a released-client job resolves the released client
    Then the job fails at the resolve step with an error naming <cause>
    And no policy test runs in that job
    And the other policy jobs run as before

    Examples:
      | failure                                            | cause                            |
      | the releases API refuses the request               | the API's answer                 |
      | no full v release is among the newest 100 releases | that no full v release was found |
