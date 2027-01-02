// The byte-exact records in features/tunnel_cipher_negotiation/vectors.json, at
// TUNNEL_VECTORS_JSON, read for the tunnel record tests
#ifndef TUNNEL_RECORD_VECTORS_H
#define TUNNEL_RECORD_VECTORS_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define VECTORS_MAX_RECORDS 8
#define VECTORS_MAX_PLAINTEXT 64
#define VECTORS_MAX_FRAME (VECTORS_MAX_PLAINTEXT + 18)

struct vector_record {
  uint64_t record;
  int epoch;
  unsigned char nonce[12];
  unsigned char plaintext[VECTORS_MAX_PLAINTEXT];
  size_t plaintext_len;
  unsigned char frame[VECTORS_MAX_FRAME];
  size_t frame_len;
};

struct vector_cipher {
  struct vector_record records[VECTORS_MAX_RECORDS];
  size_t count;
};

struct vectors {
  unsigned char secret[32];
  unsigned char iv[12];
  uint64_t records_per_key;
  unsigned char key_label[64];
  size_t key_label_len;
  unsigned char update_label[64];
  size_t update_label_len;
  unsigned char keys[3][32];
  unsigned char secrets[3][32];
  struct vector_cipher aes256gcm;
  struct vector_cipher chacha20poly1305;
};

static int vectors_hex_digit(char c) {
  if (c >= '0' && c <= '9') {
    return c - '0';
  }
  if (c >= 'a' && c <= 'f') {
    return c - 'a' + 10;
  }
  return -1;
}

// The position just after `"name": ` in [from, to), or NULL
static const char *vectors_after_name(const char *from, const char *to, const char *name) {
  char pattern[64];
  snprintf(pattern, sizeof(pattern), "\"%s\": ", name);
  const size_t len = strlen(pattern);
  for (const char *p = from; p + len <= to; p++) {
    if (memcmp(p, pattern, len) == 0) {
      return p + len;
    }
  }
  return NULL;
}

// Decodes the lowercase hex string value of name in [from, to) into out,
// which holds max bytes, and returns its length, or -1
static long vectors_hex(const char *from, const char *to, const char *name, unsigned char *out, size_t max) {
  const char *p = vectors_after_name(from, to, name);
  if (p == NULL || p >= to || *p != '"') {
    printf("  vectors: no hex string \"%s\"\n", name);
    return -1;
  }
  p++;
  size_t n = 0;
  while (p + 1 < to && *p != '"') {
    const int hi = vectors_hex_digit(p[0]);
    const int lo = vectors_hex_digit(p[1]);
    if (hi < 0 || lo < 0 || n >= max) {
      printf("  vectors: bad or long hex in \"%s\"\n", name);
      return -1;
    }
    out[n++] = (unsigned char)(hi * 16 + lo);
    p += 2;
  }
  if (p >= to || *p != '"') {
    printf("  vectors: unterminated \"%s\"\n", name);
    return -1;
  }
  return (long)n;
}

static bool vectors_hex_exact(const char *from, const char *to, const char *name, unsigned char *out, size_t len) {
  return vectors_hex(from, to, name, out, len) == (long)len;
}

static bool vectors_number(const char *from, const char *to, const char *name, uint64_t *out) {
  const char *p = vectors_after_name(from, to, name);
  if (p == NULL || p >= to || *p < '0' || *p > '9') {
    printf("  vectors: no number \"%s\"\n", name);
    return false;
  }
  *out = strtoull(p, NULL, 10);
  return true;
}

// Reads the records of the array value of name, each a {...} object
static bool vectors_cipher(const char *from, const char *to, const char *name, struct vector_cipher *c) {
  const char *p = vectors_after_name(from, to, name);
  if (p == NULL || *p != '[') {
    printf("  vectors: no array \"%s\"\n", name);
    return false;
  }
  const char *end = strchr(p, ']');
  if (end == NULL || end > to) {
    printf("  vectors: unterminated array \"%s\"\n", name);
    return false;
  }
  c->count = 0;
  for (const char *open = strchr(p, '{'); open != NULL && open < end; open = strchr(open + 1, '{')) {
    const char *close = strchr(open, '}');
    if (close == NULL || close > end || c->count >= VECTORS_MAX_RECORDS) {
      printf("  vectors: bad record object in \"%s\"\n", name);
      return false;
    }
    struct vector_record *r = &c->records[c->count];
    uint64_t epoch = 0;
    long plain = vectors_hex(open, close, "plaintext", r->plaintext, sizeof(r->plaintext));
    long frame = vectors_hex(open, close, "frame", r->frame, sizeof(r->frame));
    if (!vectors_number(open, close, "record", &r->record) || !vectors_number(open, close, "epoch", &epoch) ||
        !vectors_hex_exact(open, close, "nonce", r->nonce, sizeof(r->nonce)) || plain < 0 || frame < 0) {
      return false;
    }
    r->epoch = (int)epoch;
    r->plaintext_len = (size_t)plain;
    r->frame_len = (size_t)frame;
    c->count++;
  }
  return true;
}

// Reads the file at path into v; false, having said why, when any field is
// missing or malformed
static bool vectors_read(const char *path, struct vectors *v) {
  static char text[16384];
  FILE *f = fopen(path, "rb");
  if (f == NULL) {
    printf("  vectors: cannot open %s\n", path);
    return false;
  }
  const size_t n = fread(text, 1, sizeof(text) - 1, f);
  const bool whole = feof(f) != 0;
  fclose(f);
  if (!whole) {
    printf("  vectors: %s is larger than the reader's buffer\n", path);
    return false;
  }
  text[n] = '\0';
  const char *end = text + n;
  const char *ciphers = vectors_after_name(text, end, "ciphers");
  const char *derived = vectors_after_name(text, end, "derived");
  if (ciphers == NULL || derived == NULL) {
    printf("  vectors: no \"ciphers\" or \"derived\"\n");
    return false;
  }
  long key_label = vectors_hex(text, end, "keyLabelAnd01", v->key_label, sizeof(v->key_label));
  long update_label = vectors_hex(text, end, "updateLabelAnd01", v->update_label, sizeof(v->update_label));
  if (!vectors_hex_exact(text, derived, "secret", v->secret, 32) || !vectors_hex_exact(text, derived, "iv", v->iv, 12) ||
      !vectors_number(text, end, "recordsPerKey", &v->records_per_key) || key_label < 0 || update_label < 0) {
    return false;
  }
  v->key_label_len = (size_t)key_label;
  v->update_label_len = (size_t)update_label;
  memcpy(v->secrets[0], v->secret, 32);
  if (!vectors_hex_exact(derived, ciphers, "key_0", v->keys[0], 32) ||
      !vectors_hex_exact(derived, ciphers, "secret_1", v->secrets[1], 32) ||
      !vectors_hex_exact(derived, ciphers, "key_1", v->keys[1], 32) ||
      !vectors_hex_exact(derived, ciphers, "secret_2", v->secrets[2], 32) ||
      !vectors_hex_exact(derived, ciphers, "key_2", v->keys[2], 32)) {
    return false;
  }
  return vectors_cipher(ciphers, end, "aes256gcm", &v->aes256gcm) &&
         vectors_cipher(ciphers, end, "chacha20poly1305", &v->chacha20poly1305);
}

#endif
