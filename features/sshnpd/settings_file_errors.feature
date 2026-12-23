Feature: sshnpd says what is wrong with its settings file

  sshnpd reads its settings from a YAML file, /etc/noports/sshnpd.yaml on a
  deb or rpm install. When the file cannot be used, sshnpd exits with status
  78 and says where the mistake is. `atsc services` reads the same file,
  refuses a value sshnpd would refuse and says the same about it.

  The message names the file. For a file that is not valid YAML it gives the
  line and the column the parser stopped at, which is at or after the
  mistake. For a setting it gives the setting's key in the file, such as
  /ssh/sshd-port, and what is allowed there, and repeats no value read from
  the file.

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

  Scenario Outline: A settings file of a kind sshnpd does not take
    Given <file>
    When sshnpd starts
    Then it exits with status 78
    And its error <says>
    And its error contains no text from the file

    Examples:
      | file                                              | says                                 |
      | a file whose name ends in none of .yaml .yml .json | names the file and those endings     |
      | a .json file which is not valid JSON              | names the file and the character     |

  Scenario Outline: A setting whose value is of the wrong type or is not allowed
    Given a settings file in which <key> is <value>
    When sshnpd starts
    Then it exits with status 78
    And its error names <key> and says what is allowed there
    And its error does not contain the value

    Examples:
      | key                         | value                                |
      | /atsign/passphrase          | a number                             |
      | /atsign/passphrase          | true                                 |
      | /atsign/passphrase          | a list                               |
      | /atsign/root                | a list                               |
      | /atsign/root                | not a host or host:port              |
      | /atsign/atsign              | not an Atsign                        |
      | /ssh/sshd-port              | text                                 |
      | /ssh/publickey-permissions  | holding a newline                    |
      | /access/managers            | a list holding a number              |
      | /access/managers            | a map                                |
      | /access/managers            | a list holding what is not an Atsign |
      | /access/policy              | not an Atsign                        |
      | /access/permitopen          | an entry that can never permit       |
      | /access/permitopen          | an entry holding a space             |
      | /atsign/root                | holding a space                      |
      | /runtime/kems               | a list                               |
      | /runtime/kems               | naming an unknown KEM                |
      | /runtime/kems               | without ml-kem-1024                  |
      | /device/name                | not a device name                    |

  Scenario: A --config that names no file
    Given a --config path at which there is no file
    When sshnpd starts
    Then it exits with status 78
    And its error names --config and the path

  Scenario: sshnpd needs no settings file at its default path
    Given no --config and no file at the default path
    When sshnpd starts with its settings on the command line
    Then it starts

  Scenario: A settings file with an empty managers list names no manager
    Given a settings file whose /access/managers is an empty list
    And no policy Atsign
    When sshnpd starts
    Then it exits with status 78
    And its error names /access/managers and /access/policy

  Scenario: The keys file the settings file names is not there
    Given a settings file whose /atsign/keys names no file
    When sshnpd starts
    Then it exits with status 1
    And its error names /atsign/keys and does not contain the value

  Scenario: HOME is not set and a default path needs it
    Given an environment with no HOME
    And the keys file or the storage path is left to its default
    When sshnpd starts
    Then it exits with status 78
    And its error says HOME is not set and names what to give instead

  Scenario: HOME is not set and no default path needs it
    Given an environment with no HOME
    And the keys file and the storage path are both given
    When sshnpd starts
    Then it goes on to read its keys file
    And a session which needs the ssh directory says HOME is needed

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

  Scenario: The doctor names the file it found and prints none of its lines
    Given a service file, or on Windows a settings file, holding text
    When sshnpd --doctor checks its configuration
    Then it prints the path of the file
    And it prints none of its lines

  Scenario Outline: A broken settings file does not stop the options that need none
    Given a settings file that is not valid YAML
    When sshnpd is run with <option>
    Then <option> does what it does with a valid file

    Examples:
      | option    |
      | --help    |
      | --version |
      | --doctor  |
