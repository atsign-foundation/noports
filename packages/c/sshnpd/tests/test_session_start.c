#define _GNU_SOURCE
#include "sshnpd/client_sessions.h"
#include "sshnpd/daemon.h"
#include "sshnpd/handle_npt_request.h"
#include "sshnpd/handle_ssh_request.h"
#include "sshnpd/session_start.h"
#include "sshnpd/tunnel_cipher_choice.h"
#include <atchops/base64.h>
#include <atchops/rsa.h>
#include <atchops/rsa_key.h>
#include <atclient/atclient.h>
#include <atclient/atkey.h>
#include <atclient/atnotification.h>
#include <atclient/json.h>
#include <atclient/monitor.h>
#include <atclient/notify.h>
#include <atlogger/atlogger.h>
#include <dlfcn.h>
#include <errno.h>
#include <signal.h>
#include <srv/params.h>
#include <srv/srv.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#include "srv_test_helpers.h"
#include "test_keys.h"

#define SESSION_ID "9e13521b-9ad0-4237-9104-5824e6e6c483"
#define SIGNING_KEY "public:_apsk.enrollment.a.__e@client"
#define REPLY_KEY "@client:" SESSION_ID ".dev.sshnp@daemon"
#define SRV_PID 4242

static int failures = 0;

static void expect(bool ok, const char *kind, const char *what) {
  if (!ok) {
    printf("FAILED: %s: %s\n", kind, what);
    failures++;
  }
}

static void copy(char *dst, size_t size, const char *src) { snprintf(dst, size, "%s", src == NULL ? "" : src); }

// The daemon's atServer connection, which the stand-ins below never use
static atclient connection;

// What the daemon sent, in place of its atServer
static struct {
  int count;
  atclient *connection;
  char key[256];
  char value[4096];
  int result;
} sent;

// NOTE: this binary's atclient_notify and atclient_get_public_key take the
// place of the SDK's, so nothing here reaches an atServer
int atclient_notify(atclient *ctx, const atclient_notify_params *params, char **notification_id) {
  (void)notification_id;
  sent.count++;
  sent.connection = ctx;
  char *key = NULL;
  if (atclient_atkey_to_string(params->atkey, &key) == 0) {
    copy(sent.key, sizeof(sent.key), key);
    free(key);
  }
  copy(sent.value, sizeof(sent.value), params->value);
  return sent.result;
}

int atclient_get_public_key(atclient *ctx, atclient_atkey *atkey, char **value,
                            atclient_get_public_key_request_options *request_options) {
  (void)ctx;
  (void)atkey;
  (void)request_options;
  *value = strdup(TEST_PUBLIC_KEY_B64);
  return *value == NULL ? 1 : 0;
}

enum wait_result { WAIT_RUNNING, WAIT_EXITED, WAIT_FAILED };

// When faked, fork returns fork_result, waitpid behaves as wait says and
// execv fails, so no process is started
static struct {
  bool faked;
  pid_t fork_result;
  enum wait_result wait;
  int wait_status;
  int forks;
  int execs;
} process;

static pid_t (*real_fork)(void);
static pid_t (*real_waitpid)(pid_t, int *, int);
static int (*real_execv)(const char *, char *const[]);

pid_t fork(void) {
  if (!process.faked) {
    return real_fork();
  }
  process.forks++;
  if (process.fork_result < 0) {
    errno = EAGAIN;
  }
  return process.fork_result;
}

pid_t waitpid(pid_t pid, int *status, int options) {
  if (!process.faked) {
    return real_waitpid(pid, status, options);
  }
  if (process.wait == WAIT_FAILED) {
    errno = ECHILD;
    return -1;
  }
  if (process.wait == WAIT_EXITED) {
    *status = process.wait_status;
    return pid;
  }
  return 0;
}

int execv(const char *path, char *const argv[]) {
  if (!process.faked) {
    return real_execv(path, argv);
  }
  process.execs++;
  errno = ENOENT;
  return -1;
}

static void fake_process(pid_t fork_result, enum wait_result wait, int wait_status) {
  memset(&process, 0, sizeof(process));
  process.faked = true;
  process.fork_result = fork_result;
  process.wait = wait;
  process.wait_status = wait_status;
}

// What a session started and sent, in place of the srv process and the client
typedef struct {
  sshnpd_session_io io;
  // what the stand-in for starting srv returns
  pid_t srv_pid;
  int srv_starts;
  int argc;
  char argv[SSHNPD_SRV_MAX_ARGS][128];
  srv_params_t srv_params;
  int srv_parse_result;
  char key_c2d[64], iv_c2d[64], key_d2c[64], iv_d2c[64];
  char env_key_c2d[64], env_iv_c2d[64], env_key_d2c[64], env_iv_d2c[64], env_rv_auth[1024];
  char env_escr_session_id[64], env_escr_aes_key[64], env_escr_uri[128], env_escr_signing_key[2048];
  int errors;
  char error[512];
  int responses;
  char reply_key[256];
  atclient *reply_connection;
  cJSON *envelope;
  cJSON *response;
  bool is_child_process;
} fake_session;

// Prepares the srv as the forked process would, then parses its arguments as
// the srv worker does
static pid_t fake_start_srv(const sshnpd_session_io *io, const sshnpd_srv_session *session) {
  fake_session *f = (fake_session *)io;
  f->srv_starts++;
  copy(f->key_c2d, sizeof(f->key_c2d), (const char *)session->key_c2d);
  copy(f->iv_c2d, sizeof(f->iv_c2d), (const char *)session->iv_c2d);
  copy(f->key_d2c, sizeof(f->key_d2c), (const char *)session->key_d2c);
  copy(f->iv_d2c, sizeof(f->iv_d2c), (const char *)session->iv_d2c);
  clear_session_environment();
  sshnpd_srv_args args;
  sshnpd_srv_prepare(&args, session);
  f->argc = args.argc;
  for (int i = 0; i < args.argc; i++) {
    copy(f->argv[i], sizeof(f->argv[i]), args.argv[i]);
  }
  copy(f->env_key_c2d, sizeof(f->env_key_c2d), getenv("RV_AES_C2D"));
  copy(f->env_iv_c2d, sizeof(f->env_iv_c2d), getenv("RV_IV_C2D"));
  copy(f->env_key_d2c, sizeof(f->env_key_d2c), getenv("RV_AES_D2C"));
  copy(f->env_iv_d2c, sizeof(f->env_iv_d2c), getenv("RV_IV_D2C"));
  copy(f->env_rv_auth, sizeof(f->env_rv_auth), getenv("RV_AUTH"));
  copy(f->env_escr_session_id, sizeof(f->env_escr_session_id), getenv("REMOTE_AUTH_ESCR_SESSION_ID"));
  copy(f->env_escr_aes_key, sizeof(f->env_escr_aes_key), getenv("REMOTE_AUTH_ESCR_AES_KEY"));
  copy(f->env_escr_uri, sizeof(f->env_escr_uri), getenv("REMOTE_AUTH_ESCR_PUB_KEY_URI"));
  copy(f->env_escr_signing_key, sizeof(f->env_escr_signing_key), getenv("REMOTE_AUTH_ESCR_SIGNING_PRIVKEY"));
  f->srv_parse_result = parse_as_srv(&args, &f->srv_params);
  clear_session_environment();
  return f->srv_pid;
}

typedef void (*start_fn)(const sshnpd_session_io *io, cJSON *payload, const sshnpd_policy_decision *policy,
                         const char *client_signing_key, bool *is_child_process);

typedef void (*handle_fn)(atclient *atclient, sshnpd_params *params, bool *is_child_process,
                          atclient_monitor_message *message, atchops_rsa_key_private_key signing_key,
                          const sshnpd_policy_decision *policy);

typedef struct {
  const char *name;
  start_fn start;
  handle_fn handle;
  // the request's fields other than the session id, its keys and encryption
  const char *fields;
  bool multi;
  // what the srv is started with: the local service, and the idle timeout
  const char *local_host;
  const char *local_port;
  const char *timeout;
  // a policy permit-open entry that allows the local service
  const char *policy_entry;
  // how the daemon refuses a service the policy does not permit
  const char *policy_refusal;
} request_kind;

static const request_kind npt = {
    "npt_request",
    sshnpd_start_npt_session,
    handle_npt_request,
    "\"rvdHost\":\"relay.example\",\"rvdPort\":443,\"requestedHost\":\"db.internal\",\"requestedPort\":5432,"
    "\"timeout\":45500",
    true,
    "db.internal",
    "5432",
    "46",
    "db.internal:5432",
    "Connection to db.internal:5432 denied based on POLICY --permit-open [other.example:1]"};
static const request_kind ssh = {"ssh_request",
                                 sshnpd_start_ssh_session,
                                 handle_ssh_request,
                                 "\"direct\":true,\"host\":\"relay.example\",\"port\":443",
                                 false,
                                 "localhost",
                                 "2222",
                                 "30",
                                 "localhost:2222",
                                 "Client is not permitted connections to localhost:2222"};

static const request_kind npt_untimed = {
    .name = "npt_request",
    .start = sshnpd_start_npt_session,
    .fields = "\"rvdHost\":\"relay.example\",\"rvdPort\":443,\"requestedHost\":\"localhost\",\"requestedPort\":2222"};

static const request_kind npt_port_23 = {
    .name = "npt_request",
    .start = sshnpd_start_npt_session,
    .fields = "\"rvdHost\":\"relay.example\",\"rvdPort\":443,\"requestedHost\":\"localhost\",\"requestedPort\":23"};

static char *permitted_hosts[] = {"localhost", "db.internal"};
static uint16_t permitted_ports[] = {2222, 5432};
// Signs the daemon's responses and, here, the client's requests
static atchops_rsa_key_private_key test_key;

#define ENCRYPTED ",\"encryptRvdTraffic\":true"
#define ENCRYPTED_TWIN ",\"encryptRvdTraffic\":true,\"twinKeys\":true"
#define CLIENT_KEY ",\"clientEphemeralPK\":\"%s\",\"clientEphemeralPKType\":\"rsa2048\""
#define LEGACY_AUTH                                                                                                   \
  ",\"authenticateToRvd\":true,\"relayAuthMode\":\"payload\",\"relayAuthAesKey\":\"relay-key\","                      \
  "\"clientNonce\":\"2026-12-15T10:00:00.000Z\",\"rvdNonce\":\"2026-12-15T10:00:01.000Z\""

// How a run differs from the usual: the daemon's sshd port, the policy
// decision (NULL when no policy service decided), the key the client signed
// with, what starting srv and sending return, and the client's ephemeral
// public key (NULL for the test key)
typedef struct {
  uint16_t local_sshd_port;
  const sshnpd_policy_decision *policy;
  const char *client_signing_key;
  pid_t srv_pid;
  int send_result;
  const char *client_key;
} run_options;

static const run_options usual = {2222, NULL, NULL, SRV_PID, 0, NULL};

// A daemon that permits localhost:2222 and db.internal:5432
static sshnpd_params *daemon_params(uint16_t local_sshd_port) {
  static sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  params.atsign = "@daemon";
  params.device = "dev";
  params.permitopen_hosts = permitted_hosts;
  params.permitopen_ports = permitted_ports;
  params.permitopen_len = 2;
  params.local_sshd_port = local_sshd_port;
  return &params;
}

// The request of kind with the given extra fields and the client's ephemeral
// key (NULL for the test key)
static cJSON *request_payload(const request_kind *kind, const char *extra, const char *client_key) {
  char key_fields[1024];
  snprintf(key_fields, sizeof(key_fields), CLIENT_KEY, client_key != NULL ? client_key : TEST_PUBLIC_KEY_B64);
  char json[4096];
  snprintf(json, sizeof(json), "{\"sessionId\":\"" SESSION_ID "\",%s%s%s}", kind->fields, key_fields, extra);
  cJSON *payload = cJSON_Parse(json);
  if (payload == NULL) {
    printf("FAILED: %s: the test request does not parse\n", kind->name);
    exit(1);
  }
  return payload;
}

static fake_session *new_session(void) {
  fake_session *f = calloc(1, sizeof(fake_session));
  if (f == NULL) {
    printf("FAILED: out of memory\n");
    exit(1);
  }
  memset(&sent, 0, sizeof(sent));
  return f;
}

// Records what the daemon sent: a refusal is plain text, a response a signed
// envelope
static void read_reply(fake_session *f) {
  if (sent.count == 0) {
    return;
  }
  copy(f->reply_key, sizeof(f->reply_key), sent.key);
  f->reply_connection = sent.connection;
  if (sent.value[0] != '{') {
    f->errors = sent.count;
    copy(f->error, sizeof(f->error), sent.value);
    return;
  }
  f->responses = sent.count;
  f->envelope = cJSON_Parse(sent.value);
  f->response = cJSON_GetObjectItemCaseSensitive(f->envelope, "payload");
}

// Runs kind's session start over a request with the given extra fields
static fake_session *run_with(const request_kind *kind, const char *extra, run_options options) {
  fake_session *f = new_session();
  f->io.start_srv = fake_start_srv;
  f->io.atclient = &connection;
  f->io.params = daemon_params(options.local_sshd_port);
  f->io.requesting_atsign = "@client";
  f->io.signing_key = &test_key;
  f->srv_pid = options.srv_pid;
  sent.result = options.send_result;

  cJSON *payload = request_payload(kind, extra, options.client_key);
  kind->start(&f->io, payload, options.policy, options.client_signing_key, &f->is_child_process);
  cJSON_Delete(payload);
  read_reply(f);
  return f;
}

static fake_session *run(const request_kind *kind, const char *extra) { return run_with(kind, extra, usual); }

// Gives kind's handler a notification from @client holding a signed request,
// with fork faked so that srv appears to start and stay up
static fake_session *handle(const request_kind *kind, const char *extra, const sshnpd_policy_decision *policy) {
  fake_session *f = new_session();
  cJSON *payload = request_payload(kind, extra, NULL);
  char *signed_text = cJSON_PrintUnformatted(payload);
  unsigned char signature[256];
  char signature_base64[384];
  size_t signature_len = 0;
  if (signed_text == NULL ||
      atchops_rsa_sign(&test_key, ATCHOPS_MD_SHA256, (unsigned char *)signed_text, strlen(signed_text), signature) !=
          0 ||
      atchops_base64_encode(signature, sizeof(signature), signature_base64, sizeof(signature_base64),
                            &signature_len) != 0) {
    printf("FAILED: %s: could not sign the test request\n", kind->name);
    exit(1);
  }
  cJSON *request = cJSON_CreateObject();
  cJSON_AddItemToObject(request, "payload", payload);
  cJSON_AddStringToObject(request, "signature", signature_base64);
  cJSON_AddStringToObject(request, "hashingAlgo", "sha256");
  cJSON_AddStringToObject(request, "signingAlgo", "rsa2048");
  char *request_text = cJSON_PrintUnformatted(request);

  atclient_atnotification notification;
  atclient_atnotification_init(&notification);
  if (request_text == NULL || atclient_atnotification_set_from(&notification, "@client") != 0 ||
      atclient_atnotification_set_decrypted_value(&notification, request_text) != 0) {
    printf("FAILED: %s: could not build the test notification\n", kind->name);
    exit(1);
  }
  atclient_monitor_message message = {.notification = &notification};

  fake_process(SRV_PID, WAIT_RUNNING, 0);
  kind->handle(&connection, daemon_params(usual.local_sshd_port), &f->is_child_process, &message, test_key, policy);
  process.faked = false;
  read_reply(f);

  atclient_atnotification_free(&notification);
  cJSON_Delete(request);
  cJSON_free(request_text);
  cJSON_free(signed_text);
  return f;
}

static void fake_free(fake_session *f) {
  cJSON_Delete(f->envelope);
  free(f);
}

static size_t decoded_len(const char *b64) {
  unsigned char out[64];
  size_t len = 0;
  return atchops_base64_decode(b64, strlen(b64), out, sizeof(out), &len) == 0 ? len : 0;
}

static const char *response_field(const fake_session *f, const char *name) {
  return cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(f->response, name));
}

// Whether object's fields are exactly these names, in this order
static bool fields_are(const cJSON *object, const char *const *names, int count) {
  const cJSON *field = object == NULL ? NULL : object->child;
  for (int i = 0; i < count; i++) {
    if (field == NULL || strcmp(field->string, names[i]) != 0) {
      return false;
    }
    field = field->next;
  }
  return field == NULL;
}

// Whether the response envelope's signature is the daemon's over its payload
static bool response_is_signed(const fake_session *f) {
  const char *b64 = cJSON_GetStringValue(cJSON_GetObjectItemCaseSensitive(f->envelope, "signature"));
  char *text = cJSON_PrintUnformatted(f->response);
  atchops_rsa_key_public_key public_key;
  atchops_rsa_key_public_key_init(&public_key);
  unsigned char signature[384];
  size_t signature_len = 0;
  bool ok = b64 != NULL && text != NULL &&
            atchops_rsa_key_populate_public_key(&public_key, TEST_PUBLIC_KEY_B64, strlen(TEST_PUBLIC_KEY_B64)) == 0 &&
            atchops_base64_decode(b64, strlen(b64), signature, sizeof(signature), &signature_len) == 0 &&
            atchops_rsa_verify(&public_key, ATCHOPS_MD_SHA256, (unsigned char *)text, strlen(text), signature) == 0;
  atchops_rsa_key_public_key_free(&public_key);
  cJSON_free(text);
  return ok;
}

// Whether the response's field is plaintext encrypted to the client's key
static bool response_encrypts(const fake_session *f, const char *field, const char *plaintext) {
  const char *b64 = response_field(f, field);
  unsigned char ciphertext[256];
  size_t ciphertext_len = 0;
  char decrypted[256];
  size_t decrypted_len = 0;
  return b64 != NULL &&
         atchops_base64_decode(b64, strlen(b64), ciphertext, sizeof(ciphertext), &ciphertext_len) == 0 &&
         atchops_rsa_decrypt(&test_key, ciphertext, ciphertext_len, (unsigned char *)decrypted, sizeof(decrypted) - 1,
                             &decrypted_len) == 0 &&
         decrypted_len == strlen(plaintext) && memcmp(decrypted, plaintext, decrypted_len) == 0;
}

static int index_of(const fake_session *f, const char *arg) {
  for (int i = 0; i < f->argc; i++) {
    if (strcmp(f->argv[i], arg) == 0) {
      return i;
    }
  }
  return -1;
}

// Whether the srv's argument after flag is value
static bool arg_is(const fake_session *f, const char *flag, const char *value) {
  int i = index_of(f, flag);
  return i >= 0 && i + 1 < f->argc && strcmp(f->argv[i + 1], value) == 0;
}

static bool answered(const fake_session *f) { return f->errors == 0 && f->srv_starts == 1 && f->responses == 1; }

// Whether the reply went to the client, from the daemon, under the session's
// key, over the daemon's connection
static bool replied_to_client(const fake_session *f) {
  return strcmp(f->reply_key, REPLY_KEY) == 0 && f->reply_connection == &connection;
}

static void twin_key_session_test(const request_kind *kind) {
  fake_session *f = run(kind, ENCRYPTED_TWIN);
  const char *k = kind->name;
  expect(answered(f) && !f->is_child_process && replied_to_client(f), k,
         "Given a request with twin keys, when the daemon handles it, then it starts one srv and sends the client one "
         "response");
  expect(decoded_len(f->key_c2d) == 32 && decoded_len(f->iv_c2d) == 16 && decoded_len(f->key_d2c) == 32 &&
             decoded_len(f->iv_d2c) == 16 && strcmp(f->key_c2d, f->key_d2c) != 0 && strcmp(f->iv_c2d, f->iv_d2c) != 0,
         k, "Given a request with twin keys, when the srv is started, then each direction has its own key and iv");
  expect(strcmp(f->env_key_c2d, f->key_c2d) == 0 && strcmp(f->env_iv_c2d, f->iv_c2d) == 0 &&
             strcmp(f->env_key_d2c, f->key_d2c) == 0 && strcmp(f->env_iv_d2c, f->iv_d2c) == 0,
         k, "Given a request with twin keys, when the srv is started, then its environment holds each key and iv");
  expect(index_of(f, "--rv-e2ee") >= 0 && f->srv_parse_result == 0, k,
         "Given an encrypted request, when the srv is started, then it gets --rv-e2ee and accepts its arguments");
  expect((index_of(f, "--multi") >= 0) == kind->multi, k,
         kind->multi ? "Given an npt request, when the srv is started, then it takes several connections"
                     : "Given an ssh request, when the srv is started, then it takes one connection");
  expect(arg_is(f, "-h", "relay.example") && arg_is(f, "-p", "443"), k,
         "Given a request naming a relay, when the srv is started, then it connects to that relay");
  expect(arg_is(f, "--local-host", kind->local_host) && arg_is(f, "--local-port", kind->local_port) &&
             arg_is(f, "--timeout", kind->timeout),
         k, "Given a request, when the srv is started, then it bridges to the local service with the idle timeout");
  const char *fields[] = {"status", "sessionId", "aesKeyC2D", "ivC2D", "aesKeyD2C", "ivD2C"};
  const char *envelope_fields[] = {"payload", "signature", "hashingAlgo", "signingAlgo"};
  const char *session_id = response_field(f, "sessionId");
  const char *status = response_field(f, "status");
  expect(fields_are(f->response, fields, 6) && session_id != NULL && strcmp(session_id, SESSION_ID) == 0 &&
             status != NULL && strcmp(status, "connected") == 0,
         k,
         "Given a request with twin keys, when the daemon answers it, then the response has status connected, its "
         "sessionId, aesKeyC2D, ivC2D, aesKeyD2C and ivD2C, in that order");
  expect(fields_are(f->envelope, envelope_fields, 4) && response_is_signed(f), k,
         "Given a request, when the daemon answers it, then the response is signed with the daemon's key");
  expect(response_encrypts(f, "aesKeyC2D", f->key_c2d) && response_encrypts(f, "ivC2D", f->iv_c2d) &&
             response_encrypts(f, "aesKeyD2C", f->key_d2c) && response_encrypts(f, "ivD2C", f->iv_d2c),
         k,
         "Given a request with twin keys, when the daemon answers it, then the response carries the srv's keys and "
         "ivs, encrypted to the client's key");
  fake_free(f);
}

static void single_key_session_test(const request_kind *kind) {
  const char *k = kind->name;
  fake_session *f = run(kind, ENCRYPTED);
  expect(answered(f) && decoded_len(f->key_c2d) == 32 && decoded_len(f->iv_c2d) == 16 && f->key_d2c[0] == '\0' &&
             f->iv_d2c[0] == '\0' && f->env_key_d2c[0] == '\0' && f->srv_parse_result == 0,
         k, "Given an encrypted request without twinKeys, when the srv is started, then it has one key and iv");
  const char *fields[] = {"status", "sessionId", "sessionAESKey", "sessionIV"};
  expect(fields_are(f->response, fields, 4) && response_encrypts(f, "sessionAESKey", f->key_c2d) &&
             response_encrypts(f, "sessionIV", f->iv_c2d),
         k,
         "Given an encrypted request without twinKeys, when the daemon answers it, then the response has status, "
         "sessionId, sessionAESKey and sessionIV, in that order");
  fake_free(f);
}

static void unencrypted_session_test(const request_kind *kind) {
  const char *k = kind->name;
  fake_session *f = run(kind, ",\"encryptRvdTraffic\":false,\"twinKeys\":true");
  expect(answered(f) && index_of(f, "--rv-e2ee") < 0 && f->env_key_c2d[0] == '\0', k,
         "Given a request with encryption off, when the srv is started, then it gets no --rv-e2ee and no key");
  const char *fields[] = {"status", "sessionId"};
  expect(fields_are(f->response, fields, 2), k,
         "Given a request with encryption off, when the daemon answers it, then the response carries no key");
  fake_free(f);
}

static void legacy_auth_test(const request_kind *kind) {
  fake_session *f = run(kind, ENCRYPTED_TWIN LEGACY_AUTH);
  expect(answered(f) && index_of(f, "--rv-auth") >= 0 && index_of(f, "--relay-auth-mode") < 0 &&
             strstr(f->env_rv_auth, "\"signature\"") != NULL && f->env_escr_session_id[0] == '\0',
         kind->name,
         "Given a request asking for legacy relay auth, when the srv is started, then it gets --rv-auth and a signed "
         "RV_AUTH");
  fake_free(f);

  f = run(kind, ENCRYPTED_TWIN ",\"authenticateToRvd\":true");
  expect(f->srv_starts == 0 && f->errors == 0 && f->responses == 0, kind->name,
         "Given a request asking for legacy relay auth without nonces, when the daemon handles it, then it starts no "
         "srv and sends nothing");
  fake_free(f);
}

static void escr_auth_test(const request_kind *kind) {
  fake_session *f = run(kind, ENCRYPTED_TWIN ",\"authenticateToRvd\":true,\"relayAuthMode\":\"escr\","
                                             "\"relayAuthAesKey\":\"relay-key\"");
  expect(answered(f) && arg_is(f, "--relay-auth-mode", "escr") && index_of(f, "--rv-auth") < 0 &&
             f->env_rv_auth[0] == '\0' && strcmp(f->env_escr_session_id, SESSION_ID) == 0 &&
             strcmp(f->env_escr_aes_key, "relay-key") == 0 &&
             strcmp(f->env_escr_uri, "public:_apsk.primary.a.__e@daemon") == 0 &&
             strcmp(f->env_escr_signing_key, TEST_PRIVATE_KEY_B64) == 0 && f->srv_parse_result == 0,
         kind->name,
         "Given a request asking for escr relay auth, when the srv is started, then it gets --relay-auth-mode escr "
         "and the escr values");
  fake_free(f);

  f = run(kind, ENCRYPTED_TWIN ",\"authenticateToRvd\":true,\"relayAuthMode\":\"escr\",\"clientNonce\":\"a\","
                               "\"rvdNonce\":\"b\"");
  expect(answered(f) && index_of(f, "--rv-auth") >= 0 && index_of(f, "--relay-auth-mode") < 0 &&
             f->env_escr_session_id[0] == '\0',
         kind->name,
         "Given a request asking for escr relay auth without relayAuthAesKey, when the srv is started, then it uses "
         "legacy relay auth");
  fake_free(f);
}

static void unreadable_client_key_test(const request_kind *kind) {
  run_options options = usual;
  options.client_key = "bm90IGEga2V5";
  const char *extras[] = {ENCRYPTED, ENCRYPTED_TWIN};
  for (int i = 0; i < 2; i++) {
    fake_session *f = run_with(kind, extras[i], options);
    expect(f->srv_starts == 0 && f->errors == 0 && f->responses == 0, kind->name,
           i == 0 ? "Given a single-key request whose ephemeral key cannot be read, when the daemon handles it, then it "
                    "starts no srv and sends nothing"
                  : "Given a twin-key request whose ephemeral key cannot be read, when the daemon handles it, then it "
                    "starts no srv and sends nothing");
    fake_free(f);
  }
}

static void timeout_test(void) {
  const struct {
    const request_kind *kind;
    const char *extra;
    const char *timeout;
    const char *what;
  } rows[] = {
      {&npt_untimed, "", "30", "Given an npt request with no timeout, when the srv is started, then it gets 30"},
      {&npt_untimed, ",\"timeout\":0", "30",
       "Given an npt request with a timeout of 0, when the srv is started, then it gets 30"},
      {&npt_untimed, ",\"timeout\":1", "1",
       "Given an npt request with a timeout of 1 ms, when the srv is started, then it gets 1 second"},
      {&npt_untimed, ",\"timeout\":1e15", "31536000",
       "Given an npt request with a timeout over 365 days, when the srv is started, then it gets 365 days"},
      {&ssh, ",\"timeout\":45500", "30",
       "Given an ssh request naming a timeout, when the srv is started, then it gets 30"},
  };
  for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
    fake_session *f = run(rows[i].kind, rows[i].extra);
    expect(f->srv_starts == 1 && arg_is(f, "--timeout", rows[i].timeout), rows[i].kind->name, rows[i].what);
    fake_free(f);
  }
}

// Whether f is a refusal sent to the client, starting with text, with no srv
static bool refused(const fake_session *f, const char *text) {
  return f->errors == 1 && replied_to_client(f) && strncmp(f->error, text, strlen(text)) == 0 && f->srv_starts == 0 &&
         f->responses == 0;
}

static void permit_open_test(void) {
  fake_session *f = run(&npt_port_23, ENCRYPTED_TWIN);
  expect(refused(f, "Connection to localhost:23 denied based on daemon --permit-open "
                    "[localhost:2222, db.internal:5432]"),
         "npt_request",
         "Given a port the daemon does not permit, when the daemon handles the request, then it tells the client and "
         "starts no srv");
  fake_free(f);

  run_options other_port = usual;
  other_port.local_sshd_port = 2223;
  f = run_with(&ssh, ENCRYPTED_TWIN, other_port);
  expect(refused(f, "Daemon does not permit connections to localhost:2223"), "ssh_request",
         "Given an sshd port the daemon does not permit, when the daemon handles the request, then it tells the "
         "client and starts no srv");
  fake_free(f);
}

static FILE *log_file;

// Keeps what the daemon logs at level and above, until log_end
static void log_begin(enum atlogger_logging_level level) {
  log_file = tmpfile();
  if (log_file == NULL) {
    printf("FAILED: could not open a log file\n");
    exit(1);
  }
  atlogger_set_logging_stream(log_file);
  atlogger_set_logging_level(level);
}

static void log_end(char *log, size_t log_size) {
  atlogger_set_logging_stream(stdout);
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_NONE);
  rewind(log_file);
  size_t n = fread(log, 1, log_size - 1, log_file);
  log[n] = '\0';
  fclose(log_file);
}

// A policy service's decision allowing only entry
static sshnpd_policy_decision policy_allowing(const char *entry) {
  static char *list[1];
  list[0] = (char *)entry;
  sshnpd_policy_decision decision = {.authorized = true, .permit_open = list, .permit_open_len = 1};
  return decision;
}

static void handled_request_test(const request_kind *kind) {
  const char *k = kind->name;
  sshnpd_policy_decision allows = policy_allowing(kind->policy_entry);
  fake_session *f = handle(kind, ENCRYPTED_TWIN, &allows);
  expect(process.forks == 1 && f->responses == 1 && f->errors == 0 && replied_to_client(f) && response_is_signed(f) &&
             !f->is_child_process,
         k,
         "Given a signed request the policy permits, when its notification is handled, then the daemon forks one srv "
         "and sends the client a signed response");
  size_t watched = srv_starts_count();
  srv_starts_reaped(SRV_PID);
  expect(watched == 1 && srv_starts_count() == 0, k,
         "Given a forked srv, when its notification is handled, then the daemon watches that srv's start");
  fake_free(f);

  sshnpd_policy_decision refuses = policy_allowing("other.example:1");
  f = handle(kind, ENCRYPTED_TWIN, &refuses);
  expect(process.forks == 0 && f->errors == 1 && f->responses == 0 && replied_to_client(f) &&
             strcmp(f->error, kind->policy_refusal) == 0,
         k,
         "Given a signed request the policy does not permit, when its notification is handled, then the daemon tells "
         "the client and forks nothing");
  fake_free(f);
}

static void watched_session_test(const request_kind *kind) {
  const char *k = kind->name;
  run_options options = usual;
  options.client_signing_key = SIGNING_KEY;

  fake_session *f = run_with(kind, ENCRYPTED_TWIN, options);
  expect(client_sessions_count() == 1 && client_sessions_is_watched(SESSION_ID) && f->responses == 1, k,
         "Given a request its client signed, when the daemon starts the session, then it watches it");
  expect(client_sessions_reaped(SRV_PID, 0), k,
         "Given a watched session, when its srv pid is reaped, then the daemon knows the pid as that session's");
  client_sessions_free();
  fake_free(f);

  f = run(kind, ENCRYPTED_TWIN);
  expect(client_sessions_count() == 0, k,
         "Given a request with no signing key, when the daemon starts the session, then it watches nothing");
  fake_free(f);

  options.send_result = 1;
  f = run_with(kind, ENCRYPTED_TWIN, options);
  expect(client_sessions_is_watched(SESSION_ID) && f->responses == 1, k,
         "Given a response that cannot be sent, when the daemon has started the srv, then it still watches the "
         "session");
  client_sessions_free();
  fake_free(f);

  options.send_result = 0;
  options.srv_pid = -1;
  f = run_with(kind, ENCRYPTED_TWIN, options);
  expect(f->srv_starts == 1 && f->responses == 0 && client_sessions_count() == 0 && !f->is_child_process, k,
         "Given an srv that cannot be started, when the daemon handles the request, then it sends no response and "
         "watches nothing");
  client_sessions_free();
  fake_free(f);

  options.srv_pid = 0;
  f = run_with(kind, ENCRYPTED_TWIN, options);
  expect(f->is_child_process && f->responses == 0 && client_sessions_count() == 0, k,
         "Given a child process whose srv did not start, when it returns, then it is marked as the child and sends "
         "no response");
  client_sessions_free();
  fake_free(f);
}

#define OFFER(names) ",\"tunnelCiphers\":" names

static const char malformed_offer_refused[] = "This daemon refuses the session because its request's tunnelCiphers is "
                                              "not a list of cipher names";

// Whether the response names cipher as its tunnelCipher
static bool response_names(const fake_session *f, const char *cipher) {
  const char *named = response_field(f, "tunnelCipher");
  return named != NULL && strcmp(named, cipher) == 0;
}

// A cipher this build supports, by name, or NULL when it has neither
static const char *a_supported_cipher(void) {
  enum tunnel_cipher order[SSHNPD_TUNNEL_CIPHER_COUNT];
  return sshnpd_tunnel_cipher_order(true, order) > 0 ? tunnel_cipher_name(order[0]) : NULL;
}

// Whether base64 decodes to the len bytes at bytes
static bool decodes_to(const char *base64, const unsigned char *bytes, size_t len) {
  unsigned char out[64];
  size_t out_len = 0;
  return atchops_base64_decode(base64, strlen(base64), out, sizeof(out), &out_len) == 0 && out_len == len &&
         memcmp(out, bytes, len) == 0;
}

// Whether the response carries, encrypted to the client's key, the secrets and
// ivs the srv was started with
static bool response_carries_srv_keys(const fake_session *f) {
  return response_encrypts(f, "aesKeyC2D", f->key_c2d) && response_encrypts(f, "ivC2D", f->iv_c2d) &&
         response_encrypts(f, "aesKeyD2C", f->key_d2c) && response_encrypts(f, "ivD2C", f->iv_d2c);
}

static int count_of(const char *text, const char *needle) {
  int count = 0;
  for (const char *at = strstr(text, needle); at != NULL; at = strstr(at + 1, needle)) {
    count++;
  }
  return count;
}

// Runs kind's session start, keeping what it logs at info level and above
static fake_session *run_logged(const request_kind *kind, const char *extra, char *log, size_t log_size) {
  log_begin(ATLOGGER_LOGGING_LEVEL_INFO);
  fake_session *f = run(kind, extra);
  log_end(log, log_size);
  return f;
}

// Whether log names one tunnel cipher, once, as name
static bool logs_tunnel_cipher(const char *log, const char *name) {
  char line[64];
  snprintf(line, sizeof(line), "Tunnel cipher: %s\n", name);
  return count_of(log, line) == 1 && count_of(log, "Tunnel cipher:") == 1;
}

static void negotiated_cipher_session_test(const request_kind *kind, enum tunnel_cipher parsed) {
  if (!tunnel_cipher_is_supported(parsed)) {
    return;
  }
  const char *cipher = tunnel_cipher_name(parsed);
  char extra[128];
  snprintf(extra, sizeof(extra), ENCRYPTED OFFER("[\"%s\"]"), cipher);
  char log[8192];
  fake_session *f = run_logged(kind, extra, log, sizeof(log));
  const char *k = kind->name;
  expect(logs_tunnel_cipher(log, parsed == TUNNEL_CIPHER_AES256GCM ? "AES-256-GCM" : "ChaCha20-Poly1305"), k,
         "The daemon's log names the tunnel's cipher: one line, naming the negotiated cipher");
  expect(answered(f) && !f->is_child_process && replied_to_client(f), k,
         "Given a client that offers a cipher, when the daemon handles its request, then it starts one srv and sends "
         "the client one response");
  expect(decoded_len(f->key_c2d) == 32 && decoded_len(f->key_d2c) == 32 && decoded_len(f->iv_c2d) == 12 &&
             decoded_len(f->iv_d2c) == 12,
         k, "Given a negotiated cipher, when the srv is started, then each direction has a 32-byte secret and a "
            "12-byte iv");
  expect(strcmp(f->key_c2d, f->key_d2c) != 0 && strcmp(f->iv_c2d, f->iv_d2c) != 0, k,
         "A session with a negotiated cipher always has a key for each direction: when a request without twinKeys "
         "offers a cipher, then the two secrets and ivs differ");
  int e2ee = index_of(f, "--rv-e2ee");
  expect(e2ee >= 0 && e2ee + 2 < f->argc && strcmp(f->argv[e2ee + 1], "--rv-cipher") == 0 &&
             strcmp(f->argv[e2ee + 2], cipher) == 0,
         k, "Given a negotiated cipher, when the srv is started, then it gets --rv-cipher after --rv-e2ee");
  const srv_tunnel_keys_t *keys = &f->srv_params.tunnel_keys;
  expect(f->srv_parse_result == 0 && f->srv_params.tunnel_cipher == parsed && keys->cipher == parsed &&
             decodes_to(f->key_c2d, keys->secret_c2d, sizeof(keys->secret_c2d)) &&
             decodes_to(f->iv_c2d, keys->iv_c2d, sizeof(keys->iv_c2d)) &&
             decodes_to(f->key_d2c, keys->secret_d2c, sizeof(keys->secret_d2c)) &&
             decodes_to(f->iv_d2c, keys->iv_d2c, sizeof(keys->iv_d2c)),
         k,
         "Given a negotiated cipher, when the srv parses the arguments and environment the daemon prepares, then it "
         "has that cipher and each direction's secret and iv");
  const char *fields[] = {"status", "sessionId", "aesKeyC2D", "ivC2D", "aesKeyD2C", "ivD2C", "tunnelCipher"};
  expect(fields_are(f->response, fields, 7) && response_names(f, cipher) && response_is_signed(f), k,
         "Given a negotiated cipher, when the daemon answers, then its signed response names it as tunnelCipher, after "
         "the keys");
  expect(response_carries_srv_keys(f), k,
         "Given a negotiated cipher, when the daemon answers, then the response carries the srv's secrets and ivs, "
         "encrypted to the client's key");
  fake_free(f);
}

// The choice rules are pinned by test_tunnel_cipher_choice; here, that this
// daemon's own order is the one they are given
static void daemon_order_test(const request_kind *kind) {
  if (!tunnel_cipher_is_supported(TUNNEL_CIPHER_AES256GCM) ||
      !tunnel_cipher_is_supported(TUNNEL_CIPHER_CHACHA20POLY1305)) {
    return;
  }
  enum tunnel_cipher order[SSHNPD_TUNNEL_CIPHER_COUNT];
  sshnpd_tunnel_cipher_order(sshnpd_aes_gcm_in_hardware(), order);
  const char *daemon_first = tunnel_cipher_name(order[0]);
  fake_session *f = run(kind, ENCRYPTED_TWIN OFFER("[\"aes256gcm\",\"chacha20poly1305\"]"));
  expect(answered(f) && response_names(f, daemon_first) && arg_is(f, "--rv-cipher", daemon_first), kind->name,
         "Two sides that both put AES-256-GCM first agree on it (where this daemon puts ChaCha20-Poly1305 first: A "
         "client and a daemon that put different ciphers first agree on ChaCha20-Poly1305): when the client puts "
         "aes256gcm first, then the daemon chooses the cipher it puts first itself");
  fake_free(f);
}

static void aes_ctr_fallback_test(const request_kind *kind) {
  const char *k = kind->name;
  char log[8192];
  fake_session *f = run_logged(kind, ENCRYPTED OFFER("[\"somethingnewer\"]"), log, sizeof(log));
  const char *fields[] = {"status", "sessionId", "sessionAESKey", "sessionIV"};
  expect(answered(f) && index_of(f, "--rv-cipher") < 0 && fields_are(f->response, fields, 4) &&
             decoded_len(f->iv_c2d) == 16 && f->srv_parse_result == 0 &&
             f->srv_params.tunnel_cipher == TUNNEL_CIPHER_UNKNOWN,
         k,
         "A session with a client that offers no cipher falls back to AES-CTR: when a request offers no cipher the "
         "daemon knows, then the session uses AES-CTR");
  expect(logs_tunnel_cipher(log, "AES-CTR"), k, "The daemon's log names the tunnel's cipher: one line, AES-CTR");
  fake_free(f);
}

static void unencrypted_offer_test(const request_kind *kind) {
  const char *k = kind->name;
  char log[8192];
  fake_session *f = run_logged(
      kind, ",\"encryptRvdTraffic\":false" OFFER("[\"aes256gcm\",\"chacha20poly1305\"]"), log, sizeof(log));
  const char *fields[] = {"status", "sessionId"};
  expect(answered(f) && index_of(f, "--rv-e2ee") < 0 && index_of(f, "--rv-cipher") < 0 &&
             fields_are(f->response, fields, 2) && f->env_key_c2d[0] == '\0',
         k,
         "Given a request with encryption off that offers a cipher, when the daemon handles it, then the session has "
         "no cipher and no key");
  expect(logs_tunnel_cipher(log, "none"), k, "The daemon's log names the tunnel's cipher: one line, none");
  fake_free(f);
}

// Through the real handlers, whose signature check covers tunnelCiphers
static void handled_offer_test(const request_kind *kind) {
  const char *k = kind->name;
  sshnpd_policy_decision allows = policy_allowing(kind->policy_entry);
  const char *cipher = a_supported_cipher();
  char extra[128];
  fake_session *f;
  if (cipher != NULL) {
    snprintf(extra, sizeof(extra), ENCRYPTED_TWIN OFFER("[\"%s\"]"), cipher);
    f = handle(kind, extra, &allows);
    expect(process.forks == 1 && f->responses == 1 && f->errors == 0 && response_names(f, cipher) &&
               response_is_signed(f),
           k,
           "Given a signed request that offers a cipher, when its notification is handled, then the daemon forks one "
           "srv and its response names the cipher");
    srv_starts_reaped(SRV_PID);
    fake_free(f);
  }

  f = handle(kind, ENCRYPTED_TWIN OFFER("\"aes256gcm\""), &allows);
  expect(process.forks == 0 && f->errors == 1 && f->responses == 0 && replied_to_client(f) &&
             strcmp(f->error, malformed_offer_refused) == 0,
         k,
         "A daemon refuses an offer that is not a list of cipher names: when a signed request's notification is "
         "handled, then the daemon tells the client it is malformed and forks nothing");
  fake_free(f);
}

static const sshnpd_srv_session legacy_srv_session = {
    .relay_host = "relay.example", .relay_port = 443, .local_host = "localhost",      .local_port = 22,
    .timeout_seconds = 30,         .authenticate_to_rvd = true, .rvd_auth_string = "signed-auth"};

// Forks the srv of legacy_srv_session with fork and waitpid faked, returning
// what start_srv returned and what it logged
static pid_t fork_faked(pid_t fork_result, enum wait_result wait, int wait_status, char *log, size_t log_size) {
  sshnpd_session_io io = sshnpd_session_io_for(&connection, NULL, "@client", &test_key);
  log_begin(ATLOGGER_LOGGING_LEVEL_ERROR);
  fake_process(fork_result, wait, wait_status);
  pid_t pid = io.start_srv(&io, &legacy_srv_session);
  process.faked = false;
  log_end(log, log_size);
  return pid;
}

static void failed_fork_test(void) {
  const struct {
    pid_t fork_result;
    enum wait_result wait;
    int wait_status;
    const char *line;
    const char *what;
  } rows[] = {
      {-1, WAIT_RUNNING, 0, "Failed to fork the srv process",
       "Given fork fails, when the srv is forked, then the daemon reports it was not started and watches nothing"},
      {SRV_PID, WAIT_EXITED, 1 << 8, "srv process exited with status",
       "Given an srv that has already exited, when it is forked, then the daemon reports it was not started and logs "
       "its status"},
      {SRV_PID, WAIT_EXITED, SIGKILL, "srv process exited abnormally",
       "Given an srv already killed by a signal, when it is forked, then the daemon reports it was not started and "
       "logs that it exited abnormally"},
      {SRV_PID, WAIT_FAILED, 0, "Failed to wait for srv process",
       "Given waitpid fails, when the srv is forked, then the daemon reports it was not started and watches nothing"},
  };
  for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
    char log[1024];
    pid_t pid = fork_faked(rows[i].fork_result, rows[i].wait, rows[i].wait_status, log, sizeof(log));
    expect(pid == -1 && srv_starts_count() == 0 && strstr(log, rows[i].line) != NULL, "srv", rows[i].what);
  }
}

// NOTE: the child path puts the srv's pipe on descriptor 3 and closes those
// above it, so nothing here may hold a file open, a log included
static void child_of_failed_exec_test(void) {
  sshnpd_session_io io = sshnpd_session_io_for(&connection, NULL, "@client", &test_key);
  fake_process(0, WAIT_RUNNING, 0);
  pid_t pid = io.start_srv(&io, &legacy_srv_session);
  process.faked = false;
  expect(pid == 0 && process.execs == 1, "srv",
         "Given the forked child cannot exec srv, when start_srv returns in it, then it returns 0, so the child does "
         "not carry on as a daemon");
  unsetenv("SRV_READY_FD");
  clear_session_environment();
}

// Stands in for the srv worker the daemon re-execs itself as: exits with 1
// unless its arguments and environment are legacy_srv_session's, else reports
// that it has reached the relay, writes a byte to its stdin to say so, and
// stays up until the other end of its stdin closes
static int stand_in_srv(int argc, char **argv) {
  const char *auth = getenv("RV_AUTH");
  const char *ready = getenv("SRV_READY_FD");
  if (argc < 4 || strcmp(argv[2], "-h") != 0 || strcmp(argv[3], "relay.example") != 0 ||
      strcmp(argv[argc - 1], "--rv-auth") != 0 || auth == NULL || strcmp(auth, "signed-auth") != 0 || ready == NULL) {
    return 1;
  }
  const char *report = SRV_COMPLETION_STRING "\n";
  char byte = 0;
  if (write(atoi(ready), report, strlen(report)) < 0 || write(STDIN_FILENO, &byte, 1) != 1) {
    return 1;
  }
  while (read(STDIN_FILENO, &byte, 1) > 0) {
  }
  return 0;
}

static void forked_srv_test(void) {
  clear_session_environment();
  sshnpd_session_io io = sshnpd_session_io_for(&connection, NULL, "@client", &test_key);
  int pair[2];
  int saved_stdin = dup(STDIN_FILENO);
  if (saved_stdin < 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0 || dup2(pair[1], STDIN_FILENO) < 0) {
    printf("FAILED: could not give the srv a stdin\n");
    exit(1);
  }
  pid_t pid = io.start_srv(&io, &legacy_srv_session);
  if (pid == 0) {
    _exit(1);
  }
  dup2(saved_stdin, STDIN_FILENO);
  close(saved_stdin);
  close(pair[1]);
  expect(pid > 0 && srv_starts_count() == 1, "srv",
         "Given a session, when its srv is forked, then the daemon gets its pid and watches it start");

  // the read returns once the srv has written its report, or has exited
  char byte;
  bool reported = read(pair[0], &byte, 1) == 1;
  srv_starts_poll(0);
  int status = 0;
  expect(reported && srv_starts_count() == 0 && pid > 0 && waitpid(pid, &status, WNOHANG) == 0, "srv",
         "Given a forked srv, when it reports on its pipe, then the daemon stops watching it and leaves it running");
  close(pair[0]);
  if (pid > 0) {
    waitpid(pid, &status, 0);
  }
}

int main(int argc, char **argv) {
  if (argc > 1) {
    return stand_in_srv(argc, argv);
  }
  // unbuffered, so a forked child does not write this process's output again
  setvbuf(stdout, NULL, _IONBF, 0);
  *(void **)&real_fork = dlsym(RTLD_NEXT, "fork");
  *(void **)&real_waitpid = dlsym(RTLD_NEXT, "waitpid");
  *(void **)&real_execv = dlsym(RTLD_NEXT, "execv");
  if (real_fork == NULL || real_waitpid == NULL || real_execv == NULL) {
    printf("FAILED: could not find the C library's process calls\n");
    return 1;
  }
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_NONE);
  atchops_rsa_key_private_key_init(&test_key);
  if (atchops_rsa_key_populate_private_key(&test_key, TEST_PRIVATE_KEY_B64, strlen(TEST_PRIVATE_KEY_B64)) != 0) {
    printf("FAILED: could not load the test key\n");
    return 1;
  }
  atkeys.pkam_private_key_base64 = (char *)TEST_PRIVATE_KEY_B64;
  const request_kind *kinds[] = {&npt, &ssh};
  for (int i = 0; i < 2; i++) {
    twin_key_session_test(kinds[i]);
    single_key_session_test(kinds[i]);
    unencrypted_session_test(kinds[i]);
    legacy_auth_test(kinds[i]);
    escr_auth_test(kinds[i]);
    unreadable_client_key_test(kinds[i]);
    watched_session_test(kinds[i]);
    handled_request_test(kinds[i]);
    handled_offer_test(kinds[i]);
  }
  // one of each through one handler, as the handlers share the session start
  negotiated_cipher_session_test(&npt, TUNNEL_CIPHER_AES256GCM);
  negotiated_cipher_session_test(&ssh, TUNNEL_CIPHER_CHACHA20POLY1305);
  daemon_order_test(&npt);
  aes_ctr_fallback_test(&ssh);
  unencrypted_offer_test(&npt);
  timeout_test();
  permit_open_test();
  forked_srv_test();
  failed_fork_test();
  // last, since its child path closes descriptors
  child_of_failed_exec_test();
  atchops_rsa_key_private_key_free(&test_key);
  printf("Tests failed: %d\n", failures);
  return failures;
}
