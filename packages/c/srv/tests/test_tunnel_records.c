// Catalogue: features/tunnel_cipher_negotiation/record_layer.md
#include "tunnel_record_vectors.h"
#include <mbedtls/aes.h>
#include <mbedtls/md.h>
#include <srv/tunnel_records.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// The interval tunnel_records.c is built with: its default, or the test
// build's own definition
#ifndef TUNNEL_RECORDS_PER_KEY
#define TUNNEL_RECORDS_PER_KEY 65536
#endif

#define CHECK(cond, ...)                                                                                               \
  do {                                                                                                                 \
    if (!(cond)) {                                                                                                     \
      printf("  FAIL %s:%d: ", __FILE__, __LINE__);                                                                    \
      printf(__VA_ARGS__);                                                                                             \
      printf("\n");                                                                                                    \
      failures++;                                                                                                      \
    }                                                                                                                  \
  } while (0)

// The exit code ctest reads as a skipped test
#define SKIPPED 77

static struct vectors v;

static const enum tunnel_cipher ciphers[] = {TUNNEL_CIPHER_AES256GCM, TUNNEL_CIPHER_CHACHA20POLY1305};
#define CIPHER_COUNT (sizeof(ciphers) / sizeof(ciphers[0]))

static const struct vector_cipher *listed_for(enum tunnel_cipher cipher) {
  return cipher == TUNNEL_CIPHER_AES256GCM ? &v.aes256gcm : &v.chacha20poly1305;
}

static void print_hex(const char *label, const unsigned char *b, size_t n) {
  printf("  %s: ", label);
  for (size_t i = 0; i < n; i++) {
    printf("%02x", b[i]);
  }
  printf("\n");
}

static const unsigned char other_secret[32] = {0xff, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b,
                                               0x0c, 0x0d, 0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16,
                                               0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x20};
static const unsigned char other_iv[12] = {0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6, 0x07, 0x18, 0x29, 0x3a, 0x4b, 0x5d};

// The nonce for record n, computed here apart from the module
static void reference_nonce(uint64_t n, unsigned char *nonce) {
  memcpy(nonce, v.iv, 12);
  for (int i = 0; i < 8; i++) {
    nonce[4 + i] ^= (unsigned char)(n >> (56 - 8 * i));
  }
}

// The frame for plaintext under key and nonce, from mbedtls directly
static int reference_frame(enum tunnel_cipher cipher, const unsigned char *key, const unsigned char *nonce,
                           const unsigned char *plain, size_t len, unsigned char *out) {
  out[0] = (unsigned char)(len >> 8);
  out[1] = (unsigned char)len;
  int rc = -1;
  if (cipher == TUNNEL_CIPHER_AES256GCM) {
    mbedtls_gcm_context g;
    mbedtls_gcm_init(&g);
    rc = mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, 256);
    if (rc == 0) {
      rc = mbedtls_gcm_crypt_and_tag(&g, MBEDTLS_GCM_ENCRYPT, len, nonce, 12, out, 2, plain, out + 2, 16, out + 2 + len);
    }
    mbedtls_gcm_free(&g);
  } else {
    mbedtls_chachapoly_context c;
    mbedtls_chachapoly_init(&c);
    rc = mbedtls_chachapoly_setkey(&c, key);
    if (rc == 0) {
      rc = mbedtls_chachapoly_encrypt_and_tag(&c, len, nonce, out, 2, plain, out + 2, out + 2 + len);
    }
    mbedtls_chachapoly_free(&c);
  }
  return rc;
}

static int test_vectors_file_read(void) {
  int failures = 0;
  printf("vectors: %s\n", TUNNEL_VECTORS_JSON);
  CHECK(vectors_read(TUNNEL_VECTORS_JSON, &v), "the vectors file did not read");
  CHECK(v.aes256gcm.count == 5, "aes256gcm has %zu records, expected 5", v.aes256gcm.count);
  CHECK(v.chacha20poly1305.count == 5, "chacha20poly1305 has %zu records, expected 5", v.chacha20poly1305.count);
  CHECK(v.records_per_key == 65536, "recordsPerKey is %llu", (unsigned long long)v.records_per_key);
  const uint64_t shape[5] = {65535, 65536, 65537, 131072, 131073};
  for (size_t i = 0; i < 5 && i < v.aes256gcm.count && i < v.chacha20poly1305.count; i++) {
    CHECK(v.aes256gcm.records[i].record == shape[i] && v.chacha20poly1305.records[i].record == shape[i],
          "listed record %zu is not record %llu", i, (unsigned long long)shape[i]);
  }
  CHECK(v.aes256gcm.records[4].plaintext_len == 0 && v.chacha20poly1305.records[4].plaintext_len == 0,
        "the last listed record is not the end record");
  if (v.aes256gcm.count > 0) {
    printf("  first aes256gcm record %llu, ", (unsigned long long)v.aes256gcm.records[0].record);
    print_hex("frame", v.aes256gcm.records[0].frame, v.aes256gcm.records[0].frame_len);
  }
  return failures;
}

static int test_cipher_names(void) {
  int failures = 0;
  CHECK(tunnel_cipher_parse("aes256gcm") == TUNNEL_CIPHER_AES256GCM, "aes256gcm");
  CHECK(tunnel_cipher_parse("chacha20poly1305") == TUNNEL_CIPHER_CHACHA20POLY1305, "chacha20poly1305");
  const char *unknown[] = {"", "AES256GCM", "aes256gcm ", "aes256", "chacha20poly1305x", "aes128gcm", "aes-ctr"};
  for (size_t i = 0; i < sizeof(unknown) / sizeof(unknown[0]); i++) {
    CHECK(tunnel_cipher_parse(unknown[i]) == TUNNEL_CIPHER_UNKNOWN, "'%s' parsed as a cipher", unknown[i]);
  }
  CHECK(tunnel_cipher_parse(NULL) == TUNNEL_CIPHER_UNKNOWN, "NULL parsed as a cipher");
  CHECK(strcmp(tunnel_cipher_name(TUNNEL_CIPHER_AES256GCM), "aes256gcm") == 0, "aes256gcm name");
  CHECK(strcmp(tunnel_cipher_name(TUNNEL_CIPHER_CHACHA20POLY1305), "chacha20poly1305") == 0, "chacha name");
  CHECK(tunnel_cipher_name(TUNNEL_CIPHER_UNKNOWN) == NULL, "unknown has a name");
  CHECK(!tunnel_cipher_is_supported(TUNNEL_CIPHER_UNKNOWN), "unknown is supported");
  for (size_t i = 0; i < CIPHER_COUNT; i++) {
    printf("cipher %s supported by this build: %s\n", tunnel_cipher_name(ciphers[i]),
           tunnel_cipher_is_supported(ciphers[i]) ? "yes" : "no");
  }
  return failures;
}

// The reference construction here reproduces the vectors file, so the
// interval build can trust it for records the file does not list
static int test_reference_matches_vectors(void) {
  int failures = 0;
  static const unsigned char key_label[] = "at_chops aead record key\x01";
  static const unsigned char update_label[] = "at_chops aead record secret\x01";
  CHECK(v.key_label_len == sizeof(key_label) - 1 && memcmp(v.key_label, key_label, v.key_label_len) == 0,
        "key label differs from the file");
  CHECK(v.update_label_len == sizeof(update_label) - 1 &&
            memcmp(v.update_label, update_label, v.update_label_len) == 0,
        "update label differs from the file");
  const mbedtls_md_info_t *md = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
  unsigned char secret[32], key[32], next[32];
  memcpy(secret, v.secret, 32);
  for (int e = 0; e < 3; e++) {
    CHECK(memcmp(secret, v.secrets[e], 32) == 0, "secret_%d differs", e);
    mbedtls_md_hmac(md, secret, 32, key_label, sizeof(key_label) - 1, key);
    CHECK(memcmp(key, v.keys[e], 32) == 0, "key_%d differs", e);
    mbedtls_md_hmac(md, secret, 32, update_label, sizeof(update_label) - 1, next);
    memcpy(secret, next, 32);
  }
  for (size_t c = 0; c < CIPHER_COUNT; c++) {
    if (!tunnel_cipher_is_supported(ciphers[c])) {
      continue;
    }
    const struct vector_cipher *listed = listed_for(ciphers[c]);
    for (size_t i = 0; i < listed->count; i++) {
      const struct vector_record *r = &listed->records[i];
      unsigned char nonce[12], frame[VECTORS_MAX_FRAME];
      reference_nonce(r->record, nonce);
      CHECK(memcmp(nonce, r->nonce, 12) == 0, "nonce of record %llu", (unsigned long long)r->record);
      CHECK(r->epoch == (int)(r->record / 65536), "epoch of record %llu", (unsigned long long)r->record);
      CHECK(reference_frame(ciphers[c], v.keys[r->epoch], nonce, r->plaintext, r->plaintext_len, frame) == 0,
            "reference seal");
      CHECK(r->frame_len == r->plaintext_len + 18 && memcmp(frame, r->frame, r->frame_len) == 0,
            "%s reference frame of record %llu", tunnel_cipher_name(ciphers[c]), (unsigned long long)r->record);
    }
  }
  return failures;
}

static const unsigned char filler = 0x00;

// The plaintext of record n in a stream shaped like the vectors file, its
// listed records at I-1, I, I+1, 2I and the end record at 2I+1
static const struct vector_record *shaped_record(const struct vector_cipher *listed, uint64_t n, uint64_t interval) {
  const uint64_t at[5] = {interval - 1, interval, interval + 1, 2 * interval, 2 * interval + 1};
  for (size_t i = 0; i < 5 && i < listed->count; i++) {
    if (n == at[i]) {
      return &listed->records[i];
    }
  }
  return NULL;
}

// Seals and opens records 0 to 2I+1 with I = TUNNEL_RECORDS_PER_KEY. With
// the shipped interval each listed frame must equal the file's; with a
// lowered one every frame must equal the reference under the file's keys,
// so only the interval differs.
static int test_construction_across_two_key_changes(enum tunnel_cipher only) {
  int failures = 0;
  const uint64_t interval = TUNNEL_RECORDS_PER_KEY;
  const bool shipped = interval == v.records_per_key;
  for (size_t c = 0; c < CIPHER_COUNT; c++) {
    const enum tunnel_cipher cipher = ciphers[c];
    if (only != TUNNEL_CIPHER_UNKNOWN && cipher != only) {
      continue;
    }
    if (!tunnel_cipher_is_supported(cipher)) {
      printf("construction: %s not supported by this build, skipped\n", tunnel_cipher_name(cipher));
      continue;
    }
    const struct vector_cipher *listed = listed_for(cipher);
    struct tunnel_record_sealer s;
    struct tunnel_record_opener o;
    unsigned char frame_buf[TUNNEL_RECORD_MAX_FRAME];
    CHECK(tunnel_record_sealer_init(&s, cipher, v.secret, v.iv) == TUNNEL_RECORD_OK, "sealer init");
    CHECK(tunnel_record_opener_init(&o, cipher, v.secret, v.iv, frame_buf, sizeof(frame_buf)) == TUNNEL_RECORD_OK,
          "opener init");
    const clock_t start = clock();
    size_t compared = 0, opened = 0, mismatches = 0;
    const uint64_t last = 2 * interval + 1;
    for (uint64_t n = 0; n <= last; n++) {
      const struct vector_record *r = shaped_record(listed, n, interval);
      const unsigned char *plain = r != NULL ? r->plaintext : &filler;
      const size_t len = r != NULL ? r->plaintext_len : 1;
      unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
      const int flen = len == 0 ? tunnel_record_finish(&s, frame, sizeof(frame))
                                : tunnel_record_seal(&s, plain, len, frame, sizeof(frame));
      if (flen != (int)(len + 18)) {
        CHECK(false, "%s record %llu sealed to %d", tunnel_cipher_name(cipher), (unsigned long long)n, flen);
        break;
      }
      if (shipped && r != NULL) {
        compared++;
        if ((size_t)flen != r->frame_len || memcmp(frame, r->frame, r->frame_len) != 0) {
          mismatches++;
          printf("  %s record %llu: ", tunnel_cipher_name(cipher), (unsigned long long)n);
          print_hex("sealed", frame, (size_t)flen);
        } else if (n == last) {
          printf("  %s end record %llu matches: ", tunnel_cipher_name(cipher), (unsigned long long)n);
          print_hex("frame", frame, (size_t)flen);
        }
      } else if (!shipped) {
        unsigned char expected[TUNNEL_RECORD_MAX_FRAME], nonce[12];
        reference_nonce(n, nonce);
        reference_frame(cipher, v.keys[n / interval], nonce, plain, len, expected);
        compared++;
        if (memcmp(frame, expected, (size_t)flen) != 0) {
          mismatches++;
          printf("  %s record %llu differs from the reference under key_%llu\n", tunnel_cipher_name(cipher),
                 (unsigned long long)n, (unsigned long long)(n / interval));
        }
      }
      size_t used = 0, plen = 0;
      const unsigned char *p = NULL;
      const int orc = tunnel_record_open(&o, frame, (size_t)flen, &used, &p, &plen);
      if (orc != TUNNEL_RECORD_OK || used != (size_t)flen || plen != len || (len > 0 && memcmp(p, plain, len) != 0)) {
        CHECK(false, "%s record %llu opened with %d", tunnel_cipher_name(cipher), (unsigned long long)n, orc);
        break;
      }
      opened++;
      if (n == interval) {
        CHECK(memcmp(s.dir.secret, v.secrets[1], 32) == 0 && memcmp(o.dir.secret, v.secrets[1], 32) == 0,
              "at record I both hold secret_1");
      }
    }
    const double seconds = (double)(clock() - start) / CLOCKS_PER_SEC;
    const size_t expected_compared = shipped ? listed->count : (size_t)(last + 1);
    CHECK(compared == expected_compared, "%s compared %zu frames, expected %zu", tunnel_cipher_name(cipher), compared,
          expected_compared);
    CHECK(mismatches == 0, "Each implementation derives the same keys: %s: %zu frames differ",
          tunnel_cipher_name(cipher), mismatches);
    CHECK(opened == (size_t)(last + 1), "A direction changes its key every 65536 records: %s opened %zu records",
          tunnel_cipher_name(cipher), opened);
    CHECK(tunnel_record_opener_ended(&o), "%s end record not seen", tunnel_cipher_name(cipher));
    CHECK(memcmp(s.dir.secret, v.secrets[2], 32) == 0,
          "A direction changes its key every 65536 records: sealer does not hold secret_2 after two key changes");
    CHECK(memcmp(s.dir.secret, v.secrets[0], 32) != 0 && memcmp(s.dir.secret, v.secrets[1], 32) != 0,
          "sealer still holds an earlier secret");
    printf("construction (Each implementation derives the same keys; A direction changes its key every 65536 "
           "records): %s interval %llu, records 0..%llu, %zu frames compared (%s), %.3f s CPU\n",
           tunnel_cipher_name(cipher), (unsigned long long)interval, (unsigned long long)last, compared,
           shipped ? "vectors file" : "reference under the file's keys", seconds);
    tunnel_record_sealer_free(&s);
    tunnel_record_opener_free(&o);
  }
  return failures;
}

// Seals a stream of records of the given lengths and the end record into
// out; returns its length and writes the plaintext to plain
static size_t seal_stream(enum tunnel_cipher cipher, const unsigned char *secret, const unsigned char *iv,
                          const size_t *lens, size_t count, bool finish, unsigned char *out, unsigned char *plain,
                          size_t *plain_len) {
  struct tunnel_record_sealer s;
  if (tunnel_record_sealer_init(&s, cipher, secret, iv) != TUNNEL_RECORD_OK) {
    return 0;
  }
  size_t off = 0, poff = 0;
  for (size_t i = 0; i < count; i++) {
    for (size_t j = 0; j < lens[i]; j++) {
      plain[poff + j] = (unsigned char)(i * 31 + j * 7 + 1);
    }
    const int n = tunnel_record_seal(&s, plain + poff, lens[i], out + off, TUNNEL_RECORD_MAX_FRAME);
    if (n <= 0) {
      tunnel_record_sealer_free(&s);
      return 0;
    }
    off += (size_t)n;
    poff += lens[i];
  }
  if (finish) {
    off += (size_t)tunnel_record_finish(&s, out + off, TUNNEL_RECORD_MAX_FRAME);
  }
  tunnel_record_sealer_free(&s);
  *plain_len = poff;
  return off;
}

struct open_result {
  int rc;
  size_t records;
  size_t plain_len;
  bool ended;
};

// Feeds chunk to o the way a socket reader would, appending plaintext
static int feed(struct tunnel_record_opener *o, const unsigned char *chunk, size_t len, unsigned char *plain,
                struct open_result *res) {
  size_t off = 0;
  for (;;) {
    size_t used = 0, plen = 0;
    const unsigned char *p = (const unsigned char *)"x";
    const int rc = tunnel_record_open(o, chunk + off, len - off, &used, &p, &plen);
    off += used;
    if (rc < 0) {
      if (p != NULL || plen != 0) {
        printf("  a failing call released bytes\n");
        return -100;
      }
      return rc;
    }
    if (rc == TUNNEL_RECORD_NEED_MORE) {
      return off == len ? rc : -101;
    }
    memcpy(plain + res->plain_len, p, plen);
    res->plain_len += plen;
    res->records++;
  }
}

// Opens stream as the chunks split at the given cut points
static struct open_result open_split(enum tunnel_cipher cipher, const unsigned char *secret, const unsigned char *iv,
                                     const unsigned char *stream, size_t len, const size_t *cuts, size_t ncuts,
                                     unsigned char *plain) {
  struct open_result res = {0, 0, 0, false};
  struct tunnel_record_opener o;
  unsigned char frame_buf[TUNNEL_RECORD_MAX_FRAME];
  res.rc = tunnel_record_opener_init(&o, cipher, secret, iv, frame_buf, sizeof(frame_buf));
  if (res.rc != TUNNEL_RECORD_OK) {
    return res;
  }
  size_t from = 0;
  for (size_t i = 0; i <= ncuts; i++) {
    const size_t to = i < ncuts ? cuts[i] : len;
    res.rc = feed(&o, stream + from, to - from, plain, &res);
    if (res.rc < 0) {
      break;
    }
    from = to;
  }
  res.ended = tunnel_record_opener_ended(&o);
  tunnel_record_opener_free(&o);
  return res;
}

static unsigned char stream[4 * TUNNEL_RECORD_MAX_FRAME + 64];
static unsigned char sent[4 * TUNNEL_RECORD_MAX_FRAME];
static unsigned char got[4 * TUNNEL_RECORD_MAX_FRAME];

static int test_round_trips_and_resplits(enum tunnel_cipher cipher) {
  int failures = 0;
  const char *name = tunnel_cipher_name(cipher);
  struct tunnel_record_sealer s;
  unsigned char out[TUNNEL_RECORD_MAX_FRAME + 1];
  unsigned char big[TUNNEL_RECORD_MAX_PLAINTEXT + 1];
  memset(big, 0x5a, sizeof(big));
  CHECK(tunnel_record_sealer_init(&s, cipher, v.secret, v.iv) == TUNNEL_RECORD_OK, "%s sealer init", name);
  CHECK(tunnel_record_seal(&s, big, 0, out, sizeof(out)) == TUNNEL_RECORD_ERR_ARGUMENT, "%s sealed 0 bytes", name);
  CHECK(tunnel_record_seal(&s, big, 1401, out, sizeof(out)) == TUNNEL_RECORD_ERR_ARGUMENT, "%s sealed 1401", name);
  CHECK(tunnel_record_seal(&s, big, 10, out, 27) == TUNNEL_RECORD_ERR_ARGUMENT, "%s sealed into a short buffer",
        name);
  CHECK(tunnel_record_finish(&s, out, 17) == TUNNEL_RECORD_ERR_ARGUMENT, "%s finished into a short buffer", name);
  CHECK(tunnel_record_seal(&s, big, 10, out, 28) == 28, "%s sealed 10 bytes into an exact buffer", name);
  tunnel_record_sealer_free(&s);

  // The refused calls above took no record number
  {
    unsigned char first[28];
    struct tunnel_record_sealer fresh;
    tunnel_record_sealer_init(&fresh, cipher, v.secret, v.iv);
    tunnel_record_seal(&fresh, big, 10, first, sizeof(first));
    tunnel_record_sealer_free(&fresh);
    CHECK(memcmp(first, out, 28) == 0, "%s a refused seal moved the record number", name);
  }

  // In place: out + 2 is the plaintext
  {
    unsigned char inplace[2 + 5 + 16];
    unsigned char separate[2 + 5 + 16];
    struct tunnel_record_sealer a, b;
    tunnel_record_sealer_init(&a, cipher, v.secret, v.iv);
    tunnel_record_sealer_init(&b, cipher, v.secret, v.iv);
    memcpy(inplace + 2, "hello", 5);
    CHECK(tunnel_record_seal(&a, inplace + 2, 5, inplace, sizeof(inplace)) == 23, "%s in place", name);
    CHECK(tunnel_record_seal(&b, (const unsigned char *)"hello", 5, separate, sizeof(separate)) == 23, "%s apart",
          name);
    CHECK(memcmp(inplace, separate, sizeof(inplace)) == 0, "%s sealing in place differs", name);
    tunnel_record_sealer_free(&a);
    tunnel_record_sealer_free(&b);
  }

  const size_t sizes[] = {1, 1399, 1400};
  for (size_t i = 0; i < 3; i++) {
    size_t plen = 0;
    const size_t len = seal_stream(cipher, v.secret, v.iv, &sizes[i], 1, true, stream, sent, &plen);
    CHECK(len == sizes[i] + 36, "%s stream of %zu is %zu bytes", name, sizes[i], len);
    struct open_result r = open_split(cipher, v.secret, v.iv, stream, len, NULL, 0, got);
    CHECK(r.rc == TUNNEL_RECORD_NEED_MORE && r.records == 2 && r.plain_len == sizes[i] &&
              memcmp(got, sent, sizes[i]) == 0 && r.ended,
          "%s round trip of %zu: rc %d records %zu", name, sizes[i], r.rc, r.records);
  }

  const size_t lens[] = {1, 1399, 1400, 7};
  size_t plen = 0;
  const size_t len = seal_stream(cipher, v.secret, v.iv, lens, 4, true, stream, sent, &plen);
  CHECK(len == plen + 5 * 18, "%s stream length %zu", name, len);
  size_t bad = 0;
  for (size_t cut = 0; cut <= len; cut++) {
    struct open_result r = open_split(cipher, v.secret, v.iv, stream, len, &cut, 1, got);
    if (r.rc != TUNNEL_RECORD_NEED_MORE || r.records != 5 || r.plain_len != plen || memcmp(got, sent, plen) != 0 ||
        !r.ended) {
      if (bad++ < 3) {
        printf("  %s split at %zu: rc %d records %zu\n", name, cut, r.rc, r.records);
      }
    }
  }
  CHECK(bad == 0, "%s %zu of %zu single splits failed", name, bad, len + 1);

  static size_t every[4 * TUNNEL_RECORD_MAX_FRAME + 64];
  for (size_t i = 0; i < len; i++) {
    every[i] = i + 1;
  }
  struct open_result r = open_split(cipher, v.secret, v.iv, stream, len, every, len - 1, got);
  CHECK(r.rc == TUNNEL_RECORD_NEED_MORE && r.records == 5 && r.plain_len == plen && memcmp(got, sent, plen) == 0 &&
            r.ended,
        "%s one byte at a time: rc %d records %zu", name, r.rc, r.records);
  printf("round trips: %s sizes 1, 1399, 1400; %zu single splits and one byte at a time over %zu bytes\n", name,
         len + 1, len);
  return failures;
}

static int open_all(enum tunnel_cipher cipher, const unsigned char *secret, const unsigned char *iv,
                    const unsigned char *in, size_t len, struct open_result *res) {
  struct open_result r = open_split(cipher, secret, iv, in, len, NULL, 0, got);
  *res = r;
  return r.rc;
}

static int test_refusals(enum tunnel_cipher cipher) {
  int failures = 0;
  const char *name = tunnel_cipher_name(cipher);
  const size_t lens[] = {10, 3};
  size_t plen = 0;
  unsigned char copy[sizeof(stream)];
  const size_t len = seal_stream(cipher, v.secret, v.iv, lens, 2, true, stream, sent, &plen);
  struct open_result r;
  const size_t first = 10 + 18, second = 3 + 18;

  CHECK(open_all(cipher, v.secret, v.iv, stream, len, &r) == TUNNEL_RECORD_NEED_MORE && r.ended && r.records == 3,
        "%s control stream did not open: %d", name, r.rc);

  memcpy(copy, stream, len);
  copy[2 + 4] ^= 0x01;
  CHECK(open_all(cipher, v.secret, v.iv, copy, len, &r) == TUNNEL_RECORD_ERR_AUTH && r.plain_len == 0 && !r.ended,
        "%s flipped ciphertext bit: %d", name, r.rc);

  memcpy(copy, stream, len);
  copy[first - 1] ^= 0x80;
  CHECK(open_all(cipher, v.secret, v.iv, copy, len, &r) == TUNNEL_RECORD_ERR_AUTH && r.plain_len == 0,
        "%s flipped tag bit: %d", name, r.rc);

  memcpy(copy, stream, len);
  copy[1] = 9;
  CHECK(open_all(cipher, v.secret, v.iv, copy, len, &r) == TUNNEL_RECORD_ERR_AUTH && r.plain_len == 0,
        "%s length 10 changed to 9: %d", name, r.rc);
  memcpy(copy, stream, len);
  copy[1] = 11;
  CHECK(open_all(cipher, v.secret, v.iv, copy, len, &r) == TUNNEL_RECORD_ERR_AUTH && r.plain_len == 0,
        "%s length 10 changed to 11: %d", name, r.rc);
  CHECK(open_all(cipher, v.secret, v.iv, copy, first, &r) == TUNNEL_RECORD_NEED_MORE && !r.ended && r.records == 0,
        "%s length 10 changed to 11, input ends: %d", name, r.rc);

  const unsigned char too_long[][2] = {{0x05, 0x79}, {0xff, 0xff}};
  for (size_t i = 0; i < 2; i++) {
    CHECK(open_all(cipher, v.secret, v.iv, too_long[i], 2, &r) == TUNNEL_RECORD_ERR_LENGTH,
          "%s length %02x%02x alone: %d", name, too_long[i][0], too_long[i][1], r.rc);
    size_t cut = 1;
    struct open_result s = open_split(cipher, v.secret, v.iv, too_long[i], 2, &cut, 1, got);
    CHECK(s.rc == TUNNEL_RECORD_ERR_LENGTH, "%s length %02x%02x one byte at a time: %d", name, too_long[i][0],
          too_long[i][1], s.rc);
  }
  {
    struct tunnel_record_opener o;
    unsigned char frame_buf[TUNNEL_RECORD_MAX_FRAME];
    tunnel_record_opener_init(&o, cipher, v.secret, v.iv, frame_buf, sizeof(frame_buf));
    size_t used = 0, n = 0;
    const unsigned char *p = NULL;
    CHECK(tunnel_record_open(&o, (const unsigned char *)"\x05", 1, &used, &p, &n) == TUNNEL_RECORD_NEED_MORE,
          "%s first length byte", name);
    CHECK(tunnel_record_open(&o, (const unsigned char *)"\x79\x00\x00", 3, &used, &p, &n) == TUNNEL_RECORD_ERR_LENGTH &&
              used == 1,
          "%s refused 1401 only after reading %zu more bytes", name, used);
    tunnel_record_opener_free(&o);
  }
  CHECK(open_all(cipher, v.secret, v.iv, (const unsigned char *)"\x05\x78", 2, &r) == TUNNEL_RECORD_NEED_MORE,
        "%s length 1400 refused: %d", name, r.rc);

  memcpy(copy, stream, first);
  memcpy(copy + first, stream, first);
  CHECK(open_all(cipher, v.secret, v.iv, copy, 2 * first, &r) == TUNNEL_RECORD_ERR_AUTH && r.records == 1,
        "%s duplicated record: %d", name, r.rc);

  memcpy(copy, stream + first, second);
  memcpy(copy + second, stream, first);
  CHECK(open_all(cipher, v.secret, v.iv, copy, second + first, &r) == TUNNEL_RECORD_ERR_AUTH && r.records == 0,
        "%s records out of order: %d", name, r.rc);

  CHECK(open_all(cipher, other_secret, v.iv, stream, len, &r) == TUNNEL_RECORD_ERR_AUTH && r.records == 0,
        "%s another secret: %d", name, r.rc);
  CHECK(open_all(cipher, v.secret, other_iv, stream, len, &r) == TUNNEL_RECORD_ERR_AUTH && r.records == 0,
        "%s another IV: %d", name, r.rc);
  {
    const enum tunnel_cipher other =
        cipher == TUNNEL_CIPHER_AES256GCM ? TUNNEL_CIPHER_CHACHA20POLY1305 : TUNNEL_CIPHER_AES256GCM;
    if (tunnel_cipher_is_supported(other)) {
      CHECK(open_all(other, v.secret, v.iv, stream, len, &r) == TUNNEL_RECORD_ERR_AUTH, "%s opened as the other cipher",
            name);
    }
  }

  memcpy(copy, stream, len);
  copy[len] = 0x00;
  CHECK(open_all(cipher, v.secret, v.iv, copy, len + 1, &r) == TUNNEL_RECORD_ERR_AFTER_END && r.records == 3 &&
            !r.ended,
        "%s byte after the end record, same chunk: %d", name, r.rc);
  {
    size_t cut = len;
    struct open_result s = open_split(cipher, v.secret, v.iv, copy, len + 1, &cut, 1, got);
    CHECK(s.rc == TUNNEL_RECORD_ERR_AFTER_END && s.records == 3 && !s.ended,
          "%s byte after the end record, later chunk: %d", name, s.rc);
  }
  memcpy(copy + len, stream, first);
  CHECK(open_all(cipher, v.secret, v.iv, copy, len + first, &r) == TUNNEL_RECORD_ERR_AFTER_END,
        "%s a whole record after the end record: %d", name, r.rc);

  CHECK(open_all(cipher, v.secret, v.iv, stream, first + second, &r) == TUNNEL_RECORD_NEED_MORE && r.records == 2 &&
            !r.ended,
        "%s input ends before the end record: ended %d", name, r.ended);
  CHECK(open_all(cipher, v.secret, v.iv, stream, 0, &r) == TUNNEL_RECORD_NEED_MORE && !r.ended,
        "%s no input: ended %d", name, r.ended);
  CHECK(open_all(cipher, v.secret, v.iv, stream, first + 5, &r) == TUNNEL_RECORD_NEED_MORE && r.records == 1 &&
            !r.ended,
        "%s half a record buffered: ended %d", name, r.ended);
  CHECK(open_all(cipher, v.secret, v.iv, stream, len - 1, &r) == TUNNEL_RECORD_NEED_MORE && r.records == 2 && !r.ended,
        "%s end record one byte short: ended %d", name, r.ended);

  {
    struct tunnel_record_opener o;
    unsigned char frame_buf[TUNNEL_RECORD_MAX_FRAME];
    tunnel_record_opener_init(&o, cipher, v.secret, v.iv, frame_buf, sizeof(frame_buf));
    memcpy(copy, stream, len);
    copy[3] ^= 0x01;
    size_t used = 0, n = 0;
    const unsigned char *p = NULL;
    CHECK(tunnel_record_open(&o, copy, len, &used, &p, &n) == TUNNEL_RECORD_ERR_AUTH, "%s one bit changed", name);
    CHECK(tunnel_record_open(&o, stream + first, len - first, &used, &p, &n) == TUNNEL_RECORD_ERR_FAILED &&
              p == NULL && n == 0,
          "%s a good record after a failure", name);
    CHECK(tunnel_record_open(&o, stream, 0, &used, &p, &n) == TUNNEL_RECORD_ERR_FAILED, "%s empty input after failure",
          name);
    CHECK(!tunnel_record_opener_ended(&o), "%s ended after a failure", name);
    tunnel_record_opener_free(&o);
  }
  {
    struct tunnel_record_opener o;
    unsigned char frame_buf[TUNNEL_RECORD_MAX_FRAME];
    tunnel_record_opener_init(&o, cipher, v.secret, v.iv, frame_buf, sizeof(frame_buf));
    size_t used = 0, n = 0;
    const unsigned char *p = NULL;
    CHECK(tunnel_record_open(&o, (const unsigned char *)"\xff\xff", 2, &used, &p, &n) == TUNNEL_RECORD_ERR_LENGTH,
          "%s length refusal", name);
    CHECK(tunnel_record_open(&o, stream, len, &used, &p, &n) == TUNNEL_RECORD_ERR_FAILED,
          "%s a good stream after a length refusal", name);
    tunnel_record_opener_free(&o);
  }

  {
    struct tunnel_record_sealer s;
    unsigned char out[TUNNEL_RECORD_MAX_FRAME];
    tunnel_record_sealer_init(&s, cipher, v.secret, v.iv);
    CHECK(tunnel_record_finish(&s, out, sizeof(out)) == 18, "%s finish", name);
    CHECK(tunnel_record_seal(&s, out, 1, out, sizeof(out)) == TUNNEL_RECORD_ERR_FINISHED, "%s seal after finish",
          name);
    CHECK(tunnel_record_finish(&s, out, sizeof(out)) == TUNNEL_RECORD_ERR_FINISHED, "%s finish twice", name);
    tunnel_record_sealer_free(&s);
  }
  printf("refusals: %s checked\n", name);
  return failures;
}

static bool all_zero(const void *p, size_t n) {
  const unsigned char *b = p;
  for (size_t i = 0; i < n; i++) {
    if (b[i] != 0) {
      return false;
    }
  }
  return true;
}

static int test_init_and_free(void) {
  int failures = 0;
  struct tunnel_record_sealer s;
  struct tunnel_record_opener o;
  unsigned char frame_buf[TUNNEL_RECORD_MAX_FRAME];
  unsigned char out[TUNNEL_RECORD_MAX_FRAME];
  CHECK(tunnel_record_sealer_init(&s, TUNNEL_CIPHER_UNKNOWN, v.secret, v.iv) == TUNNEL_RECORD_ERR_UNSUPPORTED,
        "unknown cipher sealer");
  CHECK(tunnel_record_seal(&s, out, 1, out, sizeof(out)) == TUNNEL_RECORD_ERR_FAILED, "seal on a failed init");
  tunnel_record_sealer_free(&s);
  CHECK(tunnel_record_sealer_init(&s, (enum tunnel_cipher)99, v.secret, v.iv) == TUNNEL_RECORD_ERR_UNSUPPORTED,
        "cipher 99 sealer");
  tunnel_record_sealer_free(&s);
  CHECK(tunnel_record_opener_init(&o, TUNNEL_CIPHER_UNKNOWN, v.secret, v.iv, frame_buf, sizeof(frame_buf)) ==
            TUNNEL_RECORD_ERR_UNSUPPORTED,
        "unknown cipher opener");
  tunnel_record_opener_free(&o);
  for (size_t c = 0; c < CIPHER_COUNT; c++) {
    const enum tunnel_cipher cipher = ciphers[c];
    if (!tunnel_cipher_is_supported(cipher)) {
      CHECK(tunnel_record_sealer_init(&s, cipher, v.secret, v.iv) == TUNNEL_RECORD_ERR_UNSUPPORTED,
            "%s unsupported but created", tunnel_cipher_name(cipher));
      tunnel_record_sealer_free(&s);
      continue;
    }
    CHECK(tunnel_record_opener_init(&o, cipher, v.secret, v.iv, frame_buf, TUNNEL_RECORD_MAX_FRAME - 1) ==
              TUNNEL_RECORD_ERR_ARGUMENT,
          "%s short frame buffer accepted", tunnel_cipher_name(cipher));
    tunnel_record_opener_free(&o);

    tunnel_record_sealer_init(&s, cipher, v.secret, v.iv);
    tunnel_record_seal(&s, (const unsigned char *)"hello", 5, out, sizeof(out));
    tunnel_record_sealer_free(&s);
    CHECK(all_zero(&s.dir, sizeof(s.dir)), "%s sealer not zeroised", tunnel_cipher_name(cipher));
    tunnel_record_sealer_free(&s);

    size_t used = 0, n = 0;
    const unsigned char *p = NULL;
    tunnel_record_opener_init(&o, cipher, v.secret, v.iv, frame_buf, sizeof(frame_buf));
    tunnel_record_open(&o, stream, 30, &used, &p, &n);
    tunnel_record_opener_free(&o);
    CHECK(all_zero(&o.dir, sizeof(o.dir)) && all_zero(frame_buf, sizeof(frame_buf)), "%s opener not zeroised",
          tunnel_cipher_name(cipher));
    tunnel_record_opener_free(&o);
  }
  printf("memory: sealer %zu bytes, opener %zu bytes + a %d-byte frame buffer; mbedtls_gcm_context %zu, "
         "mbedtls_chachapoly_context %zu, mbedtls_aes_context %zu\n",
         sizeof(struct tunnel_record_sealer), sizeof(struct tunnel_record_opener), TUNNEL_RECORD_MAX_FRAME,
         sizeof(mbedtls_gcm_context), sizeof(mbedtls_chachapoly_context), sizeof(mbedtls_aes_context));
  return failures;
}

// No argument runs every part; "vectors <cipher>" runs only the
// construction across two key changes for that cipher, and "streams" every
// other part, so that each process stays well inside the ctest timeout
int main(int argc, char **argv) {
  bool construction = true, streams = true;
  enum tunnel_cipher only = TUNNEL_CIPHER_UNKNOWN;
  if (argc == 3 && strcmp(argv[1], "vectors") == 0) {
    streams = false;
    only = tunnel_cipher_parse(argv[2]);
    if (only == TUNNEL_CIPHER_UNKNOWN) {
      printf("unknown cipher %s\n", argv[2]);
      return 2;
    }
    if (!tunnel_cipher_is_supported(only)) {
      printf("%s is not supported by this build's mbedtls: skipped\n", argv[2]);
      return SKIPPED;
    }
  } else if (argc == 2 && strcmp(argv[1], "streams") == 0) {
    construction = false;
  } else if (argc != 1) {
    printf("usage: %s [vectors <cipher> | streams]\n", argv[0]);
    return 2;
  }
  int failures = test_vectors_file_read();
  if (failures != 0) {
    return failures;
  }
  failures += test_cipher_names();
  failures += test_reference_matches_vectors();
  if (construction) {
    failures += test_construction_across_two_key_changes(only);
  }
  if (streams) {
    for (size_t c = 0; c < CIPHER_COUNT; c++) {
      if (tunnel_cipher_is_supported(ciphers[c])) {
        failures += test_round_trips_and_resplits(ciphers[c]);
        failures += test_refusals(ciphers[c]);
      }
    }
    failures += test_init_and_free();
  }
  printf("%s: %d failure(s), TUNNEL_RECORDS_PER_KEY %d\n", failures == 0 ? "PASS" : "FAIL", failures,
         TUNNEL_RECORDS_PER_KEY);
  return failures == 0 ? 0 : 1;
}
