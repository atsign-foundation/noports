#include "srv/tunnel_keys.h"
#include <mbedtls/base64.h>
#include <mbedtls/constant_time.h>
#include <mbedtls/platform_util.h>
#include <string.h>

static bool decode_exact(const char *base64, unsigned char *out, size_t out_len) {
  size_t decoded_len = 0;
  int res = mbedtls_base64_decode(out, out_len, &decoded_len, (const unsigned char *)base64, strlen(base64));
  return res == 0 && decoded_len == out_len;
}

int srv_tunnel_keys_decode(enum tunnel_cipher cipher, const char *secret_c2d, const char *iv_c2d,
                           const char *secret_d2c, const char *iv_d2c, srv_tunnel_keys_t *keys) {
  memset(keys, 0, sizeof(*keys));
  if (secret_c2d == NULL || iv_c2d == NULL || secret_d2c == NULL || iv_d2c == NULL) {
    return SRV_TUNNEL_KEYS_MISSING;
  }
  if (!decode_exact(secret_c2d, keys->secret_c2d, sizeof(keys->secret_c2d)) ||
      !decode_exact(iv_c2d, keys->iv_c2d, sizeof(keys->iv_c2d)) ||
      !decode_exact(secret_d2c, keys->secret_d2c, sizeof(keys->secret_d2c)) ||
      !decode_exact(iv_d2c, keys->iv_d2c, sizeof(keys->iv_d2c))) {
    srv_tunnel_keys_free(keys);
    return SRV_TUNNEL_KEYS_ENCODING;
  }
  if (mbedtls_ct_memcmp(keys->secret_c2d, keys->secret_d2c, sizeof(keys->secret_c2d)) == 0) {
    srv_tunnel_keys_free(keys);
    return SRV_TUNNEL_KEYS_SAME_SECRET;
  }
  keys->cipher = cipher;
  return SRV_TUNNEL_KEYS_OK;
}

void srv_tunnel_keys_free(srv_tunnel_keys_t *keys) { mbedtls_platform_zeroize(keys, sizeof(*keys)); }
