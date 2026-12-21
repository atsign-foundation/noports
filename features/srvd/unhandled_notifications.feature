Feature: srvd leaves alone a notification that is not one of its requests

  A relay listens for every key in the relay namespaces, so it also
  receives notifications that are not requests to it: other programs'
  traffic on its own Atsign, and anything another Atsign chooses to send.
  It decides what a notification is from its key before it looks at
  anything else.

  Races: a notification the relay leaves alone takes no session lock and
  starts nothing, so it cannot interleave with a session.
  Replay, forgery, impersonation: the relay acts on none of these
  notifications, whoever sent them and however often.
  DoS: any Atsign can send a relay a key it does not serve. For each, the
  relay's handler reads the key and logs one warning, which a relay at its
  default log level does not print, and does nothing else.

  Scenario: The relay leaves alone a key that names no request it serves
    Given a v6 relay
    When a notification arrives in a namespace it serves whose key names no request the relay handles, with or without a value
    Then the relay logs one warning naming the key and its sender, with no stack trace
    And it starts no session and sends no reply
    And it serves the next request

  Scenario: The relay refuses a request that has no content
    Given a v6 relay
    When a "request_ports" notification arrives with no value
    Then the relay logs one warning naming the key and its sender, with no stack trace
    And it starts no session and sends no reply
    And it serves the next request

  Scenario: The relay leaves alone a request in a namespace it does not serve
    Given a v6 relay that serves only "sshrvd"
    When a "request_ports" notification arrives in "relays.sshnp"
    Then the relay logs one warning naming the key and its sender, and nothing louder
    And it starts no session and sends no reply
