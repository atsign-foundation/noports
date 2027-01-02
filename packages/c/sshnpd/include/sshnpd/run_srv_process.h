#ifndef RUN_SRV_H
#define RUN_SRV_H

#include <atchops/rsa_key.h>
#include <atclient/json.h>
#include <srv/tunnel_records.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

// Everything the srv needs to run ESCR (encrypted signed challenge response)
// relay authentication for one session. All pointers are borrowed.
//
// signing_key_base64 is the daemon's PKAM private key in base64 (atkeys
// pkam_private_key_base64). The srv is exec'd as a separate process and reads
// it from REMOTE_AUTH_ESCR_SIGNING_PRIVKEY, matching the Dart daemon's
// contract, so the parsed RSA struct is no longer passed across the boundary.
typedef struct {
  const char *session_id;
  const char *aes_key_base64;      // the session's relayAuthAesKey
  const char *signing_key_uri;     // public:_apsk.<enrollmentId>.a.__e<atsign>
  const char *signing_key_base64;  // the daemon's PKAM private key, base64
} sshnpd_escr_context;

// The size of the argument list sshnpd_srv_prepare writes into
#define SSHNPD_SRV_MAX_ARGS 24

// The arguments of an srv worker, after the worker flag; argv points into the
// strings here and at the values sshnpd_srv_prepare was given
typedef struct {
  char srvd_port[6];
  char local_port[6];
  char timeout[16];
  const char *argv[SSHNPD_SRV_MAX_ARGS];
  int argc;
} sshnpd_srv_args;

// What an srv is started with for one session. Relay auth uses escr when it is
// not NULL, else rvd_auth_string; keys and ivs are base64, and with no d2c pair
// the c2d pair serves both directions. Unless tunnel_cipher is
// TUNNEL_CIPHER_UNKNOWN, each pair is a direction's record secret and iv under
// that cipher. timeout_seconds is how long a multi srv stays up with no
// connections.
typedef struct {
  const char *relay_host;
  uint16_t relay_port;
  const char *local_host;
  uint16_t local_port;
  bool multi;
  int timeout_seconds;
  bool authenticate_to_rvd;
  char *rvd_auth_string;
  const sshnpd_escr_context *escr;
  bool encrypt;
  unsigned char *key_c2d;
  unsigned char *iv_c2d;
  unsigned char *key_d2c;
  unsigned char *iv_d2c;
  enum tunnel_cipher tunnel_cipher;
} sshnpd_srv_session;

// Sets the environment variables an srv reads session's secrets from, and
// writes its other settings into args.
// NOTE: call it only in the forked child: it puts the session keys and, for
// escr relay auth, the daemon's PKAM private key in the caller's environment
void sshnpd_srv_prepare(sshnpd_srv_args *args, const sshnpd_srv_session *session);

// Runs srv for session in place of this process. ready_fd is the write end
// of a pipe srv reports on once it has reached the relay (see
// srv_starts_watch), or -1. Returns only when srv could not be started.
int run_srv_process(const sshnpd_srv_session *session, int ready_fd);

// How long srv may take to reach the relay, as the Dart daemon allows
#define SRV_START_TIMEOUT_MS 15000

// The time by CLOCK_MONOTONIC, in milliseconds
long sshnpd_monotonic_ms(void);

// Watches srv process pid, started at now_ms, until it reports on ready_fd,
// the read end of the pipe passed to run_srv_process, that it has reached
// the relay; srv_starts_poll stops it if it doesn't within
// SRV_START_TIMEOUT_MS. Takes ready_fd over.
void srv_starts_watch(pid_t pid, int ready_fd, long now_ms);

// Reads what each watched srv has reported, without waiting, and stops each
// that hasn't reached the relay within SRV_START_TIMEOUT_MS of starting
void srv_starts_poll(long now_ms);

// Stops watching pid, which has exited and been reaped, so it is never
// signalled again
void srv_starts_reaped(pid_t pid);

// How many srv processes are being watched
size_t srv_starts_count(void);
// Writes the path of this process's executable into buf, for re-executing
// it as a worker. Returns non-zero when it can't be found.
int sshnpd_own_exe_path(char *buf, size_t bufsize);

// Closes every file descriptor from from_fd up, so a worker about to be
// exec'd inherits none of the daemon's sockets
void sshnpd_close_inherited_fds(int from_fd);

#endif
