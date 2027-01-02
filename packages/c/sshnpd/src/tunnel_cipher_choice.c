#include <mbedtls/build_info.h>
#include <sshnpd/tunnel_cipher_choice.h>

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#include <cpuid.h>
#define CPUID1_ECX_PCLMUL 0x00000002u
#define CPUID1_ECX_AES 0x02000000u
#endif
#if defined(__aarch64__) && defined(__linux__)
#include <sys/auxv.h>
#ifndef HWCAP_AES
#define HWCAP_AES (1 << 3)
#endif
#ifndef HWCAP_PMULL
#define HWCAP_PMULL (1 << 4)
#endif
#endif

// The first cipher of order that other also has, or TUNNEL_CIPHER_UNKNOWN
static enum tunnel_cipher first_shared(const enum tunnel_cipher *order, size_t len, const enum tunnel_cipher *other,
                                       size_t other_len) {
  for (size_t i = 0; i < len; i++) {
    for (size_t j = 0; j < other_len; j++) {
      if (order[i] == other[j]) {
        return order[i];
      }
    }
  }
  return TUNNEL_CIPHER_UNKNOWN;
}

enum tunnel_cipher sshnpd_choose_tunnel_cipher(const enum tunnel_cipher *client_order, size_t client_len,
                                               const enum tunnel_cipher *daemon_order, size_t daemon_len) {
  enum tunnel_cipher client_first = first_shared(client_order, client_len, daemon_order, daemon_len);
  enum tunnel_cipher daemon_first = first_shared(daemon_order, daemon_len, client_order, client_len);
  // the two differ only when both ciphers are shared
  return client_first == daemon_first ? client_first : TUNNEL_CIPHER_CHACHA20POLY1305;
}

bool sshnpd_aes_gcm_in_hardware(void) {
#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__)) && defined(MBEDTLS_AESNI_C)
  unsigned int eax, ebx, ecx, edx;
  if (!__get_cpuid(1, &eax, &ebx, &ecx, &edx)) {
    return false;
  }
  return (ecx & CPUID1_ECX_AES) != 0 && (ecx & CPUID1_ECX_PCLMUL) != 0;
#elif defined(__aarch64__) && defined(__linux__) && defined(MBEDTLS_AESCE_C)
  unsigned long hwcap = getauxval(AT_HWCAP);
  return (hwcap & HWCAP_AES) != 0 && (hwcap & HWCAP_PMULL) != 0;
#elif defined(__aarch64__) && defined(MBEDTLS_AESCE_C)
  // NOTE: off Linux, mbedtls uses its Armv8 crypto instructions unchecked
  return true;
#else
  return false;
#endif
}

size_t sshnpd_tunnel_cipher_order(bool aes_gcm_in_hardware, enum tunnel_cipher order[SSHNPD_TUNNEL_CIPHER_COUNT]) {
  const enum tunnel_cipher aes_first[SSHNPD_TUNNEL_CIPHER_COUNT] = {TUNNEL_CIPHER_AES256GCM,
                                                                    TUNNEL_CIPHER_CHACHA20POLY1305};
  const enum tunnel_cipher chacha_first[SSHNPD_TUNNEL_CIPHER_COUNT] = {TUNNEL_CIPHER_CHACHA20POLY1305,
                                                                       TUNNEL_CIPHER_AES256GCM};
  const enum tunnel_cipher *preferred = aes_gcm_in_hardware ? aes_first : chacha_first;
  size_t len = 0;
  for (size_t i = 0; i < SSHNPD_TUNNEL_CIPHER_COUNT; i++) {
    if (tunnel_cipher_is_supported(preferred[i])) {
      order[len++] = preferred[i];
    }
  }
  return len;
}

static const char malformed_offer_refused[] = "This daemon refuses the session because its request's tunnelCiphers"
                                              " is not a list of cipher names";

static bool is_list_of_strings(const cJSON *offer) {
  if (!cJSON_IsArray(offer)) {
    return false;
  }
  const cJSON *name;
  cJSON_ArrayForEach(name, offer) {
    if (!cJSON_IsString(name)) {
      return false;
    }
  }
  return true;
}

// Reads the ciphers offer names into known, in its order, each once,
// skipping names that are not ciphers; returns how many
static size_t known_tunnel_ciphers(const cJSON *offer, enum tunnel_cipher known[SSHNPD_TUNNEL_CIPHER_COUNT]) {
  size_t len = 0;
  const cJSON *name;
  cJSON_ArrayForEach(name, offer) {
    enum tunnel_cipher cipher = tunnel_cipher_parse(cJSON_GetStringValue(name));
    bool seen = cipher == TUNNEL_CIPHER_UNKNOWN;
    for (size_t i = 0; i < len; i++) {
      seen = seen || known[i] == cipher;
    }
    if (!seen && len < SSHNPD_TUNNEL_CIPHER_COUNT) {
      known[len++] = cipher;
    }
  }
  return len;
}

const char *sshnpd_session_tunnel_cipher(const cJSON *payload, bool encrypted, const enum tunnel_cipher *order,
                                         size_t order_len, enum tunnel_cipher *cipher) {
  *cipher = TUNNEL_CIPHER_UNKNOWN;
  const cJSON *offer = cJSON_GetObjectItemCaseSensitive(payload, "tunnelCiphers");
  bool offered = offer != NULL && !cJSON_IsNull(offer);
  if (offered && !is_list_of_strings(offer)) {
    return malformed_offer_refused;
  }
  if (offered && encrypted) {
    enum tunnel_cipher known[SSHNPD_TUNNEL_CIPHER_COUNT];
    size_t known_len = known_tunnel_ciphers(offer, known);
    *cipher = sshnpd_choose_tunnel_cipher(known, known_len, order, order_len);
  }
  return NULL;
}
