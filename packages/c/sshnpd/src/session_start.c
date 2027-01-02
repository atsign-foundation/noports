#include <atlogger/atlogger.h>
#include <errno.h>
#include <mbedtls/platform_util.h>
#include <sshnpd/client_sessions.h>
#include <sshnpd/daemon.h>
#include <sshnpd/handler_commons.h>
#include <sshnpd/session_start.h>
#include <sshnpd/tunnel_cipher_choice.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define LOGGER_TAG "SESSION"

// Forks the srv, which reports on a pipe once it has reached the relay
static pid_t fork_srv(const sshnpd_session_io *io, const sshnpd_srv_session *session) {
  (void)io;
  int ready[2] = {-1, -1};
  if (pipe(ready) != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to make a pipe for srv: %s\n", strerror(errno));
    ready[0] = ready[1] = -1;
  }

  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_DEBUG, "Running fork()...\n");

  pid_t pid = fork();
  int status;

  if (pid == 0) {
    if (ready[0] >= 0) {
      close(ready[0]);
    }
    run_srv_process(session, ready[1]); // returns only on failure, which it logs
    return 0;
  } else if (pid > 0) {
    if (ready[1] >= 0) {
      close(ready[1]);
      ready[1] = -1;
    }

    // since we use WNOHANG,
    // waitpid will return -1, if an error occurred
    // waitpid will return 0, if the child process has not exited
    // waitpid will return the pid of the child process if it has exited
    int waitpid_return = waitpid(pid, &status, WNOHANG); // Don't wait for srv - we want it to be running in the bg
    if (waitpid_return > 0) {
      // child process has already exited
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "srv process has already exited\n");
      if (WIFEXITED(status)) {
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "srv process exited with status %d\n", status);
      } else {
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "srv process exited abnormally\n");
      }
    } else if (waitpid_return == -1) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to wait for srv process: %s\n", strerror(errno));
    } else {
      // NOTE: the reply doesn't wait for srv to reach the relay, since the
      // client chooses the relay and this loop serves every request
      if (ready[0] >= 0) {
        srv_starts_watch(pid, ready[0], sshnpd_monotonic_ms());
      }
      return pid;
    }
  } else {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to fork the srv process: %s\n", strerror(errno));
  }

  for (int i = 0; i < 2; i++) {
    if (ready[i] >= 0) {
      close(ready[i]);
    }
  }
  return -1;
}

sshnpd_session_io sshnpd_session_io_for(atclient *atclient, sshnpd_params *params, char *requesting_atsign,
                                        atchops_rsa_key_private_key *signing_key) {
  sshnpd_session_io io = {
      .start_srv = fork_srv,
      .atclient = atclient,
      .params = params,
      .requesting_atsign = requesting_atsign,
      .signing_key = signing_key,
  };
  return io;
}

// A session key and iv: base64 for the srv, and encrypted to the client's key
// for the response
typedef struct {
  unsigned char *key;
  char *key_encrypted;
  unsigned char *iv;
  char *iv_encrypted;
} session_key;

static void session_key_free(session_key *k) {
  if (k->key != NULL) {
    mbedtls_platform_zeroize(k->key, strlen((char *)k->key));
  }
  if (k->iv != NULL) {
    mbedtls_platform_zeroize(k->iv, strlen((char *)k->iv));
  }
  free(k->key);
  free(k->key_encrypted);
  free(k->iv);
  free(k->iv_encrypted);
}

// The name of a session's tunnel cipher, as the client's progress output gives it
static const char *tunnel_cipher_display_name(bool encrypt, enum tunnel_cipher cipher) {
  if (!encrypt) {
    return "none";
  }
  switch (cipher) {
  case TUNNEL_CIPHER_AES256GCM:
    return "AES-256-GCM";
  case TUNNEL_CIPHER_CHACHA20POLY1305:
    return "ChaCha20-Poly1305";
  default:
    return "AES-CTR";
  }
}

void sshnpd_start_session(const sshnpd_session_io *io, cJSON *payload, sshnpd_srv_session session,
                          const char *client_signing_key, bool *is_child_process) {
  session.encrypt = cJSON_IsTrue(cJSON_GetObjectItem(payload, "encryptRvdTraffic"));
  enum tunnel_cipher order[SSHNPD_TUNNEL_CIPHER_COUNT];
  size_t order_len = sshnpd_tunnel_cipher_order(sshnpd_aes_gcm_in_hardware(), order);
  const char *refusal =
      sshnpd_session_tunnel_cipher(payload, session.encrypt, order, order_len, &session.tunnel_cipher);
  if (refusal != NULL) {
    char *session_id = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "sessionId"));
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN, "Refusing session %s from %s: %s\n", session_id,
                 io->requesting_atsign, refusal);
    send_session_error(io->atclient, io->params, io->requesting_atsign, session_id, refusal);
    return;
  }

  session.authenticate_to_rvd = cJSON_IsTrue(cJSON_GetObjectItem(payload, "authenticateToRvd"));
  char *escr_signing_key_uri = NULL;
  sshnpd_escr_context escr_context;

  if (session.authenticate_to_rvd) {
    // RelayAuthMode: absent or "payload" means the legacy signed auth string,
    // "escr" means encrypted signed challenge response (required for relays
    // running on a single shared port, e.g. 443)
    char *relay_auth_mode = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "relayAuthMode"));
    if (relay_auth_mode != NULL && strcmp(relay_auth_mode, "escr") == 0) {
      char *relay_auth_aes_key = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "relayAuthAesKey"));
      char *session_id_str = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "sessionId"));
      if (relay_auth_aes_key != NULL && session_id_str != NULL) {
        escr_signing_key_uri = public_signing_key_uri(&atkeys, io->params->atsign);
      }
      if (escr_signing_key_uri != NULL) {
        escr_context.session_id = session_id_str;
        escr_context.aes_key_base64 = relay_auth_aes_key;
        escr_context.signing_key_uri = escr_signing_key_uri;
        escr_context.signing_key_base64 = atkeys.pkam_private_key_base64;
        session.escr = &escr_context;
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Session will use escr relay auth\n");
      } else {
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                     "escr relay auth requested but request is missing relayAuthAesKey or sessionId - falling back to "
                     "legacy relay auth\n");
      }
    }
    if (session.escr == NULL && create_rvd_auth_string(payload, io->signing_key, &session.rvd_auth_string) != 0) {
      return;
    }
  }

  // NOTE: a session with a negotiated cipher has a secret and iv for each direction
  bool negotiated = session.tunnel_cipher != TUNNEL_CIPHER_UNKNOWN;
  bool twin_keys = session.encrypt && (negotiated || cJSON_IsTrue(cJSON_GetObjectItem(payload, "twinKeys")));
  session_key c2d = {0}, d2c = {0};

  // NOTE: setup_rvd_session_encryption frees what it allocated when it fails,
  // so the pointers it leaves behind must not be freed again
  if (session.encrypt && setup_rvd_session_encryption(payload, session.tunnel_cipher, &c2d.key, &c2d.key_encrypted,
                                                      &c2d.iv, &c2d.iv_encrypted) != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to setup rvd session encryption\n");
    memset(&c2d, 0, sizeof(c2d));
    goto exit;
  }
  if (twin_keys) {
    // A second key and iv for the daemon to client direction
    if (!negotiated) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Session will use twinned keys\n");
    }
    if (setup_rvd_session_encryption(payload, session.tunnel_cipher, &d2c.key, &d2c.key_encrypted, &d2c.iv,
                                     &d2c.iv_encrypted) != 0) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to setup rvd session d2c encryption\n");
      memset(&d2c, 0, sizeof(d2c));
      goto exit;
    }
  }
  session.key_c2d = c2d.key;
  session.iv_c2d = c2d.iv;
  session.key_d2c = d2c.key;
  session.iv_d2c = d2c.iv;

  pid_t pid = io->start_srv(io, &session);
  if (pid == 0) {
    *is_child_process = true;
    goto exit;
  }
  if (pid < 0) {
    goto exit;
  }
  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Tunnel cipher: %s\n",
               tunnel_cipher_display_name(session.encrypt, session.tunnel_cipher));

  cJSON *session_id = cJSON_GetObjectItem(payload, "sessionId");
  if (client_signing_key != NULL) {
    client_sessions_track(cJSON_GetStringValue(session_id), client_signing_key, pid);
  }
  cJSON *response = success_payload(session_id, c2d.key_encrypted, c2d.iv_encrypted, d2c.key_encrypted,
                                    d2c.iv_encrypted, session.tunnel_cipher);
  if (send_success_payload(response, io->atclient, io->params, io->signing_key, io->requesting_atsign) != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR,
                 "Failed to send success message to the requesting atsign: %s\n", io->requesting_atsign);
  }

exit:
  session_key_free(&c2d);
  session_key_free(&d2c);
  cJSON_free(session.rvd_auth_string);
  free(escr_signing_key_uri);
}
