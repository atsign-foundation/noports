#include "srv/srv.h"
#include "srv/escr.h"
#include "srv/params.h"
#include "srv/side.h"
#include <atchops/base64.h>
#include <atlogger/atlogger.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/platform_util.h>
#include <poll.h>
#include <pthread.h>
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define TAG "srv - run"

// How often the multi-mode control channel wakes up from recv to check the
// connection timeout
#define SRV_CONTROL_POLL_MS 1000

// Cap on a single buffered control-channel line. Legitimate connect: lines
// are ~200 bytes; anything larger without a newline is discarded.
#define SRV_CONTROL_LINE_CAP 8192

static void *run_socket_to_socket(void *args);

int srv_send_all(mbedtls_net_context *sock, const unsigned char *buf, size_t len) {
  size_t sent = 0;
  while (sent < len) {
    int res = mbedtls_net_send(sock, buf + sent, len - sent);
    if (res == MBEDTLS_ERR_SSL_WANT_WRITE) {
      continue;
    }
    if (res <= 0) {
      return res != 0 ? res : -1;
    }
    sent += (size_t)res;
  }
  return 0;
}

// Connection timeout state for multi mode: the srv exits once there have been
// no active socket-to-socket sessions for params->timeout seconds (matching
// the SocketConnector timeout semantics of the Dart srv). One process runs at
// most one run_srv_daemon_side_multi, so process-wide state is safe here.
static pthread_mutex_t session_mutex = PTHREAD_MUTEX_INITIALIZER;
static int active_sessions = 0;
static time_t idle_since = 0;

// Upper bound on concurrent socket-to-socket sessions per srv process. The
// relay control channel is attacker-reachable and each connect: line spawns a
// thread + two sockets, so without a cap a malicious relay can exhaust
// threads/fds. 128 is well above any legitimate fan-out for one daemon.
#ifndef SRV_MAX_SESSIONS
#define SRV_MAX_SESSIONS 128
#endif

static void session_started(void) {
  pthread_mutex_lock(&session_mutex);
  active_sessions++;
  pthread_mutex_unlock(&session_mutex);
}

static void session_ended(void) {
  pthread_mutex_lock(&session_mutex);
  if (--active_sessions == 0) {
    idle_since = time(NULL);
  }
  pthread_mutex_unlock(&session_mutex);
}

static bool connection_timeout_expired(int timeout_seconds) {
  pthread_mutex_lock(&session_mutex);
  bool expired = active_sessions == 0 && difftime(time(NULL), idle_since) >= timeout_seconds;
  pthread_mutex_unlock(&session_mutex);
  return expired;
}

static int process_multiple_requests(char *original, char **requests[], size_t *num_out_requests);

static int parse_control_message(char *original, char **message_type, char **new_session_aes_key_c2d_string,
                                 char **new_session_aes_iv_c2d_string, char **new_session_aes_key_d2c_string,
                                 char **new_session_aes_iv_d2c_string);

static bool accept_record_connect(enum tunnel_cipher cipher, char *line, srv_tunnel_keys_t *keys);

static void refuse_connect(const char *reason);

static char *trim_control_line(char *line);

// Starts a connection's record state: the daemon seals what it sends under
// the daemon-to-client secret and opens what it receives under the
// client-to-daemon secret
static int record_connection_init(srv_record_connection_t *conn, const srv_tunnel_keys_t *keys) {
  int res = tunnel_record_sealer_init(&conn->sealer, keys->cipher, keys->secret_d2c, keys->iv_d2c);
  if (res != 0) {
    return res;
  }
  res = tunnel_record_opener_init(&conn->opener, keys->cipher, keys->secret_c2d, keys->iv_c2d, conn->frame,
                                  sizeof(conn->frame));
  if (res != 0) {
    tunnel_record_sealer_free(&conn->sealer);
    return res;
  }
  pthread_mutex_init(&conn->activity_mutex, NULL);
  srv_record_activity(conn);
  return 0;
}

static void record_connection_free(srv_record_connection_t *conn) {
  tunnel_record_sealer_free(&conn->sealer);
  tunnel_record_opener_free(&conn->opener);
  pthread_mutex_destroy(&conn->activity_mutex);
}

// Once one direction of a record connection has ended, waits for the
// other side thread to report on pipe_fd, for as long as something is relayed
// within timeout_ms; returns whether it reported
static bool other_side_ends(int pipe_fd, srv_record_connection_t *records, int timeout_ms) {
  srv_record_activity(records);
  for (;;) {
    long remaining = timeout_ms - srv_record_idle_ms(records);
    if (remaining <= 0) {
      atlogger_log(TAG, INFO, "Tunnel connection closed: nothing relayed for %d ms after one direction ended\n",
                   timeout_ms);
      return false;
    }
    struct pollfd reported = {.fd = pipe_fd, .events = POLLIN};
    int ready = poll(&reported, 1, (int)remaining);
    if (ready > 0) {
      return true;
    }
    if (ready < 0 && errno != EINTR) {
      return false;
    }
  }
}

// Logs a record connection, both of whose side threads have been joined, as
// cut short when either saw the relay socket end before the client's end
// record verified
static void log_if_cut_short(const side_t sides[2], const struct tunnel_record_opener *opener) {
  const side_t *relay_ended = sides[1].end == SRV_SIDE_RELAY_ENDED   ? &sides[1]
                              : sides[0].end == SRV_SIDE_RELAY_ENDED ? &sides[0]
                                                                     : NULL;
  if (relay_ended != NULL && !tunnel_record_opener_ended(opener)) {
    atlogger_log(TAG, WARN, "Tunnel connection was cut short: the relay socket ended (%d) before its end record\n",
                 relay_ended->relay_result);
  }
}

// Tells sshnpd that srv has reached the relay: on stderr, and once on
// params->ready_fd when it is set
static void report_started(const srv_params_t *params) {
  static bool reported = false;
  fprintf(stderr, "%s\n", SRV_COMPLETION_STRING);
  fflush(stderr);
  if (params->ready_fd >= 0 && !reported) {
    static const char line[] = SRV_COMPLETION_STRING "\n";
    ssize_t ignored = write(params->ready_fd, line, sizeof(line) - 1);
    (void)ignored;
    close(params->ready_fd);
  }
  reported = true;
}

int run_srv(srv_params_t *params) {
  int res = 0;
  if (params->bind_local_port == 0) {
    // daemon side
    if (params->multi == 0) {
      res = run_srv_daemon_side_single(params);
    } else {
      res = run_srv_daemon_side_multi(params);
    }
  } else {
    atlogger_log("srv - bind", ATLOGGER_LOGGING_LEVEL_ERROR, "--local-bind-port is disabled\n");
    exit(1);

    // atlogger_log(TAG, INFO, "Starting server to socket srv\n");
    // res = server_to_socket(params, params->rvd_auth_string, &encrypter, &decrypter);

    // client side
    if (params->multi == 0) {
      // res = run_srv_client_side_single(params);
      res = 1;
    } else {
      // todo: check aes key and iv strings != null
      res = 1;
      // res = run_srv_client_side_multi(params);
    }
  }
  srv_tunnel_keys_free(&params->tunnel_keys);
  return res;
}

int run_srv_daemon_side_single(srv_params_t *params) {

  chunked_transformer_t encrypter;
  chunked_transformer_t decrypter;

  int res;

  if (params->tunnel_cipher != TUNNEL_CIPHER_UNKNOWN) {
    atlogger_log(TAG, INFO, "Starting socket to socket srv\n");
    return socket_to_socket(params, params->rvd_auth_string, NULL, NULL, &params->tunnel_keys, false);
  }

  if (params->rv_e2ee == 1) {
    res = create_encrypter_and_decrypter(params->session_aes_key_c2d_string, params->session_aes_iv_c2d_string,
                                         params->session_aes_key_d2c_string, params->session_aes_iv_d2c_string,
                                         &encrypter, &decrypter);
    if (res != 0) {
      atlogger_log(TAG, ERROR, "run_srv_daemon_side_single: Error creating new encrypter and decrypter: %d\n", res);
      return res;
    }
  }

  atlogger_log(TAG, INFO, "Starting socket to socket srv\n");
  res = socket_to_socket(params, params->rvd_auth_string, &encrypter, &decrypter, NULL, false);

  if (params->rv_e2ee == 1) {
    mbedtls_aes_free(&encrypter.aes_ctr.ctx);
    mbedtls_aes_free(&decrypter.aes_ctr.ctx);
  }

  return res;
}

// Frees the session-wide crypto of the multi-mode control channel
static void free_control_crypto(bool aes_ctr, chunked_transformer_t *encrypter, chunked_transformer_t *decrypter,
                                srv_record_connection_t *records) {
  if (aes_ctr) {
    mbedtls_aes_free(&encrypter->aes_ctr.ctx);
    mbedtls_aes_free(&decrypter->aes_ctr.ctx);
  }
  if (records != NULL) {
    record_connection_free(records);
  }
}

// Appends n decrypted control bytes to the line buffer, first discarding what
// it holds when the line would pass SRV_CONTROL_LINE_CAP; returns false when
// the n bytes alone pass the cap and were discarded too
static bool append_control_bytes(char *line_buf, size_t *line_len, const unsigned char *bytes, size_t n) {
  if (*line_len + n > SRV_CONTROL_LINE_CAP) {
    atlogger_log(TAG, WARN, "Control channel line exceeded %d bytes without a newline - discarding buffered data\n",
                 SRV_CONTROL_LINE_CAP);
    *line_len = 0;
    if (n > SRV_CONTROL_LINE_CAP) {
      return false;
    }
  }
  memcpy(line_buf + *line_len, bytes, n);
  *line_len += n;
  return true;
}

// Opens the control channel records in the len bytes at in, appending each
// verified record's bytes to the line buffer; returns 0, or the
// tunnel_record_result of the record that failed
static int open_control_records(struct tunnel_record_opener *opener, const unsigned char *in, size_t len,
                                char *line_buf, size_t *line_len) {
  size_t used = 0;
  while (used < len) {
    size_t consumed = 0;
    const unsigned char *plaintext = NULL;
    size_t plaintext_len = 0;
    int opened = tunnel_record_open(opener, in + used, len - used, &consumed, &plaintext, &plaintext_len);
    used += consumed;
    if (opened == TUNNEL_RECORD_NEED_MORE) {
      return 0;
    }
    if (opened != TUNNEL_RECORD_OK) {
      return opened;
    }
    append_control_bytes(line_buf, line_len, plaintext, plaintext_len);
  }
  return 0;
}

// Starts the thread that bridges one new connection, which owns encrypter,
// decrypter and records from here on; returns false when no thread could be
// started, setting *res to pthread_create's error when that is why
static bool start_connection(srv_params_t *params, chunked_transformer_t *encrypter, chunked_transformer_t *decrypter,
                             srv_tunnel_keys_t *records, int *res) {
  atlogger_log(TAG, INFO, "Starting socket to socket srv\n");

  pthread_t sts_thread;
  socket_to_socket_params_t *sts_thread_params = malloc(sizeof(socket_to_socket_params_t));
  if (sts_thread_params == NULL) {
    atlogger_log(TAG, ERROR, "Failed to allocate memory for thread parameters\n");
    free(encrypter);
    free(decrypter);
    if (records != NULL) {
      srv_tunnel_keys_free(records);
      free(records);
    }
    return false;
  }

  sts_thread_params->params = params;
  sts_thread_params->auth_string = params->rvd_auth_string;
  sts_thread_params->encrypter = encrypter;
  sts_thread_params->decrypter = decrypter;
  sts_thread_params->records = records;
  sts_thread_params->is_srv_ready = true;

  // Count the session before the thread exists so the timeout check
  // can't fire in the gap between accepting the request and the
  // session becoming active
  session_started();

  *res = pthread_create(&sts_thread, NULL, run_socket_to_socket, (void *)sts_thread_params);
  if (*res != 0) {
    atlogger_log(TAG, ERROR, "Failed to create thread: %d\n", *res);
    session_ended();
    free(encrypter);
    free(decrypter);
    if (records != NULL) {
      srv_tunnel_keys_free(records);
      free(records);
    }
    free(sts_thread_params);
    return false;
  }

  pthread_detach(sts_thread);
  return true;
}

// Reject before allocating anything if we are at the session cap. Only
// the control loop increments active_sessions, so reading it here and
// calling session_started() later is not a TOCTOU (the count can only
// fall in between, as worker threads finish).
static bool at_session_capacity(void) {
  pthread_mutex_lock(&session_mutex);
  bool at_capacity = active_sessions >= SRV_MAX_SESSIONS;
  pthread_mutex_unlock(&session_mutex);
  if (at_capacity) {
    atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_WARN, "Session cap (%d) reached - rejecting connect request\n",
                 SRV_MAX_SESSIONS);
  }
  return at_capacity;
}

// Ends the daemon-to-client direction of a record control channel
static void send_control_end_record(side_t *control_side, srv_record_connection_t *control_records) {
  unsigned char end_record[TUNNEL_RECORD_OVERHEAD];
  int len = tunnel_record_finish(&control_records->sealer, end_record, sizeof(end_record));
  if (len < 0 || srv_send_all(&control_side->socket, end_record, (size_t)len) != 0) {
    atlogger_log(TAG, WARN, "Failed to send the control channel's end record\n");
  }
}

int run_srv_daemon_side_multi(srv_params_t *params) {

  chunked_transformer_t encrypter;
  chunked_transformer_t decrypter;
  // A session with a negotiated cipher carries its control channel in records too
  srv_record_connection_t control_records;
  bool records = params->tunnel_cipher != TUNNEL_CIPHER_UNKNOWN;
  bool aes_ctr = params->rv_e2ee == 1 && !records;
  srv_record_connection_t *control_records_used = records ? &control_records : NULL;

  char **requests = NULL;
  int res = 0;

  if (records) {
    res = record_connection_init(&control_records, &params->tunnel_keys);
    if (res != 0) {
      atlogger_log(TAG, ERROR, "run_srv_daemon_side_multi: Error starting the control channel's records: %d\n", res);
      return res;
    }
  } else if (aes_ctr) {
    res = create_encrypter_and_decrypter(params->session_aes_key_c2d_string, params->session_aes_iv_c2d_string,
                                         params->session_aes_key_d2c_string, params->session_aes_iv_d2c_string,
                                         &encrypter, &decrypter);
    if (res != 0) {
      atlogger_log(TAG, ERROR, "run_srv_daemon_side_multi: Error creating new encrypter and decrypter: %d\n", res);
      return res;
    }
  }

  // Open a control channel of type B (non local host and port)
  // This socket will decrypt the messages comming from the other side
  // which provide the information to create new sockets
  side_t control_side;
  side_hints_t hints_control = {1, 0, params->host, params->port, NULL, NULL};
  if (aes_ctr) {
    hints_control.transformer = &decrypter;
  }

  atlogger_log(TAG, INFO, "Initializing connection for control side\n");
  res = srv_side_init(&hints_control, &control_side);
  if (res != 0) {
    atlogger_log(TAG, ERROR, "Failed to initialize connection for control side\n");
    free_control_crypto(aes_ctr, &encrypter, &decrypter, control_records_used);
    return res;
  }

  // Authenticate the control channel to the relay
  if (params->escr_auth) {
    atlogger_log(TAG, INFO, "Authenticating control channel to relay (escr)\n");
    res = srv_escr_authenticate(&control_side.socket, params);
    if (res != 0) {
      atlogger_log(TAG, ERROR, "Failed to authenticate control channel to relay\n");
      mbedtls_net_close(&control_side.socket);
      free_control_crypto(aes_ctr, &encrypter, &decrypter, control_records_used);
      return res;
    }
  } else if (params->rv_auth == 1) {
    atlogger_log(TAG, DEBUG, "Sending auth string\n");
    size_t len = strlen(params->rvd_auth_string);

    if (srv_send_all(&control_side.socket, (unsigned char *)params->rvd_auth_string, len) != 0 ||
        srv_send_all(&control_side.socket, (unsigned char *)"\n", 1) != 0) {
      atlogger_log(TAG, ERROR, "Failed to send auth string\n");
      mbedtls_net_close(&control_side.socket);
      free_control_crypto(aes_ctr, &encrypter, &decrypter, control_records_used);
      return -1;
    }
  }

  atlogger_log(TAG, INFO, "Starting recv loop\n");

  report_started(params);

  unsigned char *buffer = malloc(4096 * sizeof(unsigned char));
  // Control messages are newline-terminated lines, but TCP does not preserve
  // message boundaries: a connect: line can arrive split across recvs, and
  // several lines can arrive in one. Accumulate decrypted bytes in line_buf
  // and only parse complete (newline-terminated) lines, staged into work.
  char *line_buf = malloc(SRV_CONTROL_LINE_CAP);
  char *work = malloc(SRV_CONTROL_LINE_CAP + 1);
  size_t line_len = 0;
  if (buffer == NULL || line_buf == NULL || work == NULL) {
    free(buffer);
    free(line_buf);
    free(work);
    mbedtls_net_close(&control_side.socket);
    free_control_crypto(aes_ctr, &encrypter, &decrypter, control_records_used);
    return -1;
  }
  memset(buffer, 0, 4096 * sizeof(unsigned char));

  int timeout_seconds = params->timeout > 0 ? params->timeout : SRV_DEFAULT_TIMEOUT_SECONDS;
  pthread_mutex_lock(&session_mutex);
  idle_since = time(NULL);
  pthread_mutex_unlock(&session_mutex);

  size_t len;
  for (;;) {
    if (connection_timeout_expired(timeout_seconds)) {
      atlogger_log(TAG, INFO, "No connections for %d seconds - closing srv\n", timeout_seconds);
      if (records) {
        send_control_end_record(&control_side, &control_records);
      }
      res = 0;
      goto exit;
    }

    // Leave room for a NUL terminator: the relay bytes are attacker-controlled
    // and buffer is consumed with strtok_r/"%s", which read until a NUL.
    res = mbedtls_net_recv_timeout(&control_side.socket, buffer, 4095, SRV_CONTROL_POLL_MS);
    if (res == MBEDTLS_ERR_SSL_TIMEOUT) {
      continue;
    }
    if (res <= 0) {
      if (res < 0) {
        atlogger_log("srv - control (side b)", ERROR, "Error reading data from control socket: %d\n", res);
      }
      if (records) {
        atlogger_log(TAG, WARN,
                     "Tunnel control channel was cut short: the relay socket ended (%d) before its end record\n", res);
        res = res < 0 ? res : -1;
      }
      goto exit;
    }
    len = res;
    buffer[len] = '\0';

    if (records) {
      int opened = open_control_records(&control_records.opener, buffer, len, line_buf, &line_len);
      if (opened != 0) {
        srv_log_record_failure(TAG, "control channel", opened);
        res = opened;
        goto exit;
      }
      if (tunnel_record_opener_ended(&control_records.opener)) {
        atlogger_log(TAG, INFO, "Tunnel control channel ended with its end record - closing srv\n");
        res = 0;
        goto exit;
      }
    } else {
      if (control_side.transformer != NULL) {
        unsigned char *output = malloc(4096 * sizeof(unsigned char));
        if (output == NULL) {
          goto exit;
        }
        memset(output, 0, 4096 * sizeof(unsigned char));
        res = (int)control_side.transformer->transform(control_side.transformer, len, buffer, output);
        if (res != 0) {
          mbedtls_platform_zeroize(output, 4096);
          free(output);
          goto exit;
        }
        free(buffer);
        buffer = output;
        buffer[len] = '\0';
      }

      // Append the decrypted chunk to the line accumulator
      if (!append_control_bytes(line_buf, &line_len, buffer, len)) {
        memset(buffer, 0, 4096);
        continue;
      }
    }

    // Only parse up to the last complete (newline-terminated) line; keep any
    // trailing partial line buffered for the next recv
    size_t complete_len = 0;
    for (size_t j = line_len; j > 0; j--) {
      if (line_buf[j - 1] == '\n') {
        complete_len = j;
        break;
      }
    }
    if (complete_len == 0) {
      memset(buffer, 0, 4096);
      continue;
    }
    memcpy(work, line_buf, complete_len);
    work[complete_len] = '\0';
    memmove(line_buf, line_buf + complete_len, line_len - complete_len);
    line_len -= complete_len;
    mbedtls_platform_zeroize(line_buf + line_len, complete_len);

    // Never log the buffer content: connect: lines carry live session AES
    // keys and IVs
    atlogger_log(TAG, DEBUG, "received %zu bytes of control requests\n", complete_len);

    // First, check if the buffer contains just one or more requests
    size_t nrequests = 0;
    res = process_multiple_requests(work, &requests, &nrequests);
    if (res != 0) {
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_DEBUG, "Failed to find any request in the control buffer\n");
      goto exit;
    }

    for (size_t i = 0; i < nrequests; i++) {
      if (records) {
        srv_tunnel_keys_t connect_keys;
        if (!accept_record_connect(params->tunnel_cipher, requests[i], &connect_keys)) {
          continue;
        }
        if (at_session_capacity()) {
          srv_tunnel_keys_free(&connect_keys);
          continue;
        }
        srv_tunnel_keys_t *new_socket_records = malloc(sizeof(srv_tunnel_keys_t));
        if (new_socket_records == NULL) {
          atlogger_log(TAG, ERROR, "Failed to allocate memory for the new connection's keys\n");
          srv_tunnel_keys_free(&connect_keys);
          goto exit;
        }
        *new_socket_records = connect_keys;
        srv_tunnel_keys_free(&connect_keys);
        if (!start_connection(params, NULL, NULL, new_socket_records, &res)) {
          goto exit;
        }
        continue;
      }

      char *messagetype = NULL, *new_session_aes_key_c2d_string = NULL, *new_session_aes_iv_c2d_string = NULL,
           *new_session_aes_key_d2c_string = NULL, *new_session_aes_iv_d2c_string = NULL;

      // Now process each of those requests
      res = parse_control_message(requests[i], &messagetype, &new_session_aes_key_c2d_string, &new_session_aes_iv_c2d_string,
                                  &new_session_aes_key_d2c_string, &new_session_aes_iv_d2c_string);
      if (res != 0) {
        // A malformed request must not take down the whole srv (and every
        // active session with it) - skip it and keep serving the channel
        atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_DEBUG, "Failed to find request type, aes key and/or iv in request %zu\n",
                     i);
        continue;
      }
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_DEBUG, "\tRECV: %s (%s)\n", messagetype,
                   new_session_aes_key_d2c_string != NULL ? "twinned keys" : "single key");

      if (strcmp(messagetype, "connect") == 0) {
        if (at_session_capacity()) {
          continue;
        }

        chunked_transformer_t *new_socket_encrypter = NULL;
        chunked_transformer_t *new_socket_decrypter = NULL;
        atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_DEBUG,
                     "run_srv_daemon_side_multi\n control channel received %s request - \n creating new socketToSocket "
                     "connection\n",
                     messagetype);

        bool no_encrypt =
            strcmp(new_session_aes_key_c2d_string, "no") == 0 && strcmp(new_session_aes_iv_c2d_string, "encrypt") == 0;
        if (no_encrypt) {
          atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                       "Socket connector requested no encryption!\n\tOnly disable encryption if you know what you "
                       "are doing!\n");
        }

        if (!no_encrypt) {
          new_socket_encrypter = malloc(sizeof(chunked_transformer_t));
          new_socket_decrypter = malloc(sizeof(chunked_transformer_t));
          if (new_socket_encrypter == NULL || new_socket_decrypter == NULL) {
            atlogger_log(TAG, ERROR, "Failed to allocate memory for new enc/dec\n");
            free(new_socket_encrypter);
            free(new_socket_decrypter);
            goto exit;
          }

          res = create_encrypter_and_decrypter(new_session_aes_key_c2d_string, new_session_aes_iv_c2d_string,
                                               new_session_aes_key_d2c_string, new_session_aes_iv_d2c_string,
                                               new_socket_encrypter, new_socket_decrypter);
          if (res != 0) {
            // A bad connect message must not take down the whole srv - skip
            // this request and keep serving the control channel
            atlogger_log(TAG, ERROR, "Failed to create enc/dec for connect request: %d - skipping request\n", res);
            free(new_socket_encrypter);
            free(new_socket_decrypter);
            continue;
          }
        }
        if (!start_connection(params, new_socket_encrypter, new_socket_decrypter, NULL, &res)) {
          goto exit;
        }

      } else {
        atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_DEBUG, "Unknown request to control channel: %s\n", requests[i]);
      }
    }
    // Clean buffer for next iteration and free previous requests
    memset(buffer, 0, 4096);
    mbedtls_platform_zeroize(work, complete_len);
    free(requests);
    requests = NULL;
  }

exit:
  mbedtls_platform_zeroize(buffer, 4096);
  free(buffer);
  mbedtls_platform_zeroize(line_buf, SRV_CONTROL_LINE_CAP);
  free(line_buf);
  mbedtls_platform_zeroize(work, SRV_CONTROL_LINE_CAP + 1);
  free(work);
  if (requests)
    free(requests);
  mbedtls_net_close(&control_side.socket);
  free_control_crypto(aes_ctr, &encrypter, &decrypter, control_records_used);
  return res;
}

int socket_to_socket(const srv_params_t *params, const char *auth_string, chunked_transformer_t *encrypter,
                     chunked_transformer_t *decrypter, const srv_tunnel_keys_t *records, bool is_srv_ready) {
  srv_record_connection_t record_state;
  srv_record_connection_t *record_connection = NULL;
  if (records != NULL) {
    int res = record_connection_init(&record_state, records);
    if (res != 0) {
      atlogger_log(TAG, ERROR, "Failed to start the connection's tunnel records: %d\n", res);
      return res;
    }
    record_connection = &record_state;
  }

  side_t sides[2];
  side_hints_t hints_a = {1, 0, params->local_host, params->local_port, NULL, record_connection};
  side_hints_t hints_b = {0, 0, params->host, params->port, NULL, record_connection};

  // encrypter/decrypter may be NULL even when rv_e2ee is set: a multi-mode
  // client can request an unencrypted socket with 'connect:no:encrypt'
  bool transform = params->rv_e2ee && encrypter != NULL && decrypter != NULL;
  if (transform) {
    hints_a.transformer = encrypter;
    hints_b.transformer = decrypter;
  }
  atlogger_log(TAG, INFO, "Initializing connection for side a\n");
  int res = srv_side_init(&hints_a, &sides[0]);
  if (res != 0) {
    atlogger_log(TAG, ERROR, "Failed to initialize connection for side a\n");
    if (record_connection != NULL) {
      record_connection_free(record_connection);
    }
    return res;
  }

  atlogger_log(TAG, INFO, "Initializing connection for side b\n");
  res = srv_side_init(&hints_b, &sides[1]);
  if (res != 0) {
    atlogger_log(TAG, ERROR, "Failed to initialize connection for side b\n");
    // side a is already connected (to sshd) and sides is stack-local, so the
    // caller cannot free it - in a long-lived multi-mode srv, returning
    // without closing it leaks one fd + one half-open sshd connection per
    // failed connect request
    srv_side_free(&sides[0]);
    if (transform) {
      mbedtls_aes_free(&encrypter->aes_ctr.ctx);
      mbedtls_aes_free(&decrypter->aes_ctr.ctx);
    }
    if (record_connection != NULL) {
      record_connection_free(record_connection);
    }
    return res;
  }

  int fds[2], tidx;
  int exit_res = 0;
  pthread_t threads[2], tid;
  bool cancel_first = false;
  if (pipe(fds) != 0) {
    atlogger_log(TAG, ERROR, "Failed to create pipe\n");
    srv_side_free(&sides[0]);
    srv_side_free(&sides[1]);
    if (transform) {
      mbedtls_aes_free(&encrypter->aes_ctr.ctx);
      mbedtls_aes_free(&decrypter->aes_ctr.ctx);
    }
    if (record_connection != NULL) {
      record_connection_free(record_connection);
    }
    return -1;
  }

  srv_link_sides(&sides[0], &sides[1], fds);
  sides[0].end = SRV_SIDE_STOPPED;
  sides[1].end = SRV_SIDE_STOPPED;

  atlogger_log(TAG, INFO, "Starting threads\n");
  // Authenticate side b (the relay side) - every socket to the relay
  // authenticates individually
  if (params->escr_auth) {
    atlogger_log(TAG, INFO, "Authenticating session socket to relay (escr)\n");
    res = srv_escr_authenticate(&sides[1].socket, params);
    if (res != 0) {
      atlogger_log(TAG, ERROR, "Failed to authenticate session socket to relay\n");
      exit_res = res;
      goto exit;
    }
  } else if (params->rv_auth == 1) {
    atlogger_log(TAG, INFO, "Sending auth string\n");
    int len = strlen(auth_string);

    int slen = mbedtls_net_send(&sides[1].socket, (unsigned char *)auth_string, len);
    slen += mbedtls_net_send(&sides[1].socket, (unsigned char *)"\n", 1);
    if (slen != len + 1) {
      atlogger_log(TAG, ERROR, "Failed to send auth string\n");
      exit_res = -1;
      goto exit;
    }
  }

  res = pthread_create(&threads[0], NULL, srv_side_handle, &sides[0]);
  if (res != 0) {
    atlogger_log(TAG, ERROR, "Failed to create thread: 0\n");
    exit_res = res;
    goto exit;
  }

  res = pthread_create(&threads[1], NULL, srv_side_handle, &sides[1]);
  if (res != 0) {
    atlogger_log(TAG, ERROR, "Failed to create thread: 1\n");
    cancel_first = true;
    exit_res = res;
    goto cancel;
  }

  if (!is_srv_ready) {
    report_started(params);
  }

  // Wait for all threads to finish and join them back to the main thread
  // NB: retval must be a void * (not an int): pthread_join writes a full
  // pointer through it. With an int here the extra bytes clobbered the
  // adjacent `tid` local, which made the pthread_equal check below pick the
  // just-joined thread as the one to cancel - on musl a joined thread's
  // descriptor is unmapped with its stack, so that pthread_cancel segfaulted
  // (issue #2891).
  void *retval = NULL;

  // Wait for any pthread to exit
  ssize_t nread = read(fds[0], &tid, sizeof(pthread_t));
  if (nread != sizeof(pthread_t)) {
    // We can't know which side exited - cancel and reap both threads rather
    // than joining an uninitialized thread id
    atlogger_log(TAG, ERROR, "Failed to read exited thread id from pipe\n");
    pthread_cancel(threads[0]);
    pthread_cancel(threads[1]);
    pthread_join(threads[0], NULL);
    pthread_join(threads[1], NULL);
    exit_res = -1;
    goto exit;
  }

  atlogger_log(TAG, DEBUG, "Joining exited thread\n");

  // When a thread exits, join it.
  res = pthread_join(tid, &retval);

cancel:
  // Then figure out which thread didn't close
  if (!cancel_first && pthread_equal(threads[0], tid) > 0) {
    // If threads[0] exited normally then we will cancel threads[1]
    // In all other cases, cancel threads[0] (could be because threads[1] exited or errored)
    tidx = 1;
  } else {
    tidx = 0;
  }

  // A record connection whose first direction ended normally goes on
  // in the other direction until that ends too, or nothing is relayed for the
  // half-close timeout
  if (sides[1 - tidx].end == SRV_SIDE_ENDED &&
      other_side_ends(fds[0], record_connection, params->half_close_timeout_ms)) {
    pthread_join(threads[tidx], NULL);
    goto exit;
  }

  // Then cancel the other thread
  atlogger_log(TAG, DEBUG, "Cancelling remaining open thread: %d\n", tidx);
  if (pthread_cancel(threads[tidx]) != 0) {
    atlogger_log(TAG, WARN, "Failed to cancel thread: %d\n", tidx);
  } else {
    atlogger_log(TAG, DEBUG, "Canceled thread: %d\n", tidx);
  }

  // Reap the canceled thread so it is safe to close its socket below
  pthread_join(threads[tidx], NULL);

exit:
  close(fds[0]);
  close(fds[1]);
  if (record_connection != NULL) {
    log_if_cut_short(sides, &record_connection->opener);
  }

  // Both sockets are closed here and only here, after both relay threads have
  // been joined: a thread closing its own socket while the peer thread could
  // still write to it would allow the fd number to be reused by another
  // session mid-write. Safe to call on both sides: mbedtls_net_free is a
  // no-op once fd == -1.
  srv_side_free(&sides[0]);
  srv_side_free(&sides[1]);

  if (transform) {
    mbedtls_aes_free(&encrypter->aes_ctr.ctx);
    mbedtls_aes_free(&decrypter->aes_ctr.ctx);
  }
  if (record_connection != NULL) {
    record_connection_free(record_connection);
  }

  if (exit_res != 0) {
    return exit_res;
  }

  return 0;
}

int server_to_socket(const srv_params_t *params, const char *auth_string, chunked_transformer_t *encrypter,
                     chunked_transformer_t *decrypter) {
  (void)params;
  (void)auth_string;
  (void)encrypter;
  (void)decrypter;
  return 1;
}

int create_transformer(const char *aes_key_base64, const char *aes_iv_base64, chunked_transformer_t *transformer) {
  int res = 0;

  // Temporary buffer for decoding the key
  unsigned char aes_key[AES_256_KEY_BYTES];
  size_t aes_key_len;

  // Decode the key
  res = atchops_base64_decode(aes_key_base64, strlen(aes_key_base64), aes_key, AES_256_KEY_BYTES, &aes_key_len);
  if (res != 0 || aes_key_len != AES_256_KEY_BYTES) {
    atlogger_log(TAG, ERROR, "Error decoding session aes key\n");
    mbedtls_platform_zeroize(aes_key, sizeof(aes_key));
    return res != 0 ? res : 1;
  }

  mbedtls_aes_init(&transformer->aes_ctr.ctx); // FREE
  // NB: AES-CTR uses the encryption key schedule for both directions
  res = mbedtls_aes_setkey_enc(&transformer->aes_ctr.ctx, aes_key, AES_256_KEY_BITS);
  // The key now lives in the AES key schedule; scrub the stack copy
  mbedtls_platform_zeroize(aes_key, sizeof(aes_key));
  if (res != 0) {
    atlogger_log(TAG, ERROR, "Error setting session aes key\n");
    mbedtls_aes_free(&transformer->aes_ctr.ctx);
    return res;
  }

  // Decode the iv
  size_t iv_len;
  res = atchops_base64_decode(aes_iv_base64, strlen(aes_iv_base64), transformer->aes_ctr.nonce_counter, AES_BLOCK_LEN,
                              &iv_len);
  if (res != 0 || iv_len != AES_BLOCK_LEN) {
    atlogger_log(TAG, ERROR, "Error decoding session aes iv\n");
    mbedtls_aes_free(&transformer->aes_ctr.ctx);
    return res != 0 ? res : 1;
  }

  memset(transformer->aes_ctr.stream_block, 0, AES_BLOCK_LEN);
  transformer->aes_ctr.nc_off = 0;
  transformer->transform = aes_ctr_crypt_stream;

  return 0;
}

int create_encrypter_and_decrypter(const char *aes_key_c2d_base64, const char *aes_iv_c2d_base64,
                                   const char *aes_key_d2c_base64, const char *aes_iv_d2c_base64,
                                   chunked_transformer_t *encrypter, chunked_transformer_t *decrypter) {
  int res = 0;
  bool twin_keys = aes_key_d2c_base64 != NULL && aes_iv_d2c_base64 != NULL;
  atlogger_log(TAG, INFO, "Configuring encrypter/decrypter for srv (%s)\n",
               twin_keys ? "twinned keys" : "single key");

  // The decrypter always uses the C2D key - it decrypts what the client encrypted
  res = create_transformer(aes_key_c2d_base64, aes_iv_c2d_base64, decrypter);
  if (res != 0) {
    return res;
  }

  // The encrypter uses the D2C key when twinned, otherwise the same C2D key
  if (twin_keys) {
    res = create_transformer(aes_key_d2c_base64, aes_iv_d2c_base64, encrypter);
  } else {
    res = create_transformer(aes_key_c2d_base64, aes_iv_c2d_base64, encrypter);
  }
  if (res != 0) {
    mbedtls_aes_free(&decrypter->aes_ctr.ctx);
    return res;
  }

  return 0;
}

int aes_ctr_crypt_stream(const chunked_transformer_t *self, size_t len, const unsigned char *input,
                         unsigned char *output) {
  // Access the state from the self pointer
  aes_ctr_transformer_state_t *state = (aes_ctr_transformer_state_t *)&self->aes_ctr;

  // **crypt the buffer to the chunk
  int res =
      mbedtls_aes_crypt_ctr(&state->ctx, len, &state->nc_off, state->nonce_counter, state->stream_block, input, output);

  if (res != 0) {
    atlogger_log(TAG, ERROR, "Failed to crypt chunk\n");
    return res;
  }

  return 0;
}

static int process_multiple_requests(char *original, char **requests[], size_t *num_out_requests) {
  int ret = -1;

  char *temp = NULL;
  char *saveptr = original;
  char **temp_requests = NULL;
  size_t temp_count = 0;

  while ((temp = strtok_r(saveptr, "\n", &saveptr))) {
    // realloc memory to save a new pointer
    char **grown = realloc(temp_requests, (temp_count + 1) * sizeof(char *));
    if (!grown) {
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "process_multiple_requests: Failed to allocate memory\n");
      free(temp_requests);
      goto exit;
    }
    temp_requests = grown;

    temp_requests[temp_count] = temp;
    temp_count++;
  }

  *requests = temp_requests;
  *num_out_requests = temp_count;

  ret = 0;
  goto exit;
exit: { return ret; }
}

// Legacy single key: connect:session_aes_key_c2d_string:session_aes_iv_c2d_string
// Twinned keys:      connect:aes_key_c2d:aes_iv_c2d:aes_key_d2c:aes_iv_d2c
// The d2c output strings are set to NULL when the message carries a single key.
static int parse_control_message(char *original, char **message_type, char **new_session_aes_key_c2d_string,
                                 char **new_session_aes_iv_c2d_string, char **new_session_aes_key_d2c_string,
                                 char **new_session_aes_iv_d2c_string) {
  int ret = -1;

  char *temp = NULL;
  char *saveptr = original;

  *new_session_aes_key_d2c_string = NULL;
  *new_session_aes_iv_d2c_string = NULL;

  // if message has any leading or trailing white space or new line characters, remove it
  while ((saveptr)[0] == ' ' || (saveptr)[0] == '\n') {
    saveptr = saveptr + 1;
  }
  size_t slen = strlen(saveptr);
  while (slen > 0 && ((saveptr)[slen - 1] == ' ' || (saveptr)[slen - 1] == '\n')) {
    (saveptr)[--slen] = '\0';
  }
  if (slen == 0) {
    // all-whitespace message; the old strlen - 1 here underflowed to SIZE_MAX
    return ret;
  }

  for (int i = 0; i < 3; i++) {
    temp = strtok_r(saveptr, ":", &saveptr);
    if (temp == NULL) {
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to parse message type\n");
      goto exit;
    }
    if (i == 0)
      *message_type = temp;
    if (i == 1)
      *new_session_aes_key_c2d_string = temp;
    if (i == 2)
      *new_session_aes_iv_c2d_string = temp;
  }

  // Optional twinned d2c key and iv - must be present together
  temp = strtok_r(saveptr, ":", &saveptr);
  if (temp != NULL) {
    *new_session_aes_key_d2c_string = temp;
    temp = strtok_r(saveptr, ":", &saveptr);
    if (temp == NULL) {
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Received a d2c aes key without a d2c iv\n");
      goto exit;
    }
    *new_session_aes_iv_d2c_string = temp;
  }

  ret = 0;
  goto exit;
exit: { return ret; }
}

// Splits line in place at every ':' into at most max fields, empty ones
// included; returns how many there are, or max + 1 when there are more
static size_t split_control_fields(char *line, char *fields[], size_t max) {
  size_t count = 0;
  char *field = line;
  for (;;) {
    if (count == max) {
      return max + 1;
    }
    fields[count++] = field;
    char *colon = strchr(field, ':');
    if (colon == NULL) {
      return count;
    }
    *colon = '\0';
    field = colon + 1;
  }
}

static void refuse_connect(const char *reason) {
  atlogger_log(TAG, WARN, "Refused a connect control message: %s\n", reason);
}

// Strips leading and trailing whitespace from line in place
static char *trim_control_line(char *line) {
  while (isspace((unsigned char)*line)) {
    line++;
  }
  size_t len = strlen(line);
  while (len > 0 && isspace((unsigned char)line[len - 1])) {
    line[--len] = '\0';
  }
  return line;
}

// Whether line is a connect message that a session with a negotiated cipher accepts:
// connect:<secretC2D>:<ivC2D>:<secretD2C>:<ivD2C>, which then sets *keys.
// Logs why it refuses a connect message, naming no value; any other message,
// such as a heartbeat, is passed over with a debug line naming nothing in it.
static bool accept_record_connect(enum tunnel_cipher cipher, char *line, srv_tunnel_keys_t *keys) {
  line = trim_control_line(line);

  char *fields[6];
  size_t count = split_control_fields(line, fields, 6);
  if (strcmp(fields[0], "connect") != 0) {
    atlogger_log(TAG, DEBUG, "Unknown request to control channel\n");
    return false;
  }
  size_t values = count - 1;
  if (values == 2 && strcmp(fields[1], "no") == 0 && strcmp(fields[2], "encrypt") == 0) {
    refuse_connect("it asks for no encryption");
    return false;
  }
  bool any_value = false;
  for (size_t i = 1; i < count && i < 6; i++) {
    if (fields[i][0] != '\0') {
      any_value = true;
    }
  }
  if (!any_value) {
    refuse_connect("it carries no keys");
    return false;
  }
  if (values != 4) {
    refuse_connect("it does not carry exactly four values");
    return false;
  }
  int res = srv_tunnel_keys_decode(cipher, fields[1], fields[2], fields[3], fields[4], keys);
  if (res == SRV_TUNNEL_KEYS_SAME_SECRET) {
    refuse_connect("both directions carry the same secret");
    return false;
  }
  if (res != SRV_TUNNEL_KEYS_OK) {
    refuse_connect("its values are not base64 of 32-byte secrets and 12-byte IVs");
    return false;
  }
  return true;
}

static void *run_socket_to_socket(void *args) {
  socket_to_socket_params_t *sts_thread_params = (socket_to_socket_params_t *)args;
  socket_to_socket(sts_thread_params->params, sts_thread_params->auth_string, sts_thread_params->encrypter,
                   sts_thread_params->decrypter, sts_thread_params->records, sts_thread_params->is_srv_ready);

  free(sts_thread_params->encrypter);
  free(sts_thread_params->decrypter);
  if (sts_thread_params->records != NULL) {
    srv_tunnel_keys_free(sts_thread_params->records);
    free(sts_thread_params->records);
  }
  free(sts_thread_params);

  session_ended();

  return NULL;
}
