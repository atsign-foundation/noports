// Tunnel records: each direction of a connection under a negotiated cipher
// as a sequence of AEAD records, as
// features/tunnel_cipher_negotiation/record_layer.md specifies. Calls no
// allocator (mbedtls's GCM key and HMAC calls allocate inside mbedtls), logs
// nothing and returns no key material.
#ifndef SRV_TUNNEL_RECORDS_H
#define SRV_TUNNEL_RECORDS_H

#include <mbedtls/chachapoly.h>
#include <mbedtls/gcm.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TUNNEL_RECORD_MAX_PLAINTEXT 1400
#define TUNNEL_RECORD_HEADER_LEN 2
#define TUNNEL_RECORD_TAG_LEN 16
#define TUNNEL_RECORD_OVERHEAD (TUNNEL_RECORD_HEADER_LEN + TUNNEL_RECORD_TAG_LEN)
#define TUNNEL_RECORD_MAX_FRAME (TUNNEL_RECORD_MAX_PLAINTEXT + TUNNEL_RECORD_OVERHEAD)
#define TUNNEL_RECORD_SECRET_LEN 32
#define TUNNEL_RECORD_IV_LEN 12

#if defined(MBEDTLS_GCM_C) && defined(MBEDTLS_AES_C)
#define TUNNEL_RECORDS_HAVE_AES256GCM 1
#endif
#if defined(MBEDTLS_CHACHAPOLY_C)
#define TUNNEL_RECORDS_HAVE_CHACHA20POLY1305 1
#endif

enum tunnel_cipher {
  TUNNEL_CIPHER_UNKNOWN = 0,
  TUNNEL_CIPHER_AES256GCM,
  TUNNEL_CIPHER_CHACHA20POLY1305,
};

enum tunnel_record_result {
  // The opener took all the input it was given and holds no complete record
  TUNNEL_RECORD_NEED_MORE = 1,
  TUNNEL_RECORD_OK = 0,
  // A buffer is too small, or a plaintext length is 0 or above the maximum
  TUNNEL_RECORD_ERR_ARGUMENT = -1,
  // The cipher is unknown, or this build's mbedtls lacks it
  TUNNEL_RECORD_ERR_UNSUPPORTED = -2,
  // mbedtls failed to derive, set or use a key
  TUNNEL_RECORD_ERR_CRYPTO = -3,
  // A record's length field is above TUNNEL_RECORD_MAX_PLAINTEXT
  TUNNEL_RECORD_ERR_LENGTH = -4,
  // A record failed authentication
  TUNNEL_RECORD_ERR_AUTH = -5,
  // A byte arrived after the end record
  TUNNEL_RECORD_ERR_AFTER_END = -6,
  // An earlier call failed, so this direction is dead
  TUNNEL_RECORD_ERR_FAILED = -7,
  // The sealer has already written its end record
  TUNNEL_RECORD_ERR_FINISHED = -8,
};

// One direction's key state; its fields are private to tunnel_records.c
struct tunnel_record_direction {
  enum tunnel_cipher cipher;
  union {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
    mbedtls_gcm_context gcm;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
    mbedtls_chachapoly_context chachapoly;
#endif
    unsigned char none;
  } aead;
  unsigned char secret[TUNNEL_RECORD_SECRET_LEN];
  unsigned char iv[TUNNEL_RECORD_IV_LEN];
  uint64_t number;
};

// Seals the bytes one end sends in one direction; its fields are private
struct tunnel_record_sealer {
  struct tunnel_record_direction dir;
  int state;
};

// Opens the records one end receives in one direction; its fields are private
struct tunnel_record_opener {
  struct tunnel_record_direction dir;
  unsigned char *frame;
  size_t have;
  int state;
};

// The cipher whose wire name is the NUL-terminated name, or
// TUNNEL_CIPHER_UNKNOWN for NULL or any other name
enum tunnel_cipher tunnel_cipher_parse(const char *name);

// The wire name of cipher, or NULL for TUNNEL_CIPHER_UNKNOWN
const char *tunnel_cipher_name(enum tunnel_cipher cipher);

// Whether this build's mbedtls has cipher
bool tunnel_cipher_is_supported(enum tunnel_cipher cipher);

// Starts a sealer at record 0 under cipher, the 32-byte secret and the
// 12-byte iv, which it copies. On failure s is left so that
// tunnel_record_sealer_free is safe and does nothing.
int tunnel_record_sealer_init(struct tunnel_record_sealer *s, enum tunnel_cipher cipher, const unsigned char *secret,
                              const unsigned char *iv);

// Seals len bytes of plaintext, 1 to TUNNEL_RECORD_MAX_PLAINTEXT, as the
// next record into out, which holds out_size bytes and needs len +
// TUNNEL_RECORD_OVERHEAD; returns the frame's length, or a negative
// tunnel_record_result. out + TUNNEL_RECORD_HEADER_LEN may equal plaintext
// (sealing in place); no other overlap is allowed.
int tunnel_record_seal(struct tunnel_record_sealer *s, const unsigned char *plaintext, size_t len, unsigned char *out,
                       size_t out_size);

// Writes the end record into out (out_size at least TUNNEL_RECORD_OVERHEAD)
// and returns its length, or a negative tunnel_record_result; every later
// seal or finish returns TUNNEL_RECORD_ERR_FINISHED.
int tunnel_record_finish(struct tunnel_record_sealer *s, unsigned char *out, size_t out_size);

// Zeroises s's secret, key and state; safe to call twice.
void tunnel_record_sealer_free(struct tunnel_record_sealer *s);

// Starts an opener at record 0 under cipher, the 32-byte secret and the
// 12-byte iv, which it copies.
//
// frame is the caller's buffer of frame_size bytes, at least
// TUNNEL_RECORD_MAX_FRAME, which must stay valid, untouched by the caller and
// apart from every input until tunnel_record_opener_free. A partial frame
// waits in it between calls, so the opener carries no other buffer, and each
// record is decrypted in place there. On failure o is left so that
// tunnel_record_opener_free is safe.
int tunnel_record_opener_init(struct tunnel_record_opener *o, enum tunnel_cipher cipher, const unsigned char *secret,
                              const unsigned char *iv, unsigned char *frame, size_t frame_size);

// Takes bytes from the in_len bytes at in, in any split, up to the end of at
// most one record, and sets *consumed to how many it took.
//
// Returns TUNNEL_RECORD_OK when that record verified: *plaintext and
// *plaintext_len are its bytes, inside the frame buffer and valid until the
// next call; a length of 0 is the end record. Returns TUNNEL_RECORD_NEED_MORE
// when it took all in_len bytes and no record is complete. A caller calls
// again with in + *consumed until it gets TUNNEL_RECORD_NEED_MORE, so that a
// byte after the end record is seen.
//
// Returns TUNNEL_RECORD_ERR_LENGTH once a length field above the maximum is
// complete, TUNNEL_RECORD_ERR_AUTH for a record that fails its tag (none of
// whose bytes is released) and TUNNEL_RECORD_ERR_AFTER_END for any byte after
// the end record; after any error every later call returns
// TUNNEL_RECORD_ERR_FAILED.
int tunnel_record_open(struct tunnel_record_opener *o, const unsigned char *in, size_t in_len, size_t *consumed,
                       const unsigned char **plaintext, size_t *plaintext_len);

// Whether the end record has verified and no call has failed since: a stream
// that closes while this is false was cut short.
bool tunnel_record_opener_ended(const struct tunnel_record_opener *o);

// Zeroises o's secret, key, state and the frame buffer; safe to call twice.
void tunnel_record_opener_free(struct tunnel_record_opener *o);

#endif
