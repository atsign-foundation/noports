Feature: A label and tags on every npp policy entry, and a ref on some

  A manager can describe any policy entry (client, client group, client group
  member, daemon, service, service ACL) with a label and tags for people, and
  can attach a ref for a program to a client group or a service ACL. The policy
  service stores and returns them. It never reads them when it decides who may
  connect to what.

  Rule: Every entry type carries a label and tags; a client group and a service ACL also carry a ref

    Scenario Outline: A put stores and returns its label, tags and any ref
      Given a policy service with no <type> entries
      When a manager puts a <type> with label "Build farm, rack 4", tags "prod" and "eu-west", and <ref>
      Then the put succeeds
      And a get of all <type> entries returns that entry with the same label, tags in the same order, and ref
      And the policy service returns them again after a restart

      Examples:
        | type              | ref                   |
        | Client            | no ref                |
        | ClientGroup       | ref "cc:@ep:dev1:web" |
        | ClientGroupMember | no ref                |
        | Daemon            | no ref                |
        | Service           | no ref                |
        | ServiceACL        | ref "cc:@ep:dev1:web" |

    Scenario Outline: A put of a <type> with a ref is refused
      When a manager puts a <type> with a ref key
      Then the put is refused with a message saying only a client group or a service ACL can have a ref
      And nothing is stored

      Examples:
        | type              |
        | Client            |
        | ClientGroupMember |
        | Daemon            |
        | Service           |

    Scenario: An entry put without a label, tags or ref is stored as it is today
      When a manager puts a Client with only a name and an Atsign
      Then the stored record and the get response hold no label, tags or ref keys

    Scenario: An entry stored before labels existed loads with none
      Given a stored Client record with only id, name and atSign
      When the policy service starts
      Then the Client loads with no label, no tags and no ref
      And its stored record is not rewritten

  Rule: A label is text for people

    Scenario: A label of 500 characters is accepted and one of 501 is refused
      # counted in Unicode code points

    Scenario: A label that is not a string is refused

    Scenario Outline: A label holding <what> is refused
      When a manager puts a Client whose label holds <what>
      Then the put is refused with a message naming the label rule
      And nothing is stored

      Examples:
        | what                                        |
        | a line break                                |
        | a tab                                       |
        | a control character                         |
        | a zero-width space                          |
        | a text-direction override                   |
        | a leading or trailing space                 |
        | nothing (an empty string)                   |
        | an unpaired surrogate                       |
        | a space other than a plain one              |

    Scenario: A label in a non-Latin script with ordinary punctuation is accepted
    Scenario: A label in Persian with a zero-width non-joiner is accepted
    Scenario: A label holding a joined emoji sequence is accepted

  Rule: Tags are short words for filtering

    Scenario: Tags that are not a list of strings are refused
    Scenario: Ten tags are accepted and eleven are refused
    Scenario: A tag of 20 characters is accepted and one of 21 is refused
    Scenario Outline: A tag that is <what> is refused
      Examples:
        | what                         |
        | empty                        |
        | upper case ("Prod")          |
        | holding a space              |
        | holding a character outside a-z, 0-9, - and _ |
        | a repeat of another tag in the same entry     |
    Scenario: A refused tag refuses the whole put and nothing is stored

  Rule: A ref is an opaque value for a program

    Scenario: A ref of 200 characters is accepted and one of 201 is refused
    Scenario: A ref holding an Atsign with non-ASCII characters is accepted
    Scenario Outline: A ref holding <what> is refused
      Examples:
        | what                                      |
        | a space                                   |
        | a line break                              |
        | a control character                       |
        | a zero-width space                        |
        | an unpaired surrogate                     |
        | nothing (an empty string)                 |
    Scenario: A ref that is not a string is refused
    Scenario: Two entries of the same type may carry the same ref

  Rule: Label, tags and ref never change who may connect

    Scenario: An authorisation check gives the same answer with and without labels, tags and refs on every entry it reads
    Scenario: A client group name is still unique whatever its label, tags or ref
    Scenario: A client Atsign, a daemon Atsign, a service, a membership and a service ACL are still unique whatever their label, tags or ref

  Rule: A manager can change the label and tags of an existing entry

    Scenario Outline: An edit of a <type>'s label leaves its tags, id and other fields unchanged
      Given a <type> with a label and tags
      When a manager edits it by id with a new label only
      Then a get returns the new label and the old tags
      And its id and its other fields, including any ref, are unchanged
      And entries that point at it by id still do
      And the policy service returns the same after a restart

      Examples:
        | type              |
        | Client            |
        | ClientGroup       |
        | ClientGroupMember |
        | Daemon            |
        | Service           |
        | ServiceACL        |

    Scenario: An edit of tags leaves the label unchanged
      Given an entry with a label and tags
      When a manager edits it by id with new tags only
      Then a get returns the new tags and the old label

    Scenario: An edit that sends a null label clears it
      Given an entry with a label and tags
      When a manager edits it by id with a null label
      Then a get returns no label and the old tags

    Scenario: An edit that sends empty tags clears them
      Given an entry with a label and tags
      When a manager edits it by id with tags that are an empty list or null
      Then a get returns no tags and the old label

    Scenario: An edit that names neither a label nor tags is refused

    Scenario: An edit with a refused label or tag changes nothing
    Scenario: An edit that names a ref is refused: a ref is set when the entry is made
    Scenario: An edit that names any other field is refused
    Scenario: An edit for an id that does not exist is refused
    Scenario: An edit whose save fails leaves the old label and tags in the answer to the next get

    Scenario Outline: An edit whose file write fails leaves the stored file as it was
      Given a <type> stored in a policy directory
      When a manager's edit of it fails to write its file
      Then the edit is refused and the file holds what it held
      And once the file can be written, an edit succeeds and leaves no other file behind

      Examples:
        | type              |
        | Client            |
        | ClientGroup       |
        | ClientGroupMember |
        | Daemon            |
        | Service           |
        | ServiceACL        |

    Scenario: An edit whose rename fails leaves no incoming file behind
    Scenario: Only a manager Atsign can edit, as for put and delete

  Rule: Changes are reported like every other policy change

    Scenario: The event for a put carries the entry's label, tags and ref
    Scenario: The event for an edit names the entry's type and id and carries the new label and tags

# Threats considered
# - Forgery / impersonation: only a manager Atsign reaches put, edit and delete, as today; nothing new is reachable by a client or daemon.
# - DoS: bounded by the caps (500 + 10x20 + 200 code points an entry); a manager can already create any number of entries.
# - Replay / races: an edit runs under the same serialisation as put and delete (the _changes guard); persisted before the cache changes, as put is.
# - Display: control, direction-override and zero-width-space characters are refused in a label and a ref. Look-alike letters are not detected.
#
# Not designed for
# - A manager newer than its policy service: an older policy service ignores the three keys without an error. The two ship together.
# - C and Arduino daemons: they do not read policy entries. No parity work.
