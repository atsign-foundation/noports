#ifndef SSHNPD_TUNNEL_CIPHER_CHOICE_H
#define SSHNPD_TUNNEL_CIPHER_CHOICE_H

#include <atclient/json.h>
#include <srv/tunnel_records.h>
#include <stdbool.h>
#include <stddef.h>

// How many tunnel ciphers there are
#define SSHNPD_TUNNEL_CIPHER_COUNT 2

// The cipher a daemon whose own order is daemon_order chooses for a client
// that offered client_order, or TUNNEL_CIPHER_UNKNOWN when they share none:
// aes256gcm when both put it first or it is the only cipher they share,
// otherwise chacha20poly1305.
enum tunnel_cipher sshnpd_choose_tunnel_cipher(const enum tunnel_cipher *client_order, size_t client_len,
                                               const enum tunnel_cipher *daemon_order, size_t daemon_len);

// Whether AES-256-GCM runs on this CPU's AES and carry-less multiply
// instructions, going by the CPU and by the mbedtls headers this daemon was
// compiled against; false when that cannot be told
bool sshnpd_aes_gcm_in_hardware(void);

// Writes this daemon's tunnel ciphers into order, the fastest for it first:
// aes256gcm first when aes_gcm_in_hardware, chacha20poly1305 first
// otherwise. A cipher this build lacks is left out. Returns how many.
size_t sshnpd_tunnel_cipher_order(bool aes_gcm_in_hardware, enum tunnel_cipher order[SSHNPD_TUNNEL_CIPHER_COUNT]);

// Decides the tunnel cipher for the session request payload, whose tunnel is
// encrypted or not, given this daemon's order, setting *cipher
// (TUNNEL_CIPHER_UNKNOWN for a session that falls back to AES-CTR or is not
// encrypted). Returns NULL, or why this daemon refuses the session, for the
// client.
const char *sshnpd_session_tunnel_cipher(const cJSON *payload, bool encrypted, const enum tunnel_cipher *order,
                                         size_t order_len, enum tunnel_cipher *cipher);

#endif
