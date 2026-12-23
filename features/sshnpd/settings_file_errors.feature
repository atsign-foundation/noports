Feature: sshnpd says what is wrong with its settings file

  sshnpd reads its settings from a YAML file, /etc/noports/sshnpd.yaml on a
  deb or rpm install. When the file cannot be used, sshnpd exits with status
  78 and says where the mistake is. `atsc services` reads the same file,
  refuses a value sshnpd would refuse and says the same about it.

  The message names the file. For a file that is not valid YAML it gives the
  line and the column the parser stopped at, which is at or after the
  mistake. For a setting it gives the setting's key in the file, such as
  /ssh/sshd-port, and what is allowed there.

  Races: the file is read once, when the program starts.
  Replay: nothing here is received from another party.
  DoS: a file that cannot be used stops the daemon, as before; writing the
  file needs root already.
  Forgery and impersonation: no Atsign acts here; the file is root's.

  Scenario: A settings file that is not valid YAML
    Given a settings file that is not valid YAML
    When sshnpd starts
    Then it exits with status 78
    And its error names the file, the line and the column
    And its error contains no text from the file

  Scenario Outline: A setting whose value is of the wrong type
    Given a settings file in which <key> is <value>
    When sshnpd starts
    Then it exits with status 78
    And its error names <key> and says what is allowed there
    And its error does not contain the value

    Examples:
      | key                 | value                    |
      | /atsign/passphrase  | a number                 |
      | /atsign/passphrase  | true                     |
      | /atsign/passphrase  | a list                   |
      | /ssh/sshd-port      | text                     |
      | /access/managers    | a list holding a number  |
      | /access/managers    | a map                    |

  Scenario Outline: A setting of the right type whose value is not allowed
    Given a settings file in which <key> has a value that is not allowed
    When sshnpd starts
    Then it exits with status 78
    And its error names <key>
    And its error may show the value

    Examples:
      | key                |
      | /atsign/root       |
      | /runtime/kems      |
      | /access/permitopen |

  Scenario Outline: sshnpd prints what stopped it, not its usage text
    Given <mistake>
    When sshnpd starts
    Then it prints the error and "Run sshnpd --help for usage."
    And it does not print its usage text

    Examples:
      | mistake                           |
      | a settings file sshnpd cannot use |
      | a mistake on the command line     |

  Scenario: sshnpd and atsc services say the same
    Given a settings file with mistakes in its values
    When sshnpd starts
    And atsc services reads the file
    Then both give the same message

  Scenario: atsc services takes a file that names nobody to serve
    Given a settings file naming no manager and no policy Atsign
    When atsc services reads the file
    Then it takes the file

  Scenario Outline: A broken settings file does not stop the options that need none
    Given a settings file that is not valid YAML
    When sshnpd is run with <option>
    Then <option> does what it does with a valid file

    Examples:
      | option    |
      | --help    |
      | --version |
      | --doctor  |
