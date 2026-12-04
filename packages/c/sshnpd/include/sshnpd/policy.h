#ifndef SSHNPD_POLICY_H
#define SSHNPD_POLICY_H

#include <atclient/atclient.h>
#include <atclient/atkey.h>
#include <atclient/monitor.h>
#include <sshnpd/params.h>
#include <stdbool.h>
#include <stdint.h>

// The outcome of one auth check against the policy service
typedef struct {
  bool authorized;
  char **permit_open; // owned; free with policy_decision_free
  size_t permit_open_len;
} sshnpd_policy_decision;

/**
 * @brief Ask the policy service (params->policy) whether client_atsign may
 * connect, and wait for its decision, as policy_run_check does, notifying
 * with worker, reading monitor and telling the time with now_ms. Each read
 * sets monitor's wait, then sets it back to MONITOR_READ_TIMEOUT_MS.
 *
 * Notifications which arrive while waiting and are not the rpc response are
 * logged and dropped, matching the single in-flight check of the other
 * NoPorts daemons.
 *
 * @param decision receives the decision; call policy_decision_free after use
 * @return int 0 if a definite decision was reached (including deny),
 * non-zero when the ask could not be sent (decision is deny in every case)
 */
int policy_auth_check(atclient *worker, atclient *monitor, const sshnpd_params *params, const char *client_atsign,
                      int64_t (*now_ms)(void), sshnpd_policy_decision *decision);

/**
 * @brief How policy_run_check asks the policy service, reads its answers and
 * tells the time.
 */
typedef struct {
  // Sends the NPAAuthCheckRequest req_id under the key the check asks as; 0 when sent
  int (*send)(void *ctx, int64_t req_id);
  // Waits at most timeout_ms for a notification; 0 when one came, its sender,
  // key and decrypted value staying valid until the next read
  int (*read)(void *ctx, int64_t timeout_ms, const char **from, const char **key, const char **value);
  int64_t (*now_ms)(void);
  int64_t (*new_req_id)(void);
  void *ctx;
} policy_check_io;

/**
 * @brief Point from, key and value at message's notification when it is one
 * with all three, for as long as message lives.
 *
 * @return true when message is such a notification
 */
bool policy_monitor_notification(const atclient_monitor_message *message, const char **from, const char **key,
                                 const char **value);

/**
 * @brief Ask the policy service whether client_atsign may connect, and wait
 * for its decision.
 *
 * Asks once, as policy_ask_atkey names it. The first success, nack or error
 * from the policy service for the ask's request id decides; an ack restarts
 * the wait. Fails closed: with no decision POLICY_WAIT_MS after the last
 * progress, or POLICY_WAIT_CAP_MS after the ask, the decision is
 * unauthorized. Each read waits the time left, at least POLICY_READ_MIN_MS
 * and at most MONITOR_READ_TIMEOUT_MS, so a check can end up to
 * POLICY_READ_MIN_MS after its limit.
 *
 * @return int 0 once decided or given up, non-zero when the ask could not be
 * sent
 */
int policy_run_check(const policy_check_io *io, const sshnpd_params *params, const char *client_atsign,
                     sshnpd_policy_decision *decision);

/**
 * @brief policy_run_check for a device whose enrollment is narrow or not:
 * the check takes answers under the namespace policy_ask_atkey_for_enrollment
 * names for narrow.
 */
int policy_run_check_for_enrollment(const policy_check_io *io, const sshnpd_params *params, bool narrow,
                                    const char *client_atsign, sshnpd_policy_decision *decision);

/**
 * @brief Log which names the daemon's policy asks and report use: the names
 * every device shares, whatever its enrollment holds. No-op when no policy
 * service is configured.
 */
void policy_log_key_names(const sshnpd_params *params);

/**
 * @brief policy_log_key_names for a device whose enrollment is narrow or not,
 * and why it uses the names it does.
 */
void policy_log_key_names_for_enrollment(const sshnpd_params *params, bool narrow);

/**
 * @brief Fill key, for the caller to free, with the key the daemon's policy
 * check asks as: 'request.<req_id>.auth_checks.__rpcs.sshnp', the name every
 * device shares.
 *
 * @return int 0 on success
 */
int policy_ask_atkey(atclient_atkey *key, const sshnpd_params *params, int64_t req_id);

/**
 * @brief Fill key, for the caller to free, with the key a policy check asks
 * as: 'request.<req_id>.auth_checks.__rpcs.<device>.sshnp' when
 * sshnpd_names_keys_for_device for narrow, else
 * 'request.<req_id>.auth_checks.__rpcs.sshnp'.
 *
 * @return int 0 on success
 */
int policy_ask_atkey_for_enrollment(atclient_atkey *key, const sshnpd_params *params, bool narrow, int64_t req_id);

/**
 * @brief Fill key, for the caller to free, with the key the daemon reports to
 * the policy service as: '<device>.devices.policy.sshnp', the name every
 * device shares.
 *
 * @return int 0 on success
 */
int policy_report_atkey(atclient_atkey *key, const sshnpd_params *params);

/**
 * @brief Fill key, for the caller to free, with the key the device reports to
 * the policy service as: 'report.<device>.devices.policy.sshnp' when
 * sshnpd_names_keys_for_device for narrow, else
 * '<device>.devices.policy.sshnp'.
 *
 * @return int 0 on success
 */
int policy_report_atkey_for_enrollment(atclient_atkey *key, const sshnpd_params *params, bool narrow);

/**
 * @brief Parse the json value of an rpc response notification into a
 * decision. Exposed for unit testing.
 *
 * @param json the decrypted notification value
 * @param expected_req_id the reqId this daemon sent
 * @param decision filled on a "success" response
 * @param resp_type_out receives the respType string ("ack", "success", ...)
 * @param resp_type_size size of resp_type_out
 * @return int 0 when the value parsed and reqId matched, non-zero otherwise
 */
int policy_parse_response_value(const char *json, int64_t expected_req_id, sshnpd_policy_decision *decision,
                                char *resp_type_out, size_t resp_type_size);

/**
 * @brief Whether this notification is policy service traffic rather than a
 * session request: an auth-check rpc response (one that arrived outside a
 * policy_auth_check wait window, e.g. after a timeout) or a
 * '<device>.devices.policy' config push the policy service sends in reply to
 * heartbeats. Such messages must be ignored by the main loop - in particular
 * they must never be treated as a request needing an auth check of their own.
 */
bool policy_is_policy_service_message(const atclient_atnotification *notification, const sshnpd_params *params);

/**
 * @brief Whether the policy decision's permitOpen list permits host:port.
 *
 * Entries are 'host:port' with '*' as a wildcard for either part (a port of
 * 0 also matches anything). An empty list permits nothing.
 */
bool policy_permits_open(const sshnpd_policy_decision *decision, const char *host, uint16_t port);

/**
 * @brief Free a decision's permit_open list and zero the struct. Safe to
 * call on a zeroed struct and safe to call twice.
 */
void policy_decision_free(sshnpd_policy_decision *decision);

/**
 * @brief Send the ping response payload to the policy service as a device
 * heartbeat, keyed as policy_report_atkey names it, at most once every 5
 * minutes.
 * No-op when no policy service is configured.
 */
void policy_send_heartbeat(atclient *worker, const sshnpd_params *params, const char *ping_response);

#endif
