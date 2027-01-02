#include "sshnpd/run_srv_process.h"
#include <srv/params.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "srv_test_helpers.h"

static int failures = 0;

static void expect(bool ok, const char *what) {
  if (!ok) {
    printf("FAILED: %s\n", what);
    failures++;
  }
}

// Base64 of 32 bytes, or 16 for an iv, different in each direction
static unsigned char key_c2d[] = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
static unsigned char key_d2c[] = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=";
static unsigned char iv_c2d[] = "AAAAAAAAAAAAAAAAAAAAAA==";
static unsigned char iv_d2c[] = "BBBBBBBBBBBBBBBBBBBBBA==";

static bool env_is(const char *name, const void *value) {
  const char *set = getenv(name);
  return set != NULL && strcmp(set, (const char *)value) == 0;
}

// Whether args are exactly the words of expected, separated by single spaces
static bool args_are(const sshnpd_srv_args *args, const char *expected) {
  char joined[1024] = "";
  for (int i = 0; i < args->argc; i++) {
    size_t used = strlen(joined);
    snprintf(joined + used, sizeof(joined) - used, "%s%s", i > 0 ? " " : "", args->argv[i]);
  }
  if (strcmp(joined, expected) != 0) {
    printf("srv arguments: %s\n", joined);
    return false;
  }
  return true;
}

static void twin_key_start_test(void) {
  clear_session_environment();
  sshnpd_srv_args args;
  sshnpd_srv_session session = {.relay_host = "relay.example", .relay_port = 443, .local_host = "db.internal",
                                .local_port = 5432, .multi = true, .timeout_seconds = 46,
                                .authenticate_to_rvd = true, .rvd_auth_string = "signed-auth", .encrypt = true,
                                .key_c2d = key_c2d, .iv_c2d = iv_c2d, .key_d2c = key_d2c, .iv_d2c = iv_d2c};
  sshnpd_srv_prepare(&args, &session);
  expect(args_are(&args, "-h relay.example -p 443 --local-port 5432 --local-host db.internal --timeout 46 --multi "
                         "--rv-e2ee --rv-auth"),
         "Given a multi session with legacy relay auth and encryption, when the srv is prepared, then its arguments "
         "name the relay, the local service and the timeout, with --multi, --rv-e2ee and --rv-auth");
  expect(env_is("RV_AUTH", "signed-auth") && env_is("RV_AES_C2D", key_c2d) && env_is("RV_IV_C2D", iv_c2d) &&
             env_is("RV_AES_D2C", key_d2c) && env_is("RV_IV_D2C", iv_d2c),
         "Given a session with twin keys, when the srv is prepared, then its environment holds the auth string and "
         "each direction's key and iv");
  srv_params_t params;
  expect(parse_as_srv(&args, &params) == 0 && params.rv_e2ee && params.multi,
         "Given the arguments of an encrypted multi session, when the srv parses them, then it accepts them");
  clear_session_environment();
}

static void single_key_start_test(void) {
  clear_session_environment();
  sshnpd_srv_args args;
  sshnpd_srv_session session = {.relay_host = "relay.example", .relay_port = 443, .local_host = "localhost",
                                .local_port = 22, .multi = false, .timeout_seconds = 30, .encrypt = true,
                                .key_c2d = key_c2d, .iv_c2d = iv_c2d};
  sshnpd_srv_prepare(&args, &session);
  expect(args_are(&args, "-h relay.example -p 443 --local-port 22 --local-host localhost --timeout 30 --rv-e2ee"),
         "Given a session without relay auth that takes one connection, when the srv is prepared, then its "
         "arguments have no --multi and no relay auth flag");
  expect(env_is("RV_AES_C2D", key_c2d) && env_is("RV_IV_C2D", iv_c2d) && getenv("RV_AES_D2C") == NULL &&
             getenv("RV_IV_D2C") == NULL && getenv("RV_AUTH") == NULL,
         "Given a session with one key, when the srv is prepared, then its environment holds that key and iv only");
  clear_session_environment();
}

static void escr_start_test(void) {
  clear_session_environment();
  sshnpd_escr_context escr = {.session_id = "session-1", .aes_key_base64 = "relay-key",
                              .signing_key_uri = "public:_apsk.primary.a.__e@daemon",
                              .signing_key_base64 = "private-key"};
  sshnpd_srv_args args;
  sshnpd_srv_session session = {.relay_host = "relay.example", .relay_port = 443, .local_host = "localhost",
                                .local_port = 22, .timeout_seconds = 30, .authenticate_to_rvd = true,
                                .escr = &escr};
  sshnpd_srv_prepare(&args, &session);
  expect(args_are(&args, "-h relay.example -p 443 --local-port 22 --local-host localhost --timeout 30 "
                         "--relay-auth-mode escr"),
         "Given an escr relay auth session with encryption off, when the srv is prepared, then its arguments have "
         "--relay-auth-mode escr, and neither --rv-auth nor --rv-e2ee");
  expect(env_is("REMOTE_AUTH_ESCR_SESSION_ID", "session-1") && env_is("REMOTE_AUTH_ESCR_AES_KEY", "relay-key") &&
             env_is("REMOTE_AUTH_ESCR_PUB_KEY_URI", "public:_apsk.primary.a.__e@daemon") &&
             env_is("REMOTE_AUTH_ESCR_SIGNING_PRIVKEY", "private-key") &&
             env_is("REMOTE_AUTH_ESCR_IS_SIDE_A", "false") && getenv("RV_AUTH") == NULL &&
             getenv("RV_AES_C2D") == NULL,
         "Given an escr relay auth session, when the srv is prepared, then its environment holds the escr values "
         "and no auth string or session key");
  clear_session_environment();
}

// Base64 of 12 bytes, different in each direction
static unsigned char record_iv_c2d[] = "AAAAAAAAAAAAAAAA";
static unsigned char record_iv_d2c[] = "BBBBBBBBBBBBBBBB";

static void negotiated_cipher_start_test(enum tunnel_cipher cipher) {
  if (!tunnel_cipher_is_supported(cipher)) {
    return;
  }
  clear_session_environment();
  sshnpd_srv_args args;
  sshnpd_srv_session session = {.relay_host = "relay.example", .relay_port = 443, .local_host = "localhost",
                                .local_port = 22, .multi = true, .timeout_seconds = 30, .encrypt = true,
                                .key_c2d = key_c2d, .iv_c2d = record_iv_c2d, .key_d2c = key_d2c,
                                .iv_d2c = record_iv_d2c, .tunnel_cipher = cipher};
  sshnpd_srv_prepare(&args, &session);
  char expected[256];
  snprintf(expected, sizeof(expected),
           "-h relay.example -p 443 --local-port 22 --local-host localhost --timeout 30 --multi --rv-e2ee "
           "--rv-cipher %s",
           tunnel_cipher_name(cipher));
  expect(args_are(&args, expected),
         "Given a session with a negotiated cipher, when the srv is prepared, then its arguments have --rv-cipher and "
         "the cipher's name after --rv-e2ee");
  expect(env_is("RV_AES_C2D", key_c2d) && env_is("RV_IV_C2D", record_iv_c2d) && env_is("RV_AES_D2C", key_d2c) &&
             env_is("RV_IV_D2C", record_iv_d2c),
         "Given a session with a negotiated cipher, when the srv is prepared, then its environment holds each "
         "direction's secret and iv");
  srv_params_t params;
  expect(parse_as_srv(&args, &params) == 0 && params.tunnel_cipher == cipher && params.tunnel_keys.cipher == cipher &&
             params.tunnel_keys.secret_c2d[0] == 0x00 && params.tunnel_keys.secret_d2c[0] == 0x04 &&
             params.tunnel_keys.iv_c2d[0] == 0x00 && params.tunnel_keys.iv_d2c[0] == 0x04,
         "Given the arguments and environment of a session with a negotiated cipher, when the srv parses them, then "
         "it has that cipher and each direction's secret and iv");
  clear_session_environment();
}

static void defaults_test(void) {
  clear_session_environment();
  sshnpd_srv_args args;
  sshnpd_srv_session session = {.relay_host = "relay.example", .relay_port = 443};
  sshnpd_srv_prepare(&args, &session);
  expect(args_are(&args, "-h relay.example -p 443 --local-port 22 --local-host localhost --timeout 30"),
         "Given no local service or timeout, when the srv is prepared, then it bridges to localhost:22 with the "
         "default timeout");
}

int main(void) {
  twin_key_start_test();
  single_key_start_test();
  escr_start_test();
  negotiated_cipher_start_test(TUNNEL_CIPHER_AES256GCM);
  negotiated_cipher_start_test(TUNNEL_CIPHER_CHACHA20POLY1305);
  defaults_test();
  printf("Tests failed: %d\n", failures);
  return failures;
}
