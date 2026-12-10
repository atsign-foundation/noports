Feature: sshnpd learns its event logging config without waiting at start

  A daemon with a policy Atsign logs session events only once it holds the
  event logging config its policy service shares with it. It fetches that
  config when it starts and whenever its atServer tells it the policy service
  has shared one, and starting never waits for it. The C daemon and the
  Arduino daemon log no events and are not part of this feature.

  Races: the fetch at start, the fetch a notification triggers and the retry
  can overlap; each only reads the policy service's record, so the worst case
  is one fetch too many. Nothing fetches or writes the config after stop().
  Replay, forgery, impersonation: a notification only triggers a fetch of the
  policy Atsign's record, and its own value is never read. The fetch may be
  answered from the copy the daemon's atServer keeps of that record, which
  only the policy Atsign can write, since the atServer refuses a notification
  of a key from anyone but the key's owner. Only the policy Atsign's record is
  fetched.
  DoS: a notification costs one fetch; only the policy Atsign's namespace is
  subscribed, and it already decides every session. A policy service that
  never shares costs one fetch and one ask in each policy cycle.

  Scenario: The daemon starts without waiting for its event logging config
    Given a daemon with a policy Atsign whose policy service has shared no event logging config
    When the daemon starts
    Then it is running before any fetch of the config has finished
    And its heartbeat asks for the config

  Scenario: The daemon finds a config shared in an earlier run
    Given a daemon with a policy Atsign and an event logging config its policy service shared before it started
    When the daemon starts
    Then it holds that config from its first fetch
    And its first heartbeat still asks for the config, so that a policy service started since shares it again

  Scenario: The daemon fetches the config when its atServer says it has been shared
    Given a running daemon with a policy Atsign and no event logging config
    When its policy service shares the config
    Then the daemon holds the config as soon as its atServer has notified it of the share

  Scenario: A device-named daemon fetches its own device's config when its atServer says it has been shared
    Given a running daemon whose enrollment names only its own device, with a policy Atsign and no event logging config
    When its policy service shares the config for that device
    Then the daemon holds the config as soon as its atServer has notified it of the share

  Scenario: The daemon retries once when no notification comes
    Given a running daemon with a policy Atsign and no event logging config
    And a policy service on the daemon's own Atsign, whose share brings no notification
    When 5 seconds have passed since the fetch at start found none
    Then the daemon fetches the config once more and holds it

  Scenario: The daemon keeps asking a policy service that never shares
    Given a daemon with a policy Atsign whose policy service never shares a config
    When the daemon runs through two policy cycles
    Then it has said once that it has no event logging config
    And each heartbeat asked for one
    And its sessions run without events

  Scenario: A stopped daemon fetches no config
    Given a daemon with a policy Atsign, no event logging config and its retry pending
    When the daemon is stopped
    Then it fetches no config afterwards, holds none, and leaves no timer running

  Scenario: The daemon reads the config only from its policy Atsign's record
    Given a running daemon with a policy Atsign and no event logging config
    When a notification of an event logging config arrives whose value differs from the policy Atsign's record
    Then the daemon holds what the record says, or none when there is no record
