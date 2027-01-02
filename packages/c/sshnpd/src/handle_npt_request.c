#include "sshnpd/params.h"
#include "sshnpd/permitopen.h"
#include <atchops/rsa_key.h>
#include <atclient/json.h>
#include <atclient/monitor.h>
#include <atlogger/atlogger.h>
#include <srv/params.h>
#include <sshnpd/client_signing_key.h>
#include <sshnpd/handle_npt_request.h>
#include <sshnpd/handle_ssh_request.h>
#include <sshnpd/handler_commons.h>
#include <sshnpd/run_srv_process.h>
#include <sshnpd/session_start.h>
#include <stdlib.h>
#include <string.h>

#define LOGGER_TAG "NPT_REQUEST"

void handle_npt_request(atclient *atclient, sshnpd_params *params, bool *is_child_process,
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

  res = verify_envelope_contents(envelope, payload_type_npt);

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
  sshnpd_start_npt_session(&io, cJSON_GetObjectItem(envelope, "payload"), policy, client_signing_key,
                           is_child_process);
  free(client_signing_key);
  cJSON_Delete(envelope);
}

void sshnpd_start_npt_session(const sshnpd_session_io *io, cJSON *payload, const sshnpd_policy_decision *policy,
                              const char *client_signing_key, bool *is_child_process) {
  sshnpd_params *params = io->params;

  // Used by permitopen check
  cJSON *requested_host = cJSON_GetObjectItem(payload, "requestedHost");
  cJSON *requested_port = cJSON_GetObjectItem(payload, "requestedPort");

  // Don't try optimizing this to reuse the permitopen struct from main.c.
  // none of the memory duplication here is expensive, and it's a surface for bugs
  permitopen_params permitopen;
  permitopen.permitopen_len = params->permitopen_len;
  permitopen.permitopen_hosts = params->permitopen_hosts;
  permitopen.permitopen_ports = params->permitopen_ports;
  permitopen.requested_host = cJSON_GetStringValue(requested_host);
  permitopen.requested_port = cJSON_GetNumberValue(requested_port);

  char *session_id_for_errors = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "sessionId"));

  if (!should_permitopen(&permitopen)) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN, "Denying request to %s:%d\n", permitopen.requested_host,
                 permitopen.requested_port);
    char po_list[256];
    format_permitopen_list(params->permitopen_hosts, params->permitopen_ports, params->permitopen_len, po_list,
                           sizeof(po_list));
    char error_message[512];
    snprintf(error_message, sizeof(error_message), "Connection to %s:%d denied based on daemon --permit-open %s",
             permitopen.requested_host, permitopen.requested_port, po_list);
    send_session_error(io->atclient, params, io->requesting_atsign, session_id_for_errors, error_message);
    return;
  }

  // Both the daemon's own permit-open list and the policy service's must
  // allow the connection
  if (policy != NULL && !policy_permits_open(policy, permitopen.requested_host, (uint16_t)permitopen.requested_port)) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                 "Denying request to %s:%d - not in the policy service's permitOpen list\n", permitopen.requested_host,
                 permitopen.requested_port);
    char po_list[256];
    format_string_list(policy->permit_open, policy->permit_open_len, po_list, sizeof(po_list));
    char error_message[512];
    snprintf(error_message, sizeof(error_message), "Connection to %s:%d denied based on POLICY --permit-open %s",
             permitopen.requested_host, permitopen.requested_port, po_list);
    send_session_error(io->atclient, params, io->requesting_atsign, session_id_for_errors, error_message);
    return;
  }

  // The npt session request carries the timeout in milliseconds; the srv
  // works in whole seconds, so round up (DaemonFeature.adjustableTimeout)
  int timeout_seconds = SRV_DEFAULT_TIMEOUT_SECONDS;
  cJSON *timeout_json = cJSON_GetObjectItem(payload, "timeout");
  if (cJSON_IsNumber(timeout_json) && cJSON_GetNumberValue(timeout_json) > 0) {
    double timeout_ms = cJSON_GetNumberValue(timeout_json);
    // Clamp before the cast: an out-of-range double -> int conversion is UB.
    // The cap matches the npt client's "never" timeout (-T 0 -> 365 days),
    // the largest value a well-behaved client sends.
    if (timeout_ms > (double)SRV_MAX_TIMEOUT_SECONDS * 1000.0) {
      timeout_ms = (double)SRV_MAX_TIMEOUT_SECONDS * 1000.0;
    }
    timeout_seconds = (int)((timeout_ms + 999) / 1000);
    if (timeout_seconds < 1) {
      timeout_seconds = 1;
    }
  }

  sshnpd_srv_session session = {
      .relay_host = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "rvdHost")),
      .relay_port = (uint16_t)cJSON_GetNumberValue(cJSON_GetObjectItem(payload, "rvdPort")),
      .local_host = cJSON_GetStringValue(requested_host),
      .local_port = (uint16_t)cJSON_GetNumberValue(requested_port),
      .multi = true,
      .timeout_seconds = timeout_seconds,
  };
  sshnpd_start_session(io, payload, session, client_signing_key, is_child_process);
}
