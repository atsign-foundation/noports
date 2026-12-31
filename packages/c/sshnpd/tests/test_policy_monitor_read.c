// Given daemon @alice with policy service @p, and client @c asking: how long
// each of the policy check's reads of the monitor waits, and the wait the
// monitor is left with once the check is over.
//
// The atsdk and the policy check run for real, against the clock below. Only
// the TLS socket is replaced, by the scripted atServer below: this file
// defines every function of the atsdk's socket_mbedtls.c, so the linker never
// pulls that object out of libatclient.a.
#include "test_keys.h"
#include <atchops/base64.h>
#include <atchops/rsa.h>
#include <atchops/rsa_key.h>
#include <atclient/atclient.h>
#include <atclient/atkeys.h>
#include <atclient/socket.h>
#include <atlogger/atlogger.h>
#include <mbedtls/net_sockets.h>
#include <sshnpd/daemon.h>
#include <sshnpd/params.h>
#include <sshnpd/policy.h>
#include <sshnpd/policy_limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static atclient check_worker;
static atclient check_monitor;

// ---------------------------------------------------------------------------
// The scripted atServer: the worker's connection answers at once, the
// monitor's delivers each event when the clock reaches it
// ---------------------------------------------------------------------------

#define MAX_EVENTS 4
#define MAX_READS 16

typedef struct {
  int64_t at_ms;
  bool reset;        // the connection drops instead
  const char *line;  // what arrives
} event;

static struct {
  char rx[4096]; // sent to the worker, not yet read
  size_t rx_len;
  bool authenticated;
  int64_t now;
  int monitor_wait;
  event events[MAX_EVENTS];
  size_t events_len;
  size_t events_read;
  int read_waits[MAX_READS];
  int reads;
} srv;

static char shared_key_reply[512];

static int64_t clock_now(void) { return srv.now; }

static bool is_monitor(const struct atclient_tls_socket *socket) {
  return socket == &check_monitor.atserver_connection._socket;
}

static void srv_reply(const char *line) {
  const char *prompt = srv.authenticated ? "@alice@" : "@";
  srv.rx_len += (size_t)snprintf(srv.rx + srv.rx_len, sizeof(srv.rx) - srv.rx_len, "%s\n%s", line, prompt);
}

void atclient_tls_socket_init(struct atclient_tls_socket *socket) { (void)socket; }
void atclient_tls_socket_free(struct atclient_tls_socket *socket) { (void)socket; }
void atclient_tls_socket_set_read_timeout(struct atclient_tls_socket *socket, const int timeout_ms) {
  if (is_monitor(socket)) {
    srv.monitor_wait = timeout_ms;
  }
}
int atclient_tls_socket_configure(struct atclient_tls_socket *socket, unsigned char *ca_pem, size_t ca_pem_len) {
  (void)socket;
  (void)ca_pem;
  (void)ca_pem_len;
  return 0;
}
int atclient_tls_socket_disconnect(struct atclient_tls_socket *socket) {
  (void)socket;
  return 0;
}

int atclient_tls_socket_connect(struct atclient_tls_socket *socket, const char *host, const uint16_t port) {
  (void)socket;
  (void)host;
  (void)port;
  srv.authenticated = false;
  memcpy(srv.rx, "@", 1);
  srv.rx_len = 1;
  return 0;
}

int atclient_tls_socket_write(struct atclient_tls_socket *socket, const unsigned char *value, size_t value_len) {
  (void)socket;
  const char *cmd = (const char *)value;
#define IS(verb) (value_len >= strlen(verb) && strncmp(cmd, verb, strlen(verb)) == 0)
  if (IS("from:")) {
    srv_reply("data:_3d9a0be1-fd4b-4b46-ae5d-39af4a5cd3d8@alice:f7c1b1c0-3c1b-4f0a-9d2e-2f4b9c2d7e11");
  } else if (IS("pkam:")) {
    srv.authenticated = true;
    srv_reply("data:success");
  } else if (IS("llookup:shared_key.")) {
    srv_reply(shared_key_reply);
  } else if (IS("notify:")) {
    srv_reply("data:3f1c4a52-9b1e-4a3e-8f61-0d2a7c5e9b10");
  } else {
    srv_reply("error:AT0003-Invalid syntax");
  }
#undef IS
  return 0;
}

static int monitor_socket_read(unsigned char **value, size_t *value_len) {
  if (srv.reads < MAX_READS) {
    srv.read_waits[srv.reads] = srv.monitor_wait;
  }
  if (++srv.reads > MAX_READS) {
    printf("FAIL: the check never ended\n");
    exit(1);
  }
  if (srv.events_read == srv.events_len || srv.events[srv.events_read].at_ms > srv.now + srv.monitor_wait) {
    srv.now += srv.monitor_wait;
    return ATCLIENT_SSL_TIMEOUT_EXITCODE;
  }
  const event *e = &srv.events[srv.events_read++];
  srv.now = e->at_ms;
  if (e->reset) {
    return MBEDTLS_ERR_NET_CONN_RESET;
  }
  const size_t n = strlen(e->line) + 1;
  *value = malloc(n + 1);
  snprintf((char *)*value, n + 1, "%s\n", e->line);
  *value_len = n;
  return 0;
}

int atclient_tls_socket_read(struct atclient_tls_socket *socket, unsigned char **value, size_t *value_len,
                             const struct atclient_socket_read_options options) {
  if (is_monitor(socket)) {
    return monitor_socket_read(value, value_len);
  }
  char *end = memchr(srv.rx, options.until_char, srv.rx_len);
  if (end == NULL) {
    return ATCLIENT_SSL_TIMEOUT_EXITCODE;
  }
  size_t n = (size_t)(end - srv.rx) + 1;
  if (value != NULL) {
    *value = malloc(n);
    memcpy(*value, srv.rx, n);
  }
  if (value_len != NULL) {
    *value_len = n;
  }
  memmove(srv.rx, srv.rx + n, srv.rx_len - n);
  srv.rx_len -= n;
  return 0;
}

// ---------------------------------------------------------------------------
// The check
// ---------------------------------------------------------------------------

#define STRANGER                                                                                                       \
  "notification:{\"id\":\"1\",\"from\":\"@x\",\"to\":\"@alice\",\"key\":\"@alice:ping.sshnp@x\",\"value\":\"hi\","   \
  "\"isEncrypted\":false,\"operation\":\"update\",\"epochMillis\":1,\"messageType\":\"MessageType.key\"}"
static int failures = 0;

static void check(bool ok, const char *what) {
  if (!ok) {
    printf("FAIL: %s\n", what);
    failures++;
  } else {
    printf("ok: %s\n", what);
  }
}

static int make_shared_key_reply(void) {
  unsigned char aes_key[32];
  memset(aes_key, 7, sizeof(aes_key));
  char aes_key_b64[64];
  size_t aes_key_b64_len = 0;
  unsigned char encrypted[256];
  size_t encrypted_len = 0;
  size_t reply_len = 0;
  atchops_rsa_key_public_key public_key;
  atchops_rsa_key_public_key_init(&public_key);
  int ret = atchops_rsa_key_populate_public_key(&public_key, TEST_PUBLIC_KEY_B64, strlen(TEST_PUBLIC_KEY_B64));
  if (ret == 0) {
    ret = atchops_base64_encode(aes_key, sizeof(aes_key), aes_key_b64, sizeof(aes_key_b64), &aes_key_b64_len);
  }
  if (ret == 0) {
    ret = atchops_rsa_encrypt(&public_key, (unsigned char *)aes_key_b64, aes_key_b64_len, encrypted, sizeof(encrypted),
                              &encrypted_len);
  }
  if (ret == 0) {
    memcpy(shared_key_reply, "data:", 5);
    ret = atchops_base64_encode(encrypted, encrypted_len, shared_key_reply + 5, sizeof(shared_key_reply) - 5,
                                &reply_len);
  }
  atchops_rsa_key_public_key_free(&public_key);
  return ret;
}

// Whether one check against events, the monitor waiting MONITOR_READ_TIMEOUT_MS
// before it as main() leaves it, denies @c with no answer
static bool run_check(const event *events, size_t events_len) {
  memset(srv.events, 0, sizeof(srv.events));
  memcpy(srv.events, events, events_len * sizeof(event));
  srv.events_len = events_len;
  srv.events_read = 0;
  srv.reads = 0;
  srv.now = 0;
  atclient_monitor_set_read_timeout(&check_monitor, MONITOR_READ_TIMEOUT_MS);

  sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  params.atsign = "@alice";
  params.policy = "@p";
  sshnpd_policy_decision decision;
  const int ret = policy_auth_check(&check_worker, &check_monitor, &params, "@c", clock_now, &decision);
  const bool denied = !decision.authorized;
  policy_decision_free(&decision);
  return ret == 0 && denied;
}

static bool waits_are(const int *expected, int expected_len) {
  bool same = srv.reads == expected_len;
  for (int i = 0; same && i < expected_len; i++) {
    same = srv.read_waits[i] == expected[i];
  }
  if (!same) {
    printf("  read waits:");
    for (int i = 0; i < srv.reads && i < MAX_READS; i++) {
      printf(" %d", srv.read_waits[i]);
    }
    printf(", expected:");
    for (int i = 0; i < expected_len; i++) {
      printf(" %d", expected[i]);
    }
    printf("\n");
  }
  return same;
}

static bool monitor_waits(int expected) {
  if (srv.monitor_wait != expected) {
    printf("  the monitor waits %d ms, expected %d\n", srv.monitor_wait, expected);
  }
  return srv.monitor_wait == expected;
}

int main(void) {
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_WARN);

  atclient_atkeys atkeys;
  atclient_atkeys_init(&atkeys);
  int ret = atclient_atkeys_populate_pkam_private_key(&atkeys, TEST_PRIVATE_KEY_B64, strlen(TEST_PRIVATE_KEY_B64));
  if (ret == 0) {
    ret = atclient_atkeys_populate_encrypt_private_key(&atkeys, TEST_PRIVATE_KEY_B64, strlen(TEST_PRIVATE_KEY_B64));
  }
  if (ret == 0) {
    ret = make_shared_key_reply();
  }
  atclient_authenticate_options options;
  atclient_authenticate_options_init(&options);
  options.atserver_host = "alice.example";
  options.atserver_port = 6464;
  atclient_init(&check_worker);
  atclient_init(&check_monitor);
  if (ret == 0) {
    ret = atclient_pkam_authenticate(&check_worker, "@alice", &atkeys, &options, NULL);
  }
  if (ret != 0) {
    printf("FAIL: test setup: %d\n", ret);
    return 1;
  }

  const event unanswered[] = {{.at_ms = 2500, .line = STRANGER}};
  const int waits[] = {5000, 5000, 2500};
  bool done = run_check(unanswered, 1);
  check(done && srv.now == POLICY_WAIT_MS && waits_are(waits, 3),
        "when a check reads the monitor, then each read waits as long as the check asked");
  check(monitor_waits(MONITOR_READ_TIMEOUT_MS), "when a check ends, then the monitor waits MONITOR_READ_TIMEOUT_MS again");

  const event dropped[] = {{.at_ms = 2500, .line = STRANGER}, {.at_ms = POLICY_WAIT_MS, .reset = true}};
  done = run_check(dropped, 2);
  check(done && srv.now == POLICY_WAIT_MS && waits_are(waits, 3) && monitor_waits(MONITOR_READ_TIMEOUT_MS),
        "when a check's last read of the monitor fails, then the monitor waits MONITOR_READ_TIMEOUT_MS again");

  const event dead[] = {{.at_ms = 2500, .reset = true}};
  const int one_wait[] = {5000};
  done = run_check(dead, 1);
  check(done && srv.now == 2500 && waits_are(one_wait, 1) && monitor_waits(MONITOR_READ_TIMEOUT_MS),
        "when the monitor connection drops mid-check, then the check denies at once, not at its deadline");

  atclient_free(&check_worker);
  atclient_free(&check_monitor);
  atclient_atkeys_free(&atkeys);
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
