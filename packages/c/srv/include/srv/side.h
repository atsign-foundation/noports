#ifndef SIDE_H
#define SIDE_H
#include <mbedtls/net_sockets.h>
#include <netdb.h>
#include <pthread.h>
#include <srv/params.h>
#include <srv/srv.h>
#include <srv/tunnel_records.h>

/**
 * @brief the record state of one connection under a negotiated cipher
 *
 * Side a seals what the local socket sends into records under the
 * daemon-to-client secret; side b opens what the relay sends under the
 * client-to-daemon secret, with frame as the opener's buffer.
 */
typedef struct _srv_record_connection {
  struct tunnel_record_sealer sealer;
  struct tunnel_record_opener opener;
  unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
  // When either side last relayed something, on CLOCK_MONOTONIC
  pthread_mutex_t activity_mutex;
  struct timespec last_relayed;
} srv_record_connection_t;

/**
 * @brief how a side thread of a connection under a negotiated cipher ended
 */
enum srv_side_end {
  // The connection must end now: a failed record or seal, a failure on the
  // service's socket, or the relay socket failing after the client's end record
  SRV_SIDE_STOPPED = 0,
  // Its direction ended normally, so the other direction may run on
  SRV_SIDE_ENDED,
  // The relay socket ended or failed, with relay_result saying how
  SRV_SIDE_RELAY_ENDED,
};

/**
 * @brief input structure for the side_t type
 * This structure includes all of the predefined, or non-state values which are stored in the side_T type
 */
typedef struct _side_hints_t {
  const bool is_side_a;
  const bool is_server;
  const char *host;
  const uint16_t port;
  const chunked_transformer_t *transformer;
  srv_record_connection_t *const records;
} side_hints_t;

/**
 * @brief Structure which represents one side of a connection.
 *
 * The first 6 parameters represent the predefined values that are set from the side_hints_t input.
 * is_side_a, is_server, host, port, transformer and records.
 * The next 3 parameters are set dynamically during initialization.
 * The last 3 parameters are used to store server state.
 */
typedef struct _side_t {
  // From hints
  const bool is_side_a;
  const bool is_server;
  const char *host;
  const uint16_t port;
  const chunked_transformer_t *transformer;
  // When not NULL the connection carries tunnel records, and
  // transformer is unused
  srv_record_connection_t *const records;

  // During init
  mbedtls_net_context socket; // NB: free this with mbedtls_net_free
  struct _side_t *other;
  int main_pipe[2];
  // Set by a record connection's side thread before it reports on main_pipe
  enum srv_side_end end;
  int relay_result;

  // Server state (null when is_server is false)
  mbedtls_net_context **connections;
  int connection_count;
  int connection_capacity;
} side_t;

/**
 * @brief Initialize the state of a single side of the socket connection.
 *
 * @param hints a pointer to a structure containing the input parameters.
 * @param side a pointer to the side structure which will be initialized by this function.
 */
int srv_side_init(const side_hints_t *hints, side_t *side);

/**
 * @brief Link two sides of a socket connector together, and provide the main pipe to them.
 *
 * @param side_a one of the two sides being linked.
 * @param side_b one of the two sides being linked.
 * @param fds file descriptors for a pipe used to signal to the calling thread that a side has completed/exited.
 */
void srv_link_sides(side_t *side_a, side_t *side_b, int fds[2]);

/**
 * @brief Free the memory allocated for a single side of the socket connection.
 *
 * @param side a pointer to the side struture which will be freed by this function.
 */
void srv_side_free(side_t *side);

/**
 * @brief A pointer to the function which actually handles the side connection.
 *
 * @param side the structure for the side being handled.
 */
void *srv_side_handle(void *side);

/**
 * @brief Log, at error level, why a tunnel's records could not be opened, naming no byte of them.
 *
 * @param tag the log tag
 * @param what what the records were carrying, such as "connection" or "control channel"
 * @param result the tunnel_record_result tunnel_record_open returned
 */
void srv_log_record_failure(const char *tag, const char *what, int result);

/**
 * @brief Send exactly len bytes, retrying on partial writes and EINTR
 * (MBEDTLS_ERR_SSL_WANT_WRITE).
 *
 * @return 0 on success, or the failed send's negative result
 */
int srv_send_all(mbedtls_net_context *sock, const unsigned char *buf, size_t len);

/**
 * @brief Note that something was relayed on a record connection just now.
 */
void srv_record_activity(srv_record_connection_t *records);

/**
 * @brief Milliseconds since something was last relayed on a record connection.
 */
long srv_record_idle_ms(srv_record_connection_t *records);

#endif
