#ifndef SSHNPD_SESSION_START_H
#define SSHNPD_SESSION_START_H

#include "sshnpd/params.h"
#include "sshnpd/run_srv_process.h"
#include <atchops/rsa_key.h>
#include <atclient/atclient.h>
#include <atclient/json.h>
#include <stdbool.h>
#include <sys/types.h>

// What a session request is answered with. signing_key is the daemon's legacy
// data signing key, which signs the response.
typedef struct sshnpd_session_io {
  // Starts session's srv; returns its pid, 0 in a child process whose srv
  // could not be started, or -1 when it was not started
  pid_t (*start_srv)(const struct sshnpd_session_io *io, const sshnpd_srv_session *session);
  atclient *atclient;
  sshnpd_params *params;
  char *requesting_atsign;
  atchops_rsa_key_private_key *signing_key;
} sshnpd_session_io;

// The session_io of a daemon answering requesting_atsign over atclient, which
// forks srv
sshnpd_session_io sshnpd_session_io_for(atclient *atclient, sshnpd_params *params, char *requesting_atsign,
                                        atchops_rsa_key_private_key *signing_key);

// Starts the session an allowed request's payload asks for, and answers the
// client, refusing an offer of tunnel ciphers it cannot read. The caller leaves
// session's relay auth, cipher and keys zero; on return *is_child_process is
// true in a child process whose srv did not start.
void sshnpd_start_session(const sshnpd_session_io *io, cJSON *payload, sshnpd_srv_session session,
                          const char *client_signing_key, bool *is_child_process);

#endif
