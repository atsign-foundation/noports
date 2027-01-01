#ifndef HANDLE_SSH_REQUEST_H
#define HANDLE_SSH_REQUEST_H
#include "sshnpd/params.h"
#include "sshnpd/policy.h"
#include "sshnpd/session_start.h"
#include <atclient/monitor.h>
#include <stdbool.h>

// policy is the policy service's decision for this request, or NULL when the
// requester was approved without a policy check (manager atsign, or no
// policy service configured)
void handle_ssh_request(atclient *atclient, sshnpd_params *params, bool *is_child_process,
                        atclient_monitor_message *message, atchops_rsa_key_private_key signing_key,
                        const sshnpd_policy_decision *policy);

// Answers the ssh session request payload, whose signature and shape have
// been checked, through io: refuses it, or starts its srv and sends the
// client its response
void sshnpd_start_ssh_session(const sshnpd_session_io *io, cJSON *payload, const sshnpd_policy_decision *policy,
                              const char *client_signing_key, bool *is_child_process);

#endif
