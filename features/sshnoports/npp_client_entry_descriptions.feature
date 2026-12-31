Feature: npp_client shows, sets and edits a policy entry's label, tags and ref

  npp_client's menu lists every policy entry with the label, tags and ref it
  carries, asks for them when a person creates an entry, and has one option
  that edits an entry's label and tags. It checks what was typed with the
  policy service's own rules before it sends anything, and asks again for a
  value those rules refuse. A ref is set when a client group or a service ACL
  is created and is never asked for afterwards.

  Races: none of its own; the policy service applies changes one at a time,
  and an entry deleted between the listing and the edit is reported as the
  policy service reports it.
  Replay: none; each request is a new one, sent as every other menu option
  sends its own.
  DoS: none; one request per answer, and Enter leaves every prompt.
  Forgery: what is listed is what the policy service the person named
  returned, which already decides everything this program shows.
  Impersonation: none; requests are sent as the atSign -a names, as before.

  Rule: A listing shows what an entry carries

    Scenario Outline: A listing shows an entry's tags, ref and label
      Given a <type> with the tags "finance" and "emea"<and a ref> and the label "Finance laptops"
      When the person lists the <type>s
      Then its line ends with "tags: finance, emea<ref shown> | label: Finance laptops"

      Examples:
        | type                | and a ref           | ref shown        |
        | client              |                     |                  |
        | client group        | , the ref "cc:g-17" | \| ref: cc:g-17 |
        | client group member |                     |                  |
        | daemon              |                     |                  |
        | service             |                     |                  |
        | service ACL         | , the ref "cc:r-42" | \| ref: cc:r-42 |

    Scenario: A listing adds nothing for an entry that carries none of them
      Given a client with no label, no tags and no ref
      When the person lists the clients
      Then its line names its id, atSign and name and nothing more

  Rule: Creating an entry asks for a label and tags, and each may be skipped

    Scenario Outline: Creating an entry with a label and tags
      When the person creates a <type>, types the label "Finance laptops" and the tags "finance, emea"
      Then the confirmation shows the label and the tags
      And the <type> is sent with that label and the tags "finance" and "emea"

      Examples:
        | type                |
        | client              |
        | client group        |
        | client group member |
        | daemon              |
        | service             |
        | service ACL         |

    Scenario: Pressing Enter at the label and tags prompts sends neither
      When the person creates a client and presses Enter at the label prompt and at the tags prompt
      Then the client is sent with no label and no tags

    Scenario Outline: Creating a client group or a service ACL with a ref
      When the person creates a <type> and types the ref "cc:g-17"
      Then the <type> is sent with the ref "cc:g-17"

      Examples:
        | type         |
        | client group |
        | service ACL  |

    Scenario: Only a client group and a service ACL are asked for a ref
      When the person creates a client, a client group member, a daemon or a service
      Then no ref is asked for

    Scenario Outline: A value the policy service would refuse is asked for again
      When the person creates a client group and types <value> at the <field> prompt
      Then npp_client prints the rule it breaks and asks for the <field> again
      And nothing is sent until the person types a value the rules accept or presses Enter

      Examples:
        | field | value                    |
        | label | a label of 501 characters |
        | tags  | "Finance"                |
        | tags  | ","                      |
        | ref   | "has space"              |

    Scenario: Declining the confirmation sends nothing
      When the person creates a client with a label and answers No at the confirmation
      Then nothing is sent

  Rule: Editing changes only what the person changed

    Scenario: Editing an entry's label and leaving its tags
      Given a client with the label "old" and the tag "a"
      When the person edits it, types "new" at the label prompt and presses Enter at the tags prompt
      Then the confirmation shows the label changing from "old" to "new"
      And an edit is sent with the new label only

    Scenario: Editing an entry's tags and leaving its label
      Given a client with the label "old" and the tag "a"
      When the person edits it, presses Enter at the label prompt and types "a, b" at the tags prompt
      Then an edit is sent with the tags "a" and "b" only

    Scenario: Typing "-" at the label prompt clears the label
      Given a client with the label "old"
      When the person edits it and types "-" at the label prompt
      Then an edit is sent that clears the label

    Scenario: Typing "-" at the tags prompt clears the tags
      Given a client with the tag "a"
      When the person edits it and types "-" at the tags prompt
      Then an edit is sent that clears the tags

    Scenario: Pressing Enter at both prompts sends nothing
      When the person edits a client and presses Enter at the label prompt and at the tags prompt
      Then npp_client says nothing was changed, and nothing is sent

    Scenario: Typing "-" with spaces around it at the tags prompt clears the tags
      Given a client with the tag "a"
      When the person edits it and types " - " at the tags prompt
      Then an edit is sent that clears the tags

    Scenario: A value the policy service would refuse is asked for again in an edit
      When the person edits a client and types a label or a tag the rules refuse
      Then npp_client prints the rule it breaks and asks again
      And the edit is sent with the values the rules accepted

    Scenario Outline: An edit can be made to any type of entry
      Given two <type>s
      When the person edits the second one's label
      Then an edit is sent for that <type> and no other

      Examples:
        | type                |
        | client              |
        | client group        |
        | client group member |
        | daemon              |
        | service             |
        | service ACL         |

    Scenario: A number that is not a listed entry sends nothing
      When the person types a number the listing does not show, or text, at the choice of entry
      Then npp_client says no entry has that number, and nothing is sent

    Scenario: Leaving the choice of type or of entry sends nothing
      When the person presses Enter at the choice of entry
      Then nothing is sent

    Scenario: A type with no entries has nothing to edit
      Given no daemons
      When the person chooses to edit a daemon
      Then npp_client says there are none, and nothing is sent

    Scenario: Declining the confirmation sends nothing
      When the person edits a client's label and answers No at the confirmation
      Then nothing is sent

    Scenario: An edit the policy service refuses is reported
      Given a policy service that refuses the edit
      When the person edits a client's label and confirms
      Then npp_client prints that the request failed with the policy service's reason, and the menu returns
