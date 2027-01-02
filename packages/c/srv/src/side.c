#include "srv/side.h"
#include "srv/srv.h"
#include <atchops/base64.h>
#include <atlogger/atlogger.h>
#include <mbedtls/net_sockets.h>
#include <netdb.h>
#include <pthread.h>
#include <srv/params.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define TAG "srv - side"
#define TAG_A "srv - side a"
#define TAG_B "srv - side b"

int srv_side_init(const side_hints_t *hints, side_t *side) {
  // Is it a bit redundant to use a separate struct for the predefined values in
  // the side struct? yes... but it is easier to tell what you should set vs let
  // this function set
  memcpy(side, hints, sizeof(side_hints_t));
  mbedtls_net_init(&side->socket);

  // Convert port to string
  char service[MAX_PORT_LEN];
  snprintf(service, MAX_PORT_LEN, "%d", side->port);

  if (side->is_server == 0) {
    atlogger_log(TAG, INFO, "Doing tcp connect to %s:%s\n", side->host, service);
    int res = mbedtls_net_connect(&side->socket, side->host, service, MBEDTLS_NET_PROTO_TCP);
    if (res != 0) {
      mbedtls_net_free(&side->socket);
      if (res == MBEDTLS_ERR_NET_SOCKET_FAILED) {
        atlogger_log(TAG, ERROR, "Failed: tcp connect - socket failed\n");
      } else if (res == MBEDTLS_ERR_NET_UNKNOWN_HOST) {
        atlogger_log(TAG, ERROR, "Failed: tcp connect - unknown host\n");
      } else if (res == MBEDTLS_ERR_NET_CONNECT_FAILED) {
        atlogger_log(TAG, ERROR, "Failed: tcp connect - connect failed\n");
      }
      return res;
    }
  } else {
    atlogger_log(TAG, INFO, "Doing tcp bind\n");
    int res = mbedtls_net_bind(&side->socket, side->host, service, MBEDTLS_NET_PROTO_TCP);
    if (res != 0) {
      mbedtls_net_free(&side->socket);
      atlogger_log(TAG, ERROR, "Failed: tcp bind\n");
      return res;
    }
  }

  return 0;
}

void srv_link_sides(side_t *side_a, side_t *side_b, int fds[2]) {
  side_a->other = side_b;
  side_a->main_pipe[0] = fds[0];
  side_a->main_pipe[1] = fds[1];
  side_b->other = side_a;
  side_b->main_pipe[0] = fds[0];
  side_b->main_pipe[1] = fds[1];
}

void srv_side_free(side_t *side) { mbedtls_net_free(&side->socket); }

void srv_record_activity(srv_record_connection_t *records) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  pthread_mutex_lock(&records->activity_mutex);
  records->last_relayed = now;
  pthread_mutex_unlock(&records->activity_mutex);
}

long srv_record_idle_ms(srv_record_connection_t *records) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  pthread_mutex_lock(&records->activity_mutex);
  struct timespec then = records->last_relayed;
  pthread_mutex_unlock(&records->activity_mutex);
  return (long)(now.tv_sec - then.tv_sec) * 1000 + (now.tv_nsec - then.tv_nsec) / 1000000;
}

// Side a of a record connection: seals what the local socket sends
// into records for the relay, and once the local socket cleanly ends what it
// sends, sends the end record and ends what is sent to the relay
static enum srv_side_end seal_local_to_relay(side_t *s, const char *tag) {
  struct tunnel_record_sealer *sealer = &s->records->sealer;
  // Each read is sealed in place, behind the record's length field
  unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
  int res;
  while ((res = mbedtls_net_recv(&s->socket, frame + TUNNEL_RECORD_HEADER_LEN, TUNNEL_RECORD_MAX_PLAINTEXT)) > 0) {
    int frame_len = tunnel_record_seal(sealer, frame + TUNNEL_RECORD_HEADER_LEN, (size_t)res, frame, sizeof(frame));
    if (frame_len < 0) {
      atlogger_log(tag, ERROR, "Failed to seal a tunnel record: %d\n", frame_len);
      return SRV_SIDE_STOPPED;
    }
    s->relay_result = srv_send_all(&s->other->socket, frame, (size_t)frame_len);
    if (s->relay_result != 0) {
      return SRV_SIDE_RELAY_ENDED;
    }
    srv_record_activity(s->records);
  }
  if (res != 0) {
    return SRV_SIDE_STOPPED;
  }
  int frame_len = tunnel_record_finish(sealer, frame, sizeof(frame));
  if (frame_len < 0) {
    atlogger_log(tag, ERROR, "Failed to seal the tunnel end record: %d\n", frame_len);
    return SRV_SIDE_STOPPED;
  }
  s->relay_result = srv_send_all(&s->other->socket, frame, (size_t)frame_len);
  if (s->relay_result != 0) {
    return SRV_SIDE_RELAY_ENDED;
  }
  shutdown(s->other->socket.fd, SHUT_WR);
  return SRV_SIDE_ENDED;
}

void srv_log_record_failure(const char *tag, const char *what, int result) {
  if (result == TUNNEL_RECORD_ERR_AUTH) {
    atlogger_log(tag, ERROR, "Tunnel %s ended: a record failed authentication\n", what);
  } else if (result == TUNNEL_RECORD_ERR_LENGTH) {
    atlogger_log(tag, ERROR, "Tunnel %s ended: a record's length is above the maximum\n", what);
  } else if (result == TUNNEL_RECORD_ERR_AFTER_END) {
    atlogger_log(tag, ERROR, "Tunnel %s ended: bytes arrived after its end record\n", what);
  } else {
    atlogger_log(tag, ERROR, "Tunnel %s ended: its records could not be opened: %d\n", what, result);
  }
}

// Side b of a record connection: opens the records the relay sends
// and writes each verified record's bytes to the local socket. Once the end
// record verifies it ends what is sent to the local socket, and reads on until
// the relay socket ends; a failed record, or the relay socket ending before
// the end record, stops the connection.
static enum srv_side_end open_relay_to_local(side_t *s, const char *tag) {
  struct tunnel_record_opener *opener = &s->records->opener;
  unsigned char in[TUNNEL_RECORD_MAX_FRAME];
  int res;
  while ((res = mbedtls_net_recv(&s->socket, in, sizeof(in))) > 0) {
    size_t used = 0;
    while (used < (size_t)res) {
      size_t consumed = 0;
      const unsigned char *plaintext = NULL;
      size_t plaintext_len = 0;
      int opened = tunnel_record_open(opener, in + used, (size_t)res - used, &consumed, &plaintext, &plaintext_len);
      used += consumed;
      if (opened == TUNNEL_RECORD_NEED_MORE) {
        break;
      }
      if (opened != TUNNEL_RECORD_OK) {
        srv_log_record_failure(tag, "connection", opened);
        return SRV_SIDE_STOPPED;
      }
      if (plaintext_len > 0) {
        int sent = srv_send_all(&s->other->socket, plaintext, plaintext_len);
        if (sent != 0) {
          atlogger_log(tag, ERROR, "Error sending data: %d\n", sent);
          return SRV_SIDE_STOPPED;
        }
        srv_record_activity(s->records);
      }
    }
    if (tunnel_record_opener_ended(opener)) {
      shutdown(s->other->socket.fd, SHUT_WR);
    }
  }
  if (tunnel_record_opener_ended(opener)) {
    return res == 0 ? SRV_SIDE_ENDED : SRV_SIDE_STOPPED;
  }
  s->relay_result = res;
  return SRV_SIDE_RELAY_ENDED;
}

// A connection without tunnel records: relays what this side reads to the
// other side, through the transformer when there is one
static void relay_transformed(side_t *s, const char *tag) {
  // Stack buffers, deliberately: socket_to_socket terminates this thread with
  // pthread_cancel when the other side finishes, so anything heap-allocated
  // here would leak on every connection teardown (the cancel lands in
  // mbedtls_net_recv, before any free could run)
  unsigned char buffer[BUFFER_LEN];
  unsigned char output[BUFFER_LEN];
  memset(buffer, 0, BUFFER_LEN);

  if (s->is_server == 0) {
    size_t len;
    int res;
    while ((res = mbedtls_net_recv(&s->socket, buffer, READ_LEN)) > 0) {
      len = res;

      unsigned char *to_send = buffer;
      if (s->transformer != NULL) {
        memset(output, 0, BUFFER_LEN);
        res = (int)s->transformer->transform(s->transformer, len, buffer, output);
        if (res != 0) {
          atlogger_log(tag, ERROR, "Error transforming buffer of len: %zu", len);
          break;
        }
        to_send = output;
      }

      if (s->other->is_server == 0) {
        bool send_failed = false;
        size_t sent = 0;
        while (sent < len) {
          res = mbedtls_net_send(&s->other->socket, to_send + sent, len - sent);
          if (res == MBEDTLS_ERR_SSL_WANT_WRITE) {
            continue; // interrupted (EINTR) - retry the send
          }
          if (res < 0) {
            atlogger_log(tag, ERROR, "Error sending data: %d\n", res);
            send_failed = true;
            break;
          }
          sent += res;
        }
        if (send_failed) {
          // The peer socket is dead; silently continuing would keep consuming
          // from our own socket and drop every subsequent chunk. Exit the
          // relay loop so teardown runs.
          break;
        }
      } else {
        halt_if_cant_bind_local_port();
      }
      memset(buffer, 0, BUFFER_LEN);
    }
  } else {
  }
}

void *srv_side_handle(void *side) {
  side_t *s = (side_t *)side;

  const char *const tag = s->is_side_a ? TAG_A : TAG_B;

  if (s->records == NULL) {
    relay_transformed(s, tag);
  } else if (s->is_side_a) {
    s->end = seal_local_to_relay(s, tag);
  } else {
    s->end = open_relay_to_local(s, tag);
  }
  // Deliberately do NOT close s->socket here: the peer thread may be
  // concurrently writing to it (s->other->socket from its point of view),
  // and in multi mode a close here lets the kernel reuse the fd number for
  // another session's socket - the peer's next write would then inject this
  // session's data into an unrelated session. socket_to_socket's teardown
  // closes both sockets via srv_side_free only after both threads have been
  // joined, which is the only safe point.

  // Notify the main thread that we are done so it will know to clean up
  atlogger_log(tag, DEBUG, "Exiting side thread\n");
  pthread_t t = pthread_self();
  write(s->main_pipe[1], &t, sizeof(pthread_t));

  // Exit this thread
  pthread_exit(NULL);
}
