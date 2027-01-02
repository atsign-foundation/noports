Feature: Tunnel cipher negotiation
  Tunnel bytes between a client and a daemon travel through a relay that holds no session key.
  A client and a daemon agree a cipher for each session's tunnel. Under a negotiated cipher
  (AES-256-GCM or ChaCha20-Poly1305), each direction of each connection is a sequence of
  authenticated records. With a peer that offers no cipher, the tunnel falls back to AES-CTR.
  "record_layer.md" beside this file gives the bytes.

  Threat classes:
  - forgery: the relay's operator, or anyone on the path to the relay, altering or injecting bytes. Scenarios tagged @forgery.
  - replay: the same party resending or reordering records, or reflecting one direction's records into the other. Tagged @replay.
  - race: none added; each direction of each connection has its own cipher object used from one place.
  - dos: that party can already end any connection by closing it; a bad record ends only its own connection. Tagged @dos where a bound is set.
  - impersonation: unchanged; session keys are held only by the two ends, which already authenticate each other.

  Rule: The client offers, the daemon chooses

    Scenario: A client and a daemon that put different ciphers first agree on ChaCha20-Poly1305
      Given a daemon that supports "aes256gcm" and "chacha20poly1305" and puts "chacha20poly1305" first
      When a client that puts "aes256gcm" first asks for a session
      Then the daemon's response names "chacha20poly1305"
      And the session's connections carry authenticated records under that cipher

    Scenario: Two sides that both put AES-256-GCM first agree on it
      Given a daemon that puts "aes256gcm" first
      When a client that puts "aes256gcm" first asks for a session
      Then the daemon's response names "aes256gcm"

    Scenario: A client without fast AES gets ChaCha20-Poly1305 from a daemon that prefers AES-256-GCM
      Given a daemon that puts "aes256gcm" first
      When a client that puts "chacha20poly1305" first asks for a session
      Then the daemon's response names "chacha20poly1305"

    Scenario: The daemon skips cipher names it does not know
      Given a daemon that supports only "aes256gcm"
      When a client offers "somethingnewer" and "aes256gcm"
      Then the daemon's response names "aes256gcm"

    Scenario: A session with a daemon that names no cipher falls back to AES-CTR
      Given a daemon released before cipher negotiation
      When a client that offers ciphers asks for a session
      Then the session uses AES-CTR as it did before cipher negotiation

    Scenario: A session with a client that offers no cipher falls back to AES-CTR
      Given a daemon that negotiates ciphers
      When a client released before cipher negotiation asks for a session
      Then the session uses AES-CTR as it did before cipher negotiation

    Scenario: A session with a negotiated cipher always has a key for each direction
      Given a daemon that negotiates ciphers
      When a client that offers ciphers asks for a session
      Then the daemon's response carries a different key for each direction

    @forgery
    Scenario: A daemon refuses an offer that is not a list of cipher names
      Given a daemon that negotiates ciphers
      When a session request's "tunnelCiphers" is not a list of strings
      Then the daemon answers that the request is malformed
      And no tunnel process is started

    Scenario Outline: The client's progress output names the tunnel's cipher
      Given a session whose tunnel uses <tunnel>
      When the client starts the tunnel
      Then its progress output has one line that names the tunnel cipher as "<name>"

      Examples:
        | tunnel                                   | name              |
        | the cipher "aes256gcm"                   | AES-256-GCM       |
        | the cipher "chacha20poly1305"            | ChaCha20-Poly1305 |
        | AES-CTR, with a peer that offers nothing | AES-CTR           |
        | no tunnel encryption                     | none              |

    Scenario: The daemon's log names the tunnel's cipher
      Given a daemon that has chosen the tunnel cipher for a session
      When it starts the session
      Then it logs one line that names the tunnel cipher as the client's progress output names it

  Rule: The client checks the daemon's choice

    @forgery
    Scenario: A client ends a session whose daemon names a cipher it did not offer
      Given a client that offered only "aes256gcm"
      When the daemon's response names "chacha20poly1305"
      Then the client ends the session and says why

    @forgery
    Scenario: A client ends a session whose keys do not fit the cipher the daemon named
      Given a client that offered both ciphers
      When the daemon's response names a cipher but a direction's secret or IV is missing, the wrong length, or both secrets are the same
      Then the client ends the session and says why

  Rule: Under a negotiated cipher, a connection delivers only bytes that verify

    @forgery
    Scenario: A record with one bit changed ends the connection
      Given a connection under a negotiated cipher
      When a record arrives with one bit of its ciphertext changed
      Then none of that record's bytes are delivered
      And the connection ends

    @forgery
    Scenario: A record whose length field was changed ends the connection
      Given a connection under a negotiated cipher
      When a record arrives whose length field was changed in transit
      Then none of that record's bytes are delivered
      And the connection ends

    @dos
    Scenario: A length above the maximum is refused before anything is buffered
      Given a connection under a negotiated cipher
      When a length field above the maximum record size arrives
      Then the connection ends without waiting for the rest of that record

    @replay
    Scenario: A record sent twice ends the connection
      Given a connection under a negotiated cipher that has delivered a record
      When the same record arrives again
      Then its bytes are not delivered a second time
      And the connection ends

    @replay
    Scenario: A record from the other direction ends the connection
      Given a connection under a negotiated cipher
      When a record the client sent is returned to the client as if from the daemon
      Then its bytes are not delivered
      And the connection ends

    @forgery
    Scenario: A connection cut short is reported as cut short
      Given a connection under a negotiated cipher
      When the connection closes before the end record for a direction has arrived
      Then the receiving end reports that the connection was cut short
      And it closes the connection as it closes any other

    Scenario: A direction that ends normally sends an end record
      Given a connection under a negotiated cipher
      When one end finishes sending
      Then it sends the end record for that direction
      And the other end closes that direction cleanly

    Scenario: A direction that has ended leaves the other direction open
      Given a connection under a negotiated cipher
      When one end finishes sending and the other end has more to send
      Then the other end's bytes are still delivered
      And the connection ends cleanly once both directions have sent their end records

    @dos
    Scenario: A half-closed connection that goes quiet is closed
      Given a connection under a negotiated cipher on which one direction has ended
      When nothing is relayed for two minutes
      Then each end closes the connection

  Rule: Every connection of a session uses the session's cipher

    Scenario: A daemon refuses a connection without keys in a session with a negotiated cipher
      Given a session with a negotiated cipher that carries several connections
      When the control channel asks for a connection with no encryption
      Then the daemon refuses that connection

    Scenario: A daemon refuses a connection whose two directions share a key
      Given a session with a negotiated cipher that carries several connections
      When the control channel asks for a connection with the same key for both directions
      Then the daemon refuses that connection

    @forgery
    Scenario: The control channel is carried in authenticated records
      Given a session with a negotiated cipher that carries several connections
      When a control message arrives with one bit changed
      Then the daemon does not act on it
      And the session ends

  Rule: Keys change as a connection goes on

    Scenario: A direction changes its key every 65536 records
      Given a connection under a negotiated cipher
      When 65537 records have been sent in one direction
      Then the last of them was sealed under a different key from the first
      And every one of them was delivered

    Scenario: Each implementation derives the same keys
      Given the secret, IV and records in "vectors.json"
      When an implementation seals those records
      Then it produces the bytes "vectors.json" gives, across a change of key
