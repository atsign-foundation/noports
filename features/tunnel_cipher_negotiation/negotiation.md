# Choosing a tunnel cipher

How a client and a daemon agree which cipher a session's tunnel uses. The
aim is the cipher that is fastest for the pair, given what each side can run
quickly.

## The fields

- A session request (`ssh_request`, `npt_request`) from a client that
  negotiates ciphers, with tunnel encryption on, carries `tunnelCiphers`: a
  JSON array of cipher names (`aes256gcm`, `chacha20poly1305`), the cipher
  that is fastest for the client first. The array holds only strings: a
  daemon may check the request's signature over its own re-serialisation of
  the payload, and strings survive that unchanged where numbers may not.
- The daemon's response carries `tunnelCipher`: the one name it chose. It is
  absent when the session uses AES-CTR.

## Each side's order

Each side orders the ciphers it supports from what it is, never from a
measurement: AES-256-GCM first where it has a hardware-accelerated AES,
ChaCha20-Poly1305 first otherwise. A Dart program without OpenSSL puts
ChaCha20-Poly1305 first.

## The daemon's choice

The daemon first cuts the client's list and its own down to the ciphers both
sides know and support, each list keeping its order and each cipher counted
once, at its first place; a name the other side does not share takes no
place. It then scores each of those ciphers by the worse of its two positions
in the cut-down lists (0 for first) and takes the lowest score.
Equal scores go to `chacha20poly1305` before `aes256gcm`. With these two
ciphers: AES-256-GCM when both sides put it first or it is the only cipher
they share, otherwise ChaCha20-Poly1305.

## What each side refuses

- A daemon given no `tunnelCiphers` (the field absent, or null), an empty
  list, or a list naming no cipher it supports uses AES-CTR.
- A daemon given a `tunnelCiphers` that is not an array of strings refuses
  the session and tells the client why.
- A daemon given a well-formed offer in a request with tunnel encryption off
  ignores it.
- A client whose response has no `tunnelCipher` uses AES-CTR.
- A client whose response names a cipher it did not offer, or carries a
  secret or IV of the wrong length, a missing direction, or two equal
  secrets, ends the session.

## What each side says

- A client's progress output has one line that names the tunnel's cipher:
  `Tunnel cipher: AES-256-GCM`, `Tunnel cipher: ChaCha20-Poly1305`,
  `Tunnel cipher: AES-CTR`, or `Tunnel cipher: none` for a session with
  tunnel encryption off.
- A daemon logs the same line, at info level, once for each session it
  starts.

## The AES-CTR fallback

A session with a peer that offers no tunnel cipher uses AES-CTR as it did
before cipher negotiation.
