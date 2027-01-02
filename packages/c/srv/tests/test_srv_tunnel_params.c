// --rv-cipher: which start-ups the srv worker accepts, what each refusal
// says, and that no refusal prints a value it was given
#include <srv/params.h>
#include <srv/tunnel_keys.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// base64 of 32-byte secrets and 12-byte IVs
#define SECRET_A "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
#define SECRET_B "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8="
#define IV_A "QEFCQ0RFRkdISUpL"
#define IV_B "UFFSU1RVVldYWVpb"
// base64 of a 16-byte AES-CTR IV
#define IV_CTR "MTIzNDU2Nzg5MEFCQ0RFRg=="

#define NEEDS_E2EE "--rv-cipher needs --rv-e2ee"
#define UNKNOWN "Unknown --rv-cipher"
#define NEEDS_FOUR "--rv-cipher needs RV_AES_C2D, RV_IV_C2D, RV_AES_D2C and RV_IV_D2C"
#define NEEDS_LENGTHS "--rv-cipher needs each direction's secret and IV as base64 of 32 and 12 bytes"
#define NEEDS_DIFFERENT "--rv-cipher needs a different secret for each direction"

static int failures = 0;

static void expect(bool ok, const char *what) {
  printf("%s: %s\n", ok ? "ok" : "FAIL", what);
  if (!ok) {
    failures++;
  }
}

static const char *values[] = {SECRET_A, SECRET_B, IV_A, IV_B, IV_CTR, "not*base64!", "aes128gcm"};

typedef struct {
  int result;
  enum tunnel_cipher cipher;
  srv_tunnel_keys_t keys;
  char printed[16384];
} parsed_t;

// Parses a worker command line with these environment values, keeping what
// parse_srv_params prints
static parsed_t parse(const char *cipher, bool e2ee, char *c2d, char *iv_c2d, char *d2c, char *iv_d2c) {
  parsed_t parsed;
  const char *argv[8];
  int argc = 0;
  argv[argc++] = "srv";
  argv[argc++] = "-h";
  argv[argc++] = "127.0.0.1";
  argv[argc++] = "-p";
  argv[argc++] = "1";
  if (e2ee) {
    argv[argc++] = "--rv-e2ee";
  }
  char cipher_arg[64];
  if (cipher != NULL) {
    snprintf(cipher_arg, sizeof(cipher_arg), "--rv-cipher=%s", cipher);
    argv[argc++] = cipher_arg;
  }
  srv_env_t env = {NULL, c2d, iv_c2d, d2c, iv_d2c};
  srv_params_t params;
  apply_default_values_to_srv_params(&params);

  char out_path[] = "/tmp/srv_tunnel_params_XXXXXX";
  int out_fd = mkstemp(out_path);
  fflush(stdout);
  int saved_stdout = dup(STDOUT_FILENO);
  dup2(out_fd, STDOUT_FILENO);
  parsed.result = parse_srv_params(&params, argc, argv, &env);
  fflush(stdout);
  dup2(saved_stdout, STDOUT_FILENO);
  close(saved_stdout);

  lseek(out_fd, 0, SEEK_SET);
  ssize_t len = read(out_fd, parsed.printed, sizeof(parsed.printed) - 1);
  parsed.printed[len > 0 ? len : 0] = '\0';
  close(out_fd);
  unlink(out_path);
  parsed.cipher = params.tunnel_cipher;
  parsed.keys = params.tunnel_keys;
  return parsed;
}

static bool names_no_value(const parsed_t *p) {
  for (size_t i = 0; i < sizeof(values) / sizeof(values[0]); i++) {
    if (strstr(p->printed, values[i]) != NULL) {
      return false;
    }
  }
  return true;
}

// The start-up is refused with message, which names no value
static void expect_refused(const parsed_t *p, const char *message, const char *what) {
  char line[256];
  snprintf(line, sizeof(line), "%s: \"%s\"", what, message);
  expect(p->result != 0 && p->cipher == TUNNEL_CIPHER_UNKNOWN && strstr(p->printed, message) != NULL &&
             names_no_value(p),
         line);
}

int main(void) {
  // NOTE: parse_srv_params falls back to getenv for any value env leaves NULL
  unsetenv("RV_AES_C2D");
  unsetenv("RV_IV_C2D");
  unsetenv("RV_AES_D2C");
  unsetenv("RV_IV_D2C");
  unsetenv("RV_AES");
  unsetenv("RV_IV");

  char a[] = SECRET_A, b[] = SECRET_B, iv_a[] = IV_A, iv_b[] = IV_B, iv_ctr[] = IV_CTR, junk[] = "not*base64!";

  parsed_t p = parse(NULL, true, a, iv_ctr, b, iv_ctr);
  expect(p.result == 0 && p.cipher == TUNNEL_CIPHER_UNKNOWN, "without --rv-cipher the session has no negotiated cipher");

  const char *names[2] = {"aes256gcm", "chacha20poly1305"};
  for (int i = 0; i < 2; i++) {
    enum tunnel_cipher cipher = tunnel_cipher_parse(names[i]);
    p = parse(names[i], true, a, iv_a, b, iv_b);
    char what[96];
    if (tunnel_cipher_is_supported(cipher)) {
      snprintf(what, sizeof(what), "--rv-cipher %s with four good values", names[i]);
      expect(p.result == 0 && p.cipher == cipher, what);
      // SECRET_A and SECRET_B are bytes 0 to 31 and 32 to 63; IV_A and IV_B start at 0x40 and 0x50
      snprintf(what, sizeof(what), "--rv-cipher %s keeps each direction's decoded secret and IV", names[i]);
      expect(p.keys.cipher == cipher && p.keys.secret_c2d[31] == 31 && p.keys.secret_d2c[0] == 32 &&
                 p.keys.iv_c2d[0] == 0x40 && p.keys.iv_d2c[11] == 0x5b,
             what);
    } else {
      snprintf(what, sizeof(what), "--rv-cipher %s, which this build lacks, is refused", names[i]);
      expect(p.result != 0 && p.cipher == TUNNEL_CIPHER_UNKNOWN, what);
    }
  }

  p = parse("aes128gcm", true, a, iv_a, b, iv_b);
  expect_refused(&p, UNKNOWN, "an unknown cipher name is refused");
  p = parse("aes256gcm", false, a, iv_a, b, iv_b);
  expect_refused(&p, NEEDS_E2EE, "--rv-cipher without --rv-e2ee is refused");
  p = parse("aes256gcm", true, a, iv_a, NULL, NULL);
  expect_refused(&p, NEEDS_FOUR, "--rv-cipher without the daemon-to-client values is refused");
  p = parse("aes256gcm", true, a, iv_ctr, b, iv_b);
  expect_refused(&p, NEEDS_LENGTHS, "a 16-byte IV is refused");
  p = parse("aes256gcm", true, a, iv_a, junk, iv_b);
  expect_refused(&p, NEEDS_LENGTHS, "a value that is not base64 is refused");
  p = parse("aes256gcm", true, a, iv_a, iv_ctr, iv_b);
  expect_refused(&p, NEEDS_LENGTHS, "a 16-byte secret is refused");
  p = parse("aes256gcm", true, a, iv_a, a, iv_b);
  expect_refused(&p, NEEDS_DIFFERENT, "the same secret twice is refused");

  printf("%d failures\n", failures);
  return failures == 0 ? 0 : 1;
}
