Feature: A C or Arduino daemon and an enrollment signature it cannot verify

  The C and Arduino daemons verify RSA-2048 enrollment signatures only. A
  session request whose enrollment signature names any other signing
  algorithm is one they could not check: it is treated as a request with no
  enrollment signature is. The Dart daemon verifies ML-DSA-65 signatures and
  is not part of this feature.

  Races, replay: nothing here keeps state; each request is decided on its own.
  DoS: a signature the daemon cannot verify costs it no lookup and one log
  line, and only an authorized client's request gets this far.
  Forgery, impersonation: by default a client may leave the enrollment
  signature out, so one the daemon cannot check gives a sender nothing more.
  A daemon run with --require-enrollment-signature refuses it. A signature
  that names another Atsign's key is refused whatever its algorithm. The
  warning's reason is fixed text, so nothing from the request reaches the log
  through it.

  Scenario Outline: The daemon opens a session whose enrollment signature it cannot verify
    Given a C or Arduino daemon run without --require-enrollment-signature
    When a client sends a session request whose enrollment signature names the signing algorithm "<algorithm>"
    Then the daemon opens the session without looking up the signing key
    And it logs one warning that it could not check the enrollment signature, so the session goes ahead unwatched
    And the warning's reason does not contain "<algorithm>"

    Examples:
      | algorithm        |
      | mldsa65          |
      | mldsa87          |
      | not-yet-invented |

  Scenario: The daemon that requires enrollment signatures refuses one it cannot verify
    Given a C or Arduino daemon run with --require-enrollment-signature
    When a client sends a session request whose enrollment signature names the signing algorithm "mldsa65"
    Then the daemon refuses the request, saying it could not check the enrollment signature
    And it opens no session

  Scenario: The daemon refuses a signature it cannot verify that names another Atsign's key
    Given a C or Arduino daemon run without --require-enrollment-signature
    When a client sends a session request whose enrollment signature names the signing algorithm "mldsa65" and a signing key that belongs to another Atsign
    Then the daemon refuses the request, naming the key's owner and the requester
    And it opens no session

  Scenario: The daemon refuses an RSA-2048 signature when the client's signing key record offers ML-DSA-65
    Given a client whose signing key record offers an active "rsa2048" key and an active "mldsa65" key
    When that client sends a session request with a valid RSA-2048 enrollment signature
    Then the daemon refuses the request, saying the record offers mldsa65, the strongest algorithm it offers
    And it opens no session

  Scenario: The daemon verifies an RSA-2048 signature beside a key whose algorithm it does not know
    Given a client whose signing key record offers an active "rsa2048" key and an active "not-yet-invented" key
    When that client sends a session request with a valid RSA-2048 enrollment signature
    Then the daemon verifies the signature against the "rsa2048" key
    And it opens the session and ends it once that enrollment is revoked

  Scenario: A v6 client opens a session to a C daemon
    Given a C daemon run without --require-enrollment-signature
    When a v6 npt opens a session to it with default options
    Then the session opens and carries data both ways
