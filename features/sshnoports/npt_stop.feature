Feature: npt's exit code says when it was asked to stop

  npt keeps a tunnel open until it is asked to stop: Ctrl-C in a terminal
  (SIGINT), or SIGTERM from systemd, docker stop or kill. A requested stop is
  not a failure. npt tidies up and then exits 0 on SIGTERM and 130 on SIGINT,
  so systemd records a clean stop and a shell script can tell that npt was
  interrupted. It does the same wherever it runs: on Linux, macOS and
  Windows, as process 1 of a container, and whatever signal settings it was
  started with. An npt that fails still exits 1, and so does a stop whose
  tidying fails.

  Races: npt tidies up and exits in one step, so a second signal cannot
  change how it ends.
  Replay, forgery, impersonation: a signal carries nothing, and only the
  user npt runs as, or root, can send one; both can already stop it.
  DoS: stopping npt is what the sender is allowed to do.

  Scenario: npt sent SIGTERM tidies up and exits 0
    Given npt is running
    When it is sent SIGTERM
    Then it removes its temporary files
    And it exits with code 0

  Scenario: npt sent SIGINT tidies up and exits 130
    Given npt is running
    When it is sent SIGINT
    Then it removes its temporary files
    And it exits with code 130

  Scenario: A script's next command does not run after Ctrl-C stops npt
    Given a shell script that runs "npt && another command"
    When Ctrl-C is pressed while npt is running
    Then the script does not run the other command
