#include <mbedtls/md.h>
#include <mbedtls/platform_util.h>
#include <srv/tunnel_records.h>
#include <string.h>

// Records sealed under one key before the ratchet moves to the next; a test
// build of this file alone may set a smaller interval
#ifndef TUNNEL_RECORDS_PER_KEY
#define TUNNEL_RECORDS_PER_KEY 65536
#endif
#if TUNNEL_RECORDS_PER_KEY < 1
#error TUNNEL_RECORDS_PER_KEY must be at least 1
#endif

enum { STATE_NONE = 0, STATE_OPEN, STATE_DONE, STATE_FAILED };

static const unsigned char key_label[] = "at_chops aead record key\x01";
static const unsigned char secret_label[] = "at_chops aead record secret\x01";

enum tunnel_cipher tunnel_cipher_parse(const char *name) {
  if (name == NULL) {
    return TUNNEL_CIPHER_UNKNOWN;
  }
  if (strcmp(name, "aes256gcm") == 0) {
    return TUNNEL_CIPHER_AES256GCM;
  }
  if (strcmp(name, "chacha20poly1305") == 0) {
    return TUNNEL_CIPHER_CHACHA20POLY1305;
  }
  return TUNNEL_CIPHER_UNKNOWN;
}

const char *tunnel_cipher_name(enum tunnel_cipher cipher) {
  switch (cipher) {
  case TUNNEL_CIPHER_AES256GCM:
    return "aes256gcm";
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    return "chacha20poly1305";
  default:
    return NULL;
  }
}

bool tunnel_cipher_is_supported(enum tunnel_cipher cipher) {
  switch (cipher) {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
  case TUNNEL_CIPHER_AES256GCM:
    return true;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    return true;
#endif
  default:
    return false;
  }
}

static int derive(const unsigned char *secret, const unsigned char *label, size_t label_len, unsigned char *out) {
  const mbedtls_md_info_t *sha256 = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
  if (mbedtls_md_hmac(sha256, secret, TUNNEL_RECORD_SECRET_LEN, label, label_len, out) != 0) {
    return TUNNEL_RECORD_ERR_CRYPTO;
  }
  return TUNNEL_RECORD_OK;
}

static void aead_init(struct tunnel_record_direction *d) {
  switch (d->cipher) {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
  case TUNNEL_CIPHER_AES256GCM:
    mbedtls_gcm_init(&d->aead.gcm);
    break;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    mbedtls_chachapoly_init(&d->aead.chachapoly);
    break;
#endif
  default:
    break;
  }
}

static void aead_free(struct tunnel_record_direction *d) {
  switch (d->cipher) {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
  case TUNNEL_CIPHER_AES256GCM:
    mbedtls_gcm_free(&d->aead.gcm);
    break;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    mbedtls_chachapoly_free(&d->aead.chachapoly);
    break;
#endif
  default:
    break;
  }
}

static int aead_set_key(struct tunnel_record_direction *d, const unsigned char *key) {
  int rc = -1;
  aead_free(d);
  aead_init(d);
  switch (d->cipher) {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
  case TUNNEL_CIPHER_AES256GCM:
    rc = mbedtls_gcm_setkey(&d->aead.gcm, MBEDTLS_CIPHER_ID_AES, key, TUNNEL_RECORD_SECRET_LEN * 8);
    break;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    rc = mbedtls_chachapoly_setkey(&d->aead.chachapoly, key);
    break;
#endif
  default:
    return TUNNEL_RECORD_ERR_UNSUPPORTED;
  }
  return rc == 0 ? TUNNEL_RECORD_OK : TUNNEL_RECORD_ERR_CRYPTO;
}

// Sets the AEAD key to key[e], derived from the current secret[e]
static int install_key(struct tunnel_record_direction *d) {
  unsigned char key[TUNNEL_RECORD_SECRET_LEN];
  int rc = derive(d->secret, key_label, sizeof(key_label) - 1, key);
  if (rc == TUNNEL_RECORD_OK) {
    rc = aead_set_key(d, key);
  }
  mbedtls_platform_zeroize(key, sizeof(key));
  return rc;
}

// Replaces secret[e] and key[e] with secret[e+1] and key[e+1]
static int ratchet(struct tunnel_record_direction *d) {
  unsigned char next[TUNNEL_RECORD_SECRET_LEN];
  int rc = derive(d->secret, secret_label, sizeof(secret_label) - 1, next);
  if (rc == TUNNEL_RECORD_OK) {
    memcpy(d->secret, next, sizeof(next));
    rc = install_key(d);
  }
  mbedtls_platform_zeroize(next, sizeof(next));
  return rc;
}

static void direction_free(struct tunnel_record_direction *d) {
  aead_free(d);
  mbedtls_platform_zeroize(d, sizeof(*d));
}

static int direction_init(struct tunnel_record_direction *d, enum tunnel_cipher cipher, const unsigned char *secret,
                          const unsigned char *iv) {
  memset(d, 0, sizeof(*d));
  d->cipher = cipher;
  aead_init(d);
  memcpy(d->secret, secret, TUNNEL_RECORD_SECRET_LEN);
  memcpy(d->iv, iv, TUNNEL_RECORD_IV_LEN);
  int rc = install_key(d);
  if (rc != TUNNEL_RECORD_OK) {
    direction_free(d);
  }
  return rc;
}

// Ratchets when the next record starts a new epoch, then writes its nonce
static int next_nonce(struct tunnel_record_direction *d, unsigned char *nonce) {
  if (d->number != 0 && d->number % TUNNEL_RECORDS_PER_KEY == 0) {
    int rc = ratchet(d);
    if (rc != TUNNEL_RECORD_OK) {
      return rc;
    }
  }
  memcpy(nonce, d->iv, TUNNEL_RECORD_IV_LEN);
  for (int i = 0; i < 8; i++) {
    nonce[TUNNEL_RECORD_IV_LEN - 1 - i] ^= (unsigned char)(d->number >> (8 * i));
  }
  return TUNNEL_RECORD_OK;
}

static int aead_seal(struct tunnel_record_direction *d, const unsigned char *nonce, const unsigned char *aad,
                     const unsigned char *in, size_t len, unsigned char *out, unsigned char *tag) {
  int rc = -1;
  switch (d->cipher) {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
  case TUNNEL_CIPHER_AES256GCM:
    rc = mbedtls_gcm_crypt_and_tag(&d->aead.gcm, MBEDTLS_GCM_ENCRYPT, len, nonce, TUNNEL_RECORD_IV_LEN, aad,
                                   TUNNEL_RECORD_HEADER_LEN, in, out, TUNNEL_RECORD_TAG_LEN, tag);
    break;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    rc = mbedtls_chachapoly_encrypt_and_tag(&d->aead.chachapoly, len, nonce, aad, TUNNEL_RECORD_HEADER_LEN, in, out,
                                            tag);
    break;
#endif
  default:
    return TUNNEL_RECORD_ERR_UNSUPPORTED;
  }
  return rc == 0 ? TUNNEL_RECORD_OK : TUNNEL_RECORD_ERR_CRYPTO;
}

static int aead_open(struct tunnel_record_direction *d, const unsigned char *nonce, const unsigned char *aad,
                     unsigned char *data, size_t len, const unsigned char *tag) {
  int rc = -1;
  int auth_failed = -1;
  switch (d->cipher) {
#if defined(TUNNEL_RECORDS_HAVE_AES256GCM)
  case TUNNEL_CIPHER_AES256GCM:
    rc = mbedtls_gcm_auth_decrypt(&d->aead.gcm, len, nonce, TUNNEL_RECORD_IV_LEN, aad, TUNNEL_RECORD_HEADER_LEN, tag,
                                  TUNNEL_RECORD_TAG_LEN, data, data);
    auth_failed = MBEDTLS_ERR_GCM_AUTH_FAILED;
    break;
#endif
#if defined(TUNNEL_RECORDS_HAVE_CHACHA20POLY1305)
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    rc = mbedtls_chachapoly_auth_decrypt(&d->aead.chachapoly, len, nonce, aad, TUNNEL_RECORD_HEADER_LEN, tag, data,
                                         data);
    auth_failed = MBEDTLS_ERR_CHACHAPOLY_AUTH_FAILED;
    break;
#endif
  default:
    return TUNNEL_RECORD_ERR_UNSUPPORTED;
  }
  if (rc == 0) {
    return TUNNEL_RECORD_OK;
  }
  return rc == auth_failed ? TUNNEL_RECORD_ERR_AUTH : TUNNEL_RECORD_ERR_CRYPTO;
}

int tunnel_record_sealer_init(struct tunnel_record_sealer *s, enum tunnel_cipher cipher, const unsigned char *secret,
                              const unsigned char *iv) {
  s->state = STATE_NONE;
  int rc = direction_init(&s->dir, cipher, secret, iv);
  if (rc == TUNNEL_RECORD_OK) {
    s->state = STATE_OPEN;
  }
  return rc;
}

static int sealer_check(const struct tunnel_record_sealer *s) {
  if (s->state == STATE_OPEN) {
    return TUNNEL_RECORD_OK;
  }
  return s->state == STATE_DONE ? TUNNEL_RECORD_ERR_FINISHED : TUNNEL_RECORD_ERR_FAILED;
}

static int seal_record(struct tunnel_record_sealer *s, const unsigned char *plaintext, size_t len, unsigned char *out) {
  unsigned char nonce[TUNNEL_RECORD_IV_LEN];
  int rc = next_nonce(&s->dir, nonce);
  if (rc == TUNNEL_RECORD_OK) {
    out[0] = (unsigned char)(len >> 8);
    out[1] = (unsigned char)len;
    rc = aead_seal(&s->dir, nonce, out, plaintext, len, out + TUNNEL_RECORD_HEADER_LEN,
                   out + TUNNEL_RECORD_HEADER_LEN + len);
  }
  if (rc != TUNNEL_RECORD_OK) {
    s->state = STATE_FAILED;
    return rc;
  }
  s->dir.number++;
  return (int)(len + TUNNEL_RECORD_OVERHEAD);
}

int tunnel_record_seal(struct tunnel_record_sealer *s, const unsigned char *plaintext, size_t len, unsigned char *out,
                       size_t out_size) {
  int rc = sealer_check(s);
  if (rc != TUNNEL_RECORD_OK) {
    return rc;
  }
  if (len == 0 || len > TUNNEL_RECORD_MAX_PLAINTEXT || out_size < len + TUNNEL_RECORD_OVERHEAD) {
    return TUNNEL_RECORD_ERR_ARGUMENT;
  }
  return seal_record(s, plaintext, len, out);
}

int tunnel_record_finish(struct tunnel_record_sealer *s, unsigned char *out, size_t out_size) {
  int rc = sealer_check(s);
  if (rc != TUNNEL_RECORD_OK) {
    return rc;
  }
  if (out_size < TUNNEL_RECORD_OVERHEAD) {
    return TUNNEL_RECORD_ERR_ARGUMENT;
  }
  rc = seal_record(s, out + TUNNEL_RECORD_HEADER_LEN, 0, out);
  if (rc > 0) {
    s->state = STATE_DONE;
  }
  return rc;
}

void tunnel_record_sealer_free(struct tunnel_record_sealer *s) {
  direction_free(&s->dir);
  s->state = STATE_NONE;
}

int tunnel_record_opener_init(struct tunnel_record_opener *o, enum tunnel_cipher cipher, const unsigned char *secret,
                              const unsigned char *iv, unsigned char *frame, size_t frame_size) {
  o->frame = NULL;
  o->have = 0;
  o->state = STATE_NONE;
  if (frame_size < TUNNEL_RECORD_MAX_FRAME) {
    memset(&o->dir, 0, sizeof(o->dir));
    return TUNNEL_RECORD_ERR_ARGUMENT;
  }
  int rc = direction_init(&o->dir, cipher, secret, iv);
  if (rc == TUNNEL_RECORD_OK) {
    o->frame = frame;
    o->state = STATE_OPEN;
  }
  return rc;
}

static int opener_fail(struct tunnel_record_opener *o, int rc) {
  o->state = STATE_FAILED;
  return rc;
}

int tunnel_record_open(struct tunnel_record_opener *o, const unsigned char *in, size_t in_len, size_t *consumed,
                       const unsigned char **plaintext, size_t *plaintext_len) {
  *consumed = 0;
  *plaintext = NULL;
  *plaintext_len = 0;
  if (o->state == STATE_DONE && in_len == 0) {
    return TUNNEL_RECORD_NEED_MORE;
  }
  if (o->state == STATE_DONE) {
    return opener_fail(o, TUNNEL_RECORD_ERR_AFTER_END);
  }
  if (o->state != STATE_OPEN) {
    return TUNNEL_RECORD_ERR_FAILED;
  }

  size_t used = 0;
  while (o->have < TUNNEL_RECORD_HEADER_LEN && used < in_len) {
    o->frame[o->have++] = in[used++];
  }
  *consumed = used;
  if (o->have < TUNNEL_RECORD_HEADER_LEN) {
    return TUNNEL_RECORD_NEED_MORE;
  }
  const size_t len = ((size_t)o->frame[0] << 8) | o->frame[1];
  if (len > TUNNEL_RECORD_MAX_PLAINTEXT) {
    return opener_fail(o, TUNNEL_RECORD_ERR_LENGTH);
  }
  const size_t frame_len = len + TUNNEL_RECORD_OVERHEAD;
  size_t take = frame_len - o->have;
  if (take > in_len - used) {
    take = in_len - used;
  }
  memcpy(o->frame + o->have, in + used, take);
  o->have += take;
  used += take;
  *consumed = used;
  if (o->have < frame_len) {
    return TUNNEL_RECORD_NEED_MORE;
  }

  o->have = 0;
  unsigned char nonce[TUNNEL_RECORD_IV_LEN];
  int rc = next_nonce(&o->dir, nonce);
  if (rc == TUNNEL_RECORD_OK) {
    rc = aead_open(&o->dir, nonce, o->frame, o->frame + TUNNEL_RECORD_HEADER_LEN, len,
                   o->frame + TUNNEL_RECORD_HEADER_LEN + len);
  }
  if (rc != TUNNEL_RECORD_OK) {
    return opener_fail(o, rc);
  }
  o->dir.number++;
  if (len == 0) {
    o->state = STATE_DONE;
  }
  *plaintext = o->frame + TUNNEL_RECORD_HEADER_LEN;
  *plaintext_len = len;
  return TUNNEL_RECORD_OK;
}

bool tunnel_record_opener_ended(const struct tunnel_record_opener *o) { return o->state == STATE_DONE; }

void tunnel_record_opener_free(struct tunnel_record_opener *o) {
  direction_free(&o->dir);
  if (o->frame != NULL) {
    mbedtls_platform_zeroize(o->frame, TUNNEL_RECORD_MAX_FRAME);
  }
  o->frame = NULL;
  o->have = 0;
  o->state = STATE_NONE;
}
