# Tunnel records

What a tunnel connection under a negotiated cipher puts on the wire, for the
Dart, C and PlatformIO (Arduino) programs to implement alike. The scenarios
beside this file say when a session uses it; `vectors.json` holds byte-exact
examples that every implementation's tests read.

## Where records start

Each direction of each connection is a sequence of records. On a connection
to the relay, records start with the first byte after relay authentication
completes. In a session that carries several connections, the control channel
and every data connection are each such a connection.

## A record

```
length      2 bytes, big-endian: the number of plaintext bytes, 0 to 1400
ciphertext  `length` bytes
tag         16 bytes
```

- The cipher is the one the daemon named in its session response:
  `aes256gcm` (AES-256-GCM) or `chacha20poly1305` (ChaCha20-Poly1305,
  RFC 8439). Both take a 32-byte key, a 12-byte nonce and give a 16-byte tag.
- The two `length` bytes are the record's additional authenticated data.
- A receiver that reads a `length` above 1400 ends the connection without
  reading further.
- A receiver releases no byte of a record until its tag has verified. A
  record whose tag does not verify ends the connection, and nothing received
  after it is used.

## The end record

A record of `length` 0 is the last record of its direction: the sender has
nothing more to send. Any byte after it ends the connection. A receiver
that has had the end record treats the end of the stream as a normal close
of that direction. A stream that ends without one was cut short.

An end reports a connection as cut short, once, when one of its incoming
directions ends without a verified end record, whether the stream closed or
its socket failed, unless that end had already closed the connection itself.
It then closes the connection as it closes any other.

On a connection that carries a tunnelled socket's bytes, ending one
direction does not end the other. After its end record a sender ends the
stream it sends (a half-close) and goes on receiving until the other
direction's end record and the end of its stream, or until nothing has been
relayed for two minutes, when it closes the connection. Those two minutes
start at the latest when a direction's stream ends; its end record alone need
not start them. A session's control channel ends with the session.

## Keys, nonces and the ratchet

Each direction has its own 32-byte secret and 12-byte IV, delivered where
an AES-CTR session's key and IV for that direction are delivered. A session
never uses one secret for two directions or two connections. The client sees
to that for its data connections: a daemon compares only the two secrets in
one `connect` message.

Records in a direction are numbered from 0. The number is not sent.

- nonce for record `n` = IV XOR (4 zero bytes followed by `n` as 8 bytes,
  big-endian).
- epoch of record `n` = `n` divided by 65536, rounded down.
- `secret[0]` is the delivered secret.
- `key[e]` = HMAC-SHA256(key: `secret[e]`, data: the 24 ASCII bytes
  `at_chops aead record key` followed by the byte 0x01).
- `secret[e+1]` = HMAC-SHA256(key: `secret[e]`, data: the 27 ASCII bytes
  `at_chops aead record secret` followed by the byte 0x01).
- Record `n` is sealed under `key[epoch of n]`. An implementation discards
  `secret[e]` and `key[e]` once it has derived their successors.

The record number never restarts and the IV never changes.

## Where secrets and IVs come from

- The daemon's session response carries, for each direction, a 32-byte secret
  and a 12-byte IV, in the fields that carry an AES-CTR key and 16-byte IV in
  an AES-CTR session (`aesKeyC2D`, `ivC2D`, `aesKeyD2C`, `ivD2C`). A session
  with a negotiated cipher always has both directions' values, and they
  differ.
- In a session that carries several connections, the session's secrets and
  IVs protect the control channel. For each data connection the client
  generates two fresh secrets and two fresh 12-byte IVs and sends
  `connect:<secretC2D>:<ivC2D>:<secretD2C>:<ivD2C>` on the control channel,
  each value in base64.
- A daemon in a session with a negotiated cipher refuses a `connect` message
  that does not carry exactly those four values, that carries the same secret
  twice, or whose values do not decode to 32 and 12 bytes.

## The AES-CTR fallback

A session with a peer that offers no tunnel cipher uses AES-CTR as it did
before cipher negotiation.
