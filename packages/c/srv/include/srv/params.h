#ifndef SRV_PARAMS_H
#define SRV_PARAMS_H
#define SRV_VERSION "1.2.4"

// Matches DefaultArgs.srvTimeoutInSeconds in the Dart noports_core package
#define SRV_DEFAULT_TIMEOUT_SECONDS 30

// Matches the npt client's "never" timeout (-T 0 -> neverTimeoutDays = 365
// days in npt.dart); also keeps the double -> int conversion of the requested
// timeout in range
#define SRV_MAX_TIMEOUT_SECONDS (365 * 24 * 60 * 60)

// How long a connection under a negotiated cipher stays open with nothing relayed once
// one of its directions has ended
#define SRV_HALF_CLOSE_TIMEOUT_MS (2 * 60 * 1000)

#include <argparse/argparse.h>
#include <atchops/rsa_key.h>
#include <getopt.h>
#include <srv/tunnel_keys.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct {
  char *rvd_auth_string;
  char *session_aes_key_c2d_string;
  char *session_aes_iv_c2d_string;
  char *session_aes_key_d2c_string;
  char *session_aes_iv_d2c_string;
} srv_env_t;

/**
 * @brief Free the memory allocated for a single side of the socket connection.
 *
 * @param side a pointer to the side struture which will be freed by this function.
 */
typedef struct {
  char *host;
  uint16_t port;
  uint16_t local_port;
  char *local_host;

  bool bind_local_port;
  bool rv_auth;
  bool rv_e2ee;
  bool multi;
  int timeout;

  char *rvd_auth_string;

  // ESCR relay authentication (RelayAuthMode.escr). When escr_auth is true
  // every socket to the relay runs an encrypted signed challenge response
  // exchange (see srv/escr.h) instead of writing rvd_auth_string. Ownership
  // of the signing key depends on the caller: when sshnpd runs srv in-process
  // it is borrowed from the daemon's atkeys, but the standalone srv binary's
  // parse_srv_params allocates it (owned for the lifetime of the process).
  bool escr_auth;
  bool escr_is_side_a;
  char *escr_session_id;
  char *escr_aes_key_base64;
  char *escr_signing_key_uri;
  atchops_rsa_key_private_key *escr_signing_key;

  // Session encryption keys (base64). When twinned keys are in use, the C2D
  // (client to daemon) key decrypts inbound traffic and the D2C (daemon to
  // client) key encrypts outbound traffic. When the D2C strings are NULL the
  // C2D key is used in both directions (legacy single-key sessions).
  char *session_aes_key_c2d_string;
  char *session_aes_iv_c2d_string;
  char *session_aes_key_d2c_string;
  char *session_aes_iv_d2c_string;

  // The session's negotiated cipher, whose four session strings are then
  // each direction's record secret and IV; TUNNEL_CIPHER_UNKNOWN for an
  // AES-CTR or unencrypted session
  enum tunnel_cipher tunnel_cipher;
  // With a negotiated cipher, the session's four values, decoded when parsed
  srv_tunnel_keys_t tunnel_keys;

  // For a connection under a negotiated cipher, how long it stays open with nothing
  // relayed once one direction has ended; SRV_HALF_CLOSE_TIMEOUT_MS by default
  int half_close_timeout_ms;

  // When not -1, srv also writes SRV_COMPLETION_STRING here once it has
  // reached the relay, for a parent that keeps srv's stderr as its log
  int ready_fd;
} srv_params_t;

/**
 * @brief Apply the default values to a params structure
 *
 * @param params a pointer to the parameters structure to apply the defaults to.
 */
void apply_default_values_to_srv_params(srv_params_t *params);

/**
 * @brief Parse parameters into a params structure
 *
 * @param params a pointer ot the parameters structure
 * @param argc the count of arguments
 * @param argv the list of arguments
 */
int parse_srv_params(srv_params_t *params, int argc, const char **argv, srv_env_t *environment);

#endif
