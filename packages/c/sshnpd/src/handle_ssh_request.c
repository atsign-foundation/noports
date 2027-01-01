#include "sshnpd/params.h"
#include <atchops/rsa_key.h>
#include <atclient/json.h>
#include <atclient/monitor.h>
#include <atlogger/atlogger.h>
#include <srv/params.h>
#include <sshnpd/client_signing_key.h>
#include <sshnpd/handle_ssh_request.h>
#include <sshnpd/handler_commons.h>
#include <sshnpd/permitopen.h>
#include <sshnpd/run_srv_process.h>
#include <sshnpd/session_start.h>
#include <stdlib.h>
#include <string.h>

#define LOGGER_TAG "SSH_REQUEST"

void handle_ssh_request(atclient *atclient, sshnpd_params *params, bool *is_child_process,
                        atclient_monitor_message *message, atchops_rsa_key_private_key signing_key,
                        const sshnpd_policy_decision *policy) {
  int res = 0;

  cJSON *envelope = extract_envelope_from_notification(message);
  if (envelope == NULL) {
    return;
  }
  // allocated: envelope

  char *requesting_atsign = message->notification->from;
  res = verify_envelope_signature_from(envelope, requesting_atsign, atclient);

  if (res != 0) {
    cJSON_Delete(envelope);
    return;
  }

  // First validate the types of everything we expect to be in the envelope
  res = verify_envelope_contents(envelope, payload_type_ssh);

  if (res != 0) {
    cJSON_Delete(envelope);
    return;
  }

  char *client_signing_key = NULL;
  if (check_client_signing_key(atclient, params, requesting_atsign, envelope, &client_signing_key) != 0) {
    cJSON_Delete(envelope);
    return;
  }
  sshnpd_session_io io = sshnpd_session_io_for(atclient, params, requesting_atsign, &signing_key);
  sshnpd_start_ssh_session(&io, cJSON_GetObjectItem(envelope, "payload"), policy, client_signing_key,
                           is_child_process);
  free(client_signing_key);
  cJSON_Delete(envelope);
}

void sshnpd_start_ssh_session(const sshnpd_session_io *io, cJSON *payload, const sshnpd_policy_decision *policy,
                              const char *client_signing_key, bool *is_child_process) {
  sshnpd_params *params = io->params;

  // ssh sessions always bridge to localhost:<local-sshd-port>; both the
  // daemon's own permit-open list and (in policy mode) the policy service's
  // permitOpen list must allow it, and the client is told why when they don't
  char *session_id_for_errors = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "sessionId"));
  permitopen_params permitopen;
  permitopen.permitopen_len = params->permitopen_len;
  permitopen.permitopen_hosts = params->permitopen_hosts;
  permitopen.permitopen_ports = params->permitopen_ports;
  permitopen.requested_host = "localhost";
  permitopen.requested_port = params->local_sshd_port;

  if (!should_permitopen(&permitopen)) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN, "Denying request to localhost:%d\n", params->local_sshd_port);
    char error_message[256];
    snprintf(error_message, sizeof(error_message), "Daemon does not permit connections to localhost:%d",
             params->local_sshd_port);
    send_session_error(io->atclient, params, io->requesting_atsign, session_id_for_errors, error_message);
    return;
  }

  if (policy != NULL && !policy_permits_open(policy, "localhost", params->local_sshd_port)) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                 "Denying request to localhost:%d - not in the policy service's permitOpen list\n",
                 params->local_sshd_port);
    char error_message[256];
    snprintf(error_message, sizeof(error_message), "Client is not permitted connections to localhost:%d",
             params->local_sshd_port);
    send_session_error(io->atclient, params, io->requesting_atsign, session_id_for_errors, error_message);
    return;
  }

  // ssh_request payloads don't carry a timeout - only npt session requests do
  sshnpd_srv_session session = {
      .relay_host = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "host")),
      .relay_port = (uint16_t)cJSON_GetNumberValue(cJSON_GetObjectItem(payload, "port")),
      .local_host = "localhost",
      .local_port = params->local_sshd_port,
      .multi = false,
      .timeout_seconds = SRV_DEFAULT_TIMEOUT_SECONDS,
  };
  sshnpd_start_session(io, payload, session, client_signing_key, is_child_process);
}
