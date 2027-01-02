// The per-direction secrets and IVs of a tunnel connection under a negotiated
// cipher, decoded from the base64 values a session delivers
#ifndef SRV_TUNNEL_KEYS_H
#define SRV_TUNNEL_KEYS_H

#include <srv/tunnel_records.h>

typedef struct {
  enum tunnel_cipher cipher;
  unsigned char secret_c2d[TUNNEL_RECORD_SECRET_LEN];
  unsigned char iv_c2d[TUNNEL_RECORD_IV_LEN];
  unsigned char secret_d2c[TUNNEL_RECORD_SECRET_LEN];
  unsigned char iv_d2c[TUNNEL_RECORD_IV_LEN];
} srv_tunnel_keys_t;

enum srv_tunnel_keys_result {
  SRV_TUNNEL_KEYS_OK = 0,
  // A value is NULL
  SRV_TUNNEL_KEYS_MISSING = -1,
  // A value is not base64, or does not decode to a 32-byte secret or a
  // 12-byte IV
  SRV_TUNNEL_KEYS_ENCODING = -2,
  // Both directions carry the same secret
  SRV_TUNNEL_KEYS_SAME_SECRET = -3,
};

// Decodes each direction's base64 secret and IV into keys and returns an
// srv_tunnel_keys_result; on failure keys holds no key material.
int srv_tunnel_keys_decode(enum tunnel_cipher cipher, const char *secret_c2d, const char *iv_c2d,
                           const char *secret_d2c, const char *iv_d2c, srv_tunnel_keys_t *keys);

// Zeroises keys
void srv_tunnel_keys_free(srv_tunnel_keys_t *keys);

#endif
