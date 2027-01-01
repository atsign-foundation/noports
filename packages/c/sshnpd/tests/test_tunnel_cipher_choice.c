#include <atclient/json.h>
#include <mbedtls/build_info.h>
#include <sshnpd/tunnel_cipher_choice.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define G TUNNEL_CIPHER_AES256GCM
#define C TUNNEL_CIPHER_CHACHA20POLY1305
#define NONE TUNNEL_CIPHER_UNKNOWN

static int failures = 0;

static void expect(bool ok, const char *what) {
  if (!ok) {
    printf("FAILED: %s\n", what);
    failures++;
  }
}

static const char *name(enum tunnel_cipher cipher) {
  const char *n = tunnel_cipher_name(cipher);
  return n == NULL ? "none" : n;
}

typedef struct {
  enum tunnel_cipher client[2];
  size_t client_len;
  enum tunnel_cipher daemon[2];
  size_t daemon_len;
  enum tunnel_cipher expected;
} choice_row;

// NOTE: written out by hand from the rule, not computed from it
static const choice_row table[] = {
    {{0}, 0, {0}, 0, NONE},          {{0}, 0, {G}, 1, NONE},          {{0}, 0, {C}, 1, NONE},
    {{0}, 0, {G, C}, 2, NONE},       {{0}, 0, {C, G}, 2, NONE},       {{G}, 1, {0}, 0, NONE},
    {{G}, 1, {G}, 1, G},             {{G}, 1, {C}, 1, NONE},          {{G}, 1, {G, C}, 2, G},
    {{G}, 1, {C, G}, 2, G},          {{C}, 1, {0}, 0, NONE},          {{C}, 1, {G}, 1, NONE},
    {{C}, 1, {C}, 1, C},             {{C}, 1, {G, C}, 2, C},          {{C}, 1, {C, G}, 2, C},
    {{G, C}, 2, {0}, 0, NONE},       {{G, C}, 2, {G}, 1, G},          {{G, C}, 2, {C}, 1, C},
    {{G, C}, 2, {G, C}, 2, G},       {{G, C}, 2, {C, G}, 2, C},       {{C, G}, 2, {0}, 0, NONE},
    {{C, G}, 2, {G}, 1, G},          {{C, G}, 2, {C}, 1, C},          {{C, G}, 2, {G, C}, 2, C},
    {{C, G}, 2, {C, G}, 2, C},
};

static void show(char *buf, size_t size, const enum tunnel_cipher *order, size_t len) {
  size_t used = (size_t)snprintf(buf, size, "[");
  for (size_t i = 0; i < len; i++) {
    used += (size_t)snprintf(buf + used, size - used, "%s%s", i > 0 ? ", " : "", name(order[i]));
  }
  snprintf(buf + used, size - used, "]");
}

static void choice_table_test(void) {
  for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
    const choice_row *row = &table[i];
    char client[64], daemon[64], what[256];
    show(client, sizeof(client), row->client, row->client_len);
    show(daemon, sizeof(daemon), row->daemon, row->daemon_len);
    snprintf(what, sizeof(what), "when the client offers %s and the daemon supports %s, then the daemon chooses %s",
             client, daemon, name(row->expected));
    expect(sshnpd_choose_tunnel_cipher(row->client, row->client_len, row->daemon, row->daemon_len) == row->expected,
           what);
  }
}

// Whether this daemon's order is the ciphers of first then second that this
// build supports
static bool order_is(bool in_hardware, enum tunnel_cipher first, enum tunnel_cipher second) {
  enum tunnel_cipher order[SSHNPD_TUNNEL_CIPHER_COUNT];
  size_t len = sshnpd_tunnel_cipher_order(in_hardware, order);
  size_t expected_len = 0;
  const enum tunnel_cipher preferred[] = {first, second};
  for (size_t i = 0; i < 2; i++) {
    if (tunnel_cipher_is_supported(preferred[i])) {
      if (expected_len >= len || order[expected_len] != preferred[i]) {
        return false;
      }
      expected_len++;
    }
  }
  return len == expected_len;
}

static void order_test(void) {
  expect(order_is(true, G, C), "when mbedtls runs AES-256-GCM in hardware here, then the daemon puts aes256gcm first");
  expect(order_is(false, C, G),
         "when mbedtls does not run AES-256-GCM in hardware here, then the daemon puts chacha20poly1305 first");
}

#if defined(__linux__) && ((defined(__x86_64__) && defined(MBEDTLS_AESNI_C)) ||                                      \
                           (defined(__aarch64__) && defined(MBEDTLS_AESCE_C)))
// Whether the first line of /proc/cpuinfo that starts with field lists flag
static bool cpuinfo_lists(const char *field, const char *flag) {
  FILE *cpuinfo = fopen("/proc/cpuinfo", "r");
  if (cpuinfo == NULL) {
    expect(false, "the test reads the CPU's flags from /proc/cpuinfo");
    return false;
  }
  static char line[16384];
  bool listed = false;
  while (fgets(line, sizeof(line), cpuinfo) != NULL) {
    if (strncmp(line, field, strlen(field)) != 0) {
      continue;
    }
    for (char *word = strtok(line, " \t\n"); word != NULL; word = strtok(NULL, " \t\n")) {
      listed = listed || strcmp(word, flag) == 0;
    }
    break;
  }
  fclose(cpuinfo);
  return listed;
}
#endif

// Pinned where the truth is known without asking the code under test
static void hardware_test(void) {
#if defined(__linux__) || (defined(__APPLE__) && defined(__aarch64__))
  bool expected = false;
#if defined(__linux__) && defined(__x86_64__) && defined(MBEDTLS_AESNI_C)
  expected = cpuinfo_lists("flags", "aes") && cpuinfo_lists("flags", "pclmulqdq");
#elif defined(__linux__) && defined(__aarch64__) && defined(MBEDTLS_AESCE_C)
  expected = cpuinfo_lists("Features", "aes") && cpuinfo_lists("Features", "pmull");
#elif defined(__APPLE__) && defined(MBEDTLS_AESCE_C)
  expected = true;
#endif
  expect(sshnpd_aes_gcm_in_hardware() == expected,
         expected ? "when this CPU has AES and carry-less multiply instructions and mbedtls is built to use them, then "
                    "the daemon counts AES-256-GCM as running in hardware"
                  : "when this CPU or this mbedtls build lacks AES or carry-less multiply, then the daemon does not "
                    "count AES-256-GCM as running in hardware");
#endif
  printf("AES-256-GCM in hardware on this host: %s\n", sshnpd_aes_gcm_in_hardware() ? "yes" : "no");
}

static const enum tunnel_cipher aes_first[] = {G, C};
static const enum tunnel_cipher chacha_first[] = {C, G};
static const enum tunnel_cipher only_aes[] = {G};

typedef struct {
  enum tunnel_cipher cipher;
  const char *refusal;
} decision;

// Decides over the payload JSON text, with this daemon's order
static decision decide(const char *payload_json, const enum tunnel_cipher *order, size_t order_len) {
  decision d = {NONE, NULL};
  cJSON *payload = cJSON_Parse(payload_json);
  if (payload == NULL) {
    printf("FAILED: test payload does not parse: %s\n", payload_json);
    failures++;
    d.refusal = "the test payload does not parse";
    return d;
  }
  bool encrypted = cJSON_IsTrue(cJSON_GetObjectItem(payload, "encryptRvdTraffic"));
  d.refusal = sshnpd_session_tunnel_cipher(payload, encrypted, order, order_len, &d.cipher);
  cJSON_Delete(payload);
  return d;
}

#define ENCRYPTED_TWIN "\"encryptRvdTraffic\":true,\"twinKeys\":true"

static const char malformed_text[] =
    "This daemon refuses the session because its request's tunnelCiphers is not a list of cipher names";

static bool accepted(decision d, enum tunnel_cipher cipher) { return d.refusal == NULL && d.cipher == cipher; }

static bool refused(decision d, const char *text) {
  return d.refusal != NULL && d.cipher == NONE && strcmp(d.refusal, text) == 0;
}

static void session_choice_test(void) {
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":[\"chacha20poly1305\",\"aes256gcm\"]}", aes_first, 2),
                  C),
         "A client without fast AES gets ChaCha20-Poly1305 from a daemon that prefers AES-256-GCM: given a daemon "
         "that puts aes256gcm first, when the client puts chacha20poly1305 first, then the daemon chooses "
         "chacha20poly1305, the tie going to it");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":[\"aes256gcm\",\"chacha20poly1305\"]}", aes_first, 2),
                  G),
         "Two sides that both put AES-256-GCM first agree on it: given a daemon that puts aes256gcm first, when the "
         "client also puts aes256gcm first, then the daemon chooses aes256gcm");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":[\"aes256gcm\",\"chacha20poly1305\"]}", chacha_first,
                         2),
                  C),
         "A client and a daemon that put different ciphers first agree on ChaCha20-Poly1305: given a daemon that "
         "puts chacha20poly1305 first, when the client puts aes256gcm first, then the daemon chooses "
         "chacha20poly1305");
  expect(accepted(decide("{" ENCRYPTED_TWIN "}", aes_first, 2), NONE),
         "A session with a client that offers no cipher falls back to AES-CTR: when the client offers no ciphers, "
         "then the session uses AES-CTR");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":null}", aes_first, 2), NONE),
         "when tunnelCiphers is null, then the session uses AES-CTR");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":[]}", aes_first, 2), NONE),
         "when the client offers an empty list, then the session uses AES-CTR");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":[\"somethingnewer\"]}", aes_first, 2), NONE),
         "when the client offers only names the daemon does not know, then the session uses AES-CTR");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"tunnelCiphers\":[\"somethingnewer\",\"aes256gcm\"]}", only_aes, 1),
                  G),
         "The daemon skips cipher names it does not know: given a daemon that supports only aes256gcm, when the "
         "client offers a name it does not know and then aes256gcm, then the daemon chooses aes256gcm");
  expect(accepted(decide("{" ENCRYPTED_TWIN
                         ",\"tunnelCiphers\":[\"somethingnewer\",\"aes256gcm\",\"chacha20poly1305\"]}",
                         chacha_first, 2),
                  C),
         "when the client offers a name the daemon does not know before both ciphers, then the unknown name takes "
         "no place and the tie goes to chacha20poly1305");
  expect(accepted(decide("{" ENCRYPTED_TWIN
                         ",\"tunnelCiphers\":[\"aes256gcm\",\"somethingnewer\",\"chacha20poly1305\"]}",
                         chacha_first, 2),
                  C),
         "when the client offers a name the daemon does not know between both ciphers, then the cipher after it is "
         "still offered");
  expect(accepted(decide("{" ENCRYPTED_TWIN
                         ",\"tunnelCiphers\":[\"aes256gcm\",\"aes256gcm\",\"chacha20poly1305\"]}",
                         chacha_first, 2),
                  C),
         "when the client repeats a name, then it counts once, at its first place, and the tie goes to "
         "chacha20poly1305");
  expect(accepted(decide("{" ENCRYPTED_TWIN ",\"TunnelCiphers\":[\"aes256gcm\"]}", aes_first, 2), NONE),
         "when the field is named in another case, then it is not an offer");

  const char *malformed[] = {
      "\"aes256gcm\"", "7", "{\"aes256gcm\":true}", "[\"aes256gcm\",7]", "[null]", "[[\"aes256gcm\"]]",
  };
  for (size_t i = 0; i < sizeof(malformed) / sizeof(malformed[0]); i++) {
    char payload[256], what[256];
    snprintf(payload, sizeof(payload), "{" ENCRYPTED_TWIN ",\"tunnelCiphers\":%s}", malformed[i]);
    snprintf(what, sizeof(what),
             "A daemon refuses an offer that is not a list of cipher names: when tunnelCiphers is %s, then the daemon "
             "refuses, saying the request is malformed",
             malformed[i]);
    expect(refused(decide(payload, aes_first, 2), malformed_text), what);
  }
  expect(refused(decide("{\"encryptRvdTraffic\":false,\"tunnelCiphers\":\"aes256gcm\"}", aes_first, 2),
                 malformed_text),
         "when tunnelCiphers is not a list and tunnel encryption is off, then the daemon refuses, saying the request "
         "is malformed");

  expect(accepted(decide("{\"encryptRvdTraffic\":true,\"tunnelCiphers\":[\"aes256gcm\"]}", aes_first, 2), G),
         "when an encrypted request without twinKeys offers a cipher, then the session uses it");
  expect(accepted(decide("{\"encryptRvdTraffic\":true}", aes_first, 2), NONE),
         "when an encrypted request without twinKeys offers no ciphers, then the session starts with no tunnel "
         "cipher");
  expect(accepted(decide("{\"encryptRvdTraffic\":false,\"tunnelCiphers\":[\"aes256gcm\"]}", aes_first, 2), NONE),
         "when a request offers a cipher and tunnel encryption is off, then the session starts with no tunnel cipher");
  expect(accepted(decide("{\"encryptRvdTraffic\":false}", aes_first, 2), NONE),
         "when tunnel encryption is off, then the session starts with no tunnel cipher");
}

int main(void) {
  choice_table_test();
  order_test();
  hardware_test();
  session_choice_test();
  printf("Tests failed: %d\n", failures);
  return failures;
}
