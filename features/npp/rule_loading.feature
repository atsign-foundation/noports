Feature: npp loads every stored rule, or says which it could not
  nppCacheFromAtServer and nppCacheFromFiles, used by the npp policy service and by any host that loads npp's rules,
  return either every stored rule npp can use, or fail naming each rule they could not read. A rule that will never
  load is listed with why, so it can be removed. A rule is named as a delete takes it: its full atKey, or its file's
  path. A key of a kind npp does not know (a later release's, say), and a key the policy Atsign does not own or that
  is shared or public, is not one of npp's rules: it is skipped and not listed.

  - @race: 4 (a rule deleted between the listing and the read). A rule written while npp loads is either listed or not;
    the manager writes through npp, which is not serving yet.
  - @replay: none; the rules are the policy Atsign's own records.
  - @dos: a stored rule that cannot be read stops every start until it can be read or is removed; only an enrollment of the policy
    Atsign with access to its namespace can store one, and it can already delete every rule.
  - @forgery: a key the policy Atsign does not own, or a shared or public one, is not a rule and is skipped, as today
    (not listed: it is not npp's to remove).
  - @impersonation: none new.
  - Daemon parity: npp is the Dart policy service; the C and Arduino daemons have no npp.

  Scenario: 1. A rule npp cannot read stops the load
    Given the policy Atsign's atServer holds a client group rule another enrollment of the policy Atsign wrote, sealed to a key this keyfile does not hold
    When npp loads its rules from the atServer
    Then the load fails with an error that names that rule's full atKey and why it could not be read, in at_client's words
    And no rules are returned

  Scenario: 2. A rule with no value stops the load
    Given the policy Atsign's atServer holds a client group rule whose value is empty
    When npp loads its rules from the atServer
    Then the load fails with an error that names that rule's full atKey and that it had no value

  Scenario: 3. A rule file npp cannot read stops the load
    Given a policy directory holding a client group rule file npp cannot read
    When npp loads its rules from files
    Then the load fails with an error that names that file and why it could not be read

  @race
  Scenario: 4. A rule deleted while npp loads is not an error
    Given a stored rule that is deleted after npp lists the stored rules and before it reads that one
    When npp loads its rules, from the atServer or from files
    Then the load succeeds without that rule, and does not list it as not loaded

  Scenario: 5. The policy service does not start on a load that fails
    Given a stored rule npp cannot read
    When the npp policy service starts
    Then it exits with status 1, printing the rule and why it could not be read
    And it answers no policy request

  Scenario Outline: 6. A rule that will never load is listed with why, and the rest load
    Given a stored rule that <is>
    When npp loads its rules, from the atServer or from files
    Then every other stored rule loads
    And npp's list of rules not loaded holds that rule's full atKey or file path, with the reason <reason>
    And the npp policy service, starting, prints that list on stderr, one rule per line

    Examples:
      | is                                                   | reason                          |
      | not JSON                                             | not parsed                      |
      | JSON that is not a rule of its kind                  | not parsed                      |
      | stored under a name other than its id                | not parsed                      |
      | a second client with a loaded client's atSign        | duplicates the loaded client    |
      | a membership naming a client group that is not stored | names a rule that is not loaded |

  Scenario: 7. A load with every rule readable lists nothing as not loaded
    Given every stored rule is readable and well formed
    When npp loads its rules
    Then every rule loads and the list of rules not loaded is empty
