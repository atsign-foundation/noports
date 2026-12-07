Feature: sshnpd starts no reverse ssh session

  A v6 sshnpd opens ssh sessions only through a relay. It no longer runs ssh
  itself to reach a client, which is what a client run with --legacy-daemon
  asked for, from v4.0.0 to v5.0.x, to reach a v3 daemon. The Dart and C
  daemons behave the same; the Arduino daemon serves no ssh request.

  Races, replay, forgery, impersonation: neither request starts or changes
  anything, whoever sends it and however often.
  DoS: any Atsign that can notify the daemon can send the original request,
  which costs one read and one log line. Only an authorized client's
  "ssh_request" gets as far as being read, after the checks every request
  gets, and that client can already open sessions.

  Scenario: The daemon ignores the original reverse ssh request
    Given a v6 daemon
    When a client sends it a "privatekey" and then an "sshd" request
    Then the daemon reads neither as a request, starts no session and sends no reply

  Scenario: The daemon serves no ssh_request that is not for a direct session
    Given a v6 daemon
    When a client sends it an "ssh_request" with "direct" false
    Then the daemon starts no session and sends no reply
    And it serves the next direct request
