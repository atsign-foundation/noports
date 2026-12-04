#include "sshnpd/policy.h"
#include "sshnpd/daemon.h"
#include "sshnpd/policy_limits.h"
#include "sshnpd/sshnpd.h"
#include <atclient/atkey.h>
#include <atclient/json.h>
#include <atclient/notify.h>
#include <atlogger/atlogger.h>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/time.h>
#include <time.h>

#define LOGGER_TAG "POLICY"

// The rpc request notification expires if undelivered after this long
#define POLICY_REQUEST_EXPIRY_MS 30000

// How often the device heartbeat is sent to the policy service
#define POLICY_HEARTBEAT_SECONDS 300

// AtRpc namespaces: requests/responses travel as
// <type>.<reqId>.auth_checks.__rpcs[.sshnp]@atsign
#define POLICY_RPC_INFIX ".auth_checks.__rpcs"

// Compare two atsigns, tolerating a missing leading '@' on either side
static bool atsign_equals(const char *a, const char *b) {
  if (a == NULL || b == NULL) {
    return false;
  }
  if (a[0] == '@') {
    a++;
  }
  if (b[0] == '@') {
    b++;
  }
  return strcmp(a, b) == 0;
}

void policy_decision_free(sshnpd_policy_decision *decision) {
  for (size_t i = 0; i < decision->permit_open_len; i++) {
    free(decision->permit_open[i]);
  }
  free(decision->permit_open);
  memset(decision, 0, sizeof(*decision));
}

bool policy_permits_open(const sshnpd_policy_decision *decision, const char *host, uint16_t port) {
  // An authorized client with an empty permitOpen list is a known client
  // with no permitted services - deny
  for (size_t i = 0; i < decision->permit_open_len; i++) {
    const char *entry = decision->permit_open[i];
    const char *colon = strrchr(entry, ':');
    if (colon == NULL) {
      continue; // malformed entry - skip, don't fail the whole list
    }
    size_t host_len = (size_t)(colon - entry);
    const char *port_str = colon + 1;

    bool host_matches =
        (host_len == 1 && entry[0] == '*') || (strlen(host) == host_len && strncmp(entry, host, host_len) == 0);

    bool port_matches;
    if (strcmp(port_str, "*") == 0) {
      port_matches = true;
    } else {
      // fail closed: a malformed, empty, or out-of-range port must never
      // widen into a wildcard - skip the entry instead
      char *end;
      errno = 0;
      unsigned long entry_port = strtoul(port_str, &end, 10);
      if (end == port_str || *end != '\0' || errno == ERANGE || entry_port < 1 || entry_port > 65535) {
        continue;
      }
      port_matches = (uint16_t)entry_port == port;
    }

    if (host_matches && port_matches) {
      return true;
    }
  }
  return false;
}

int policy_parse_response_value(const char *json, int64_t expected_req_id, sshnpd_policy_decision *decision,
                                char *resp_type_out, size_t resp_type_size) {
  cJSON *root = cJSON_Parse(json);
  if (root == NULL) {
    return 1;
  }

  int ret = 1;

  // The reqId inside the value must match the one we sent - responses to
  // other (stale) requests are not ours to act on
  cJSON *req_id_json = cJSON_GetObjectItem(root, "reqId");
  if (!cJSON_IsNumber(req_id_json) || (int64_t)cJSON_GetNumberValue(req_id_json) != expected_req_id) {
    goto exit;
  }

  char *resp_type = cJSON_GetStringValue(cJSON_GetObjectItem(root, "respType"));
  if (resp_type == NULL) {
    goto exit;
  }
  snprintf(resp_type_out, resp_type_size, "%s", resp_type);

  if (strcmp(resp_type, "success") == 0) {
    cJSON *payload = cJSON_GetObjectItem(root, "payload");
    decision->authorized = cJSON_IsTrue(cJSON_GetObjectItem(payload, "authorized"));

    cJSON *permit_open = cJSON_GetObjectItem(payload, "permitOpen");
    if (cJSON_IsArray(permit_open)) {
      int len = cJSON_GetArraySize(permit_open);
      if (len > 0) {
        decision->permit_open = calloc(len, sizeof(char *));
        if (decision->permit_open == NULL) {
          decision->authorized = false;
          goto exit;
        }
        for (int i = 0; i < len; i++) {
          char *entry = cJSON_GetStringValue(cJSON_GetArrayItem(permit_open, i));
          if (entry == NULL) {
            continue;
          }
          decision->permit_open[decision->permit_open_len] = strdup(entry);
          if (decision->permit_open[decision->permit_open_len] == NULL) {
            policy_decision_free(decision);
            goto exit;
          }
          decision->permit_open_len++;
        }
      }
    }

    char *policy_message = cJSON_GetStringValue(cJSON_GetObjectItem(payload, "message"));
    if (policy_message != NULL) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Policy message: %s\n", policy_message);
    }
  } else if (strcmp(resp_type, "ack") != 0) {
    // nack / error / anything else: log why, decision stays deny
    char *policy_message = cJSON_GetStringValue(cJSON_GetObjectItem(root, "message"));
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN, "Policy service replied %s: %s\n", resp_type,
                 policy_message != NULL ? policy_message : "(no message)");
  }

  ret = 0;

exit:
  cJSON_Delete(root);
  return ret;
}

bool policy_is_policy_service_message(const atclient_atnotification *notification, const sshnpd_params *params) {
  if (params->policy == NULL || notification->key == NULL || !atsign_equals(notification->from, params->policy)) {
    return false;
  }
  return strstr(notification->key, POLICY_RPC_INFIX) != NULL || strstr(notification->key, ".devices.policy.") != NULL;
}

static int create_shared_key(atclient_atkey *key, const sshnpd_params *params, const char *format, ...) {
  va_list args;
  va_start(args, format);
  int len = vsnprintf(NULL, 0, format, args);
  va_end(args);
  if (len < 0) {
    return 1;
  }
  char *keyname = malloc((size_t)len + 1);
  if (keyname == NULL) {
    return 1;
  }
  va_start(args, format);
  vsnprintf(keyname, (size_t)len + 1, format, args);
  va_end(args);

  atclient_atkey_init(key);
  int ret = atclient_atkey_create_shared_key(key, keyname, params->atsign, params->policy, SSHNP_NS);
  free(keyname);
  if (ret != 0) {
    atclient_atkey_free(key);
    return ret;
  }
  atclient_atkey_metadata_set_is_public(&key->metadata, false);
  atclient_atkey_metadata_set_is_encrypted(&key->metadata, true);
  return 0;
}

// The device whose name the policy check's ask and the report carry, or NULL
// when they use the names every device shares
static const char *named_device(const sshnpd_params *params, bool narrow) {
  return sshnpd_names_keys_for_device(params->device, narrow) ? params->device : NULL;
}

// Whether key, from the policy atsign, answers req_id under the namespace the
// check asked in: '<ack|nack|success|error>.<req_id>.auth_checks.__rpcs[.<device>].sshnp@<policy>'
static bool is_policy_response(const char *from, const char *key, const sshnpd_params *params, bool narrow,
                               int64_t req_id) {
  const char *at = strrchr(key, '@');
  if (!atsign_equals(from, params->policy) || at == NULL) {
    return false;
  }
  const char *device = named_device(params, narrow);
  const char *device_ns = device != NULL ? device : "";
  const char *dot = device != NULL ? "." : "";
  const int len = snprintf(NULL, 0, ".%lld" POLICY_RPC_INFIX ".%s%s" SSHNP_NS, (long long)req_id, device_ns, dot);
  char *tail = len > 0 ? malloc((size_t)len + 1) : NULL;
  if (tail == NULL) {
    return false;
  }
  snprintf(tail, (size_t)len + 1, ".%lld" POLICY_RPC_INFIX ".%s%s" SSHNP_NS, (long long)req_id, device_ns, dot);
  const bool asked_here = at - key >= len && strncasecmp(at - len, tail, (size_t)len) == 0;
  free(tail);
  if (!asked_here) {
    return false;
  }
  static const char *const types[] = {"ack", "nack", "success", "error"};
  const char *colon = strchr(key, ':');
  const char *type = colon != NULL && colon < at - len ? colon + 1 : key;
  const size_t type_len = (size_t)(at - len - type);
  for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); i++) {
    if (strlen(types[i]) == type_len && strncasecmp(type, types[i], type_len) == 0) {
      return true;
    }
  }
  return false;
}

// Whether key holds '.<req_id>.auth_checks.__rpcs.', compared folded
static bool names_check(const char *key, int64_t req_id) {
  if (key == NULL) {
    return false;
  }
  char this_check[48];
  const int n = snprintf(this_check, sizeof(this_check), ".%lld" POLICY_RPC_INFIX ".", (long long)req_id);
  if (n < 0 || (size_t)n >= sizeof(this_check)) {
    return false;
  }
  for (const char *p = key; *p != '\0'; p++) {
    if (strncasecmp(p, this_check, (size_t)n) == 0) {
      return true;
    }
  }
  return false;
}

void policy_log_key_names(const sshnpd_params *params) { policy_log_key_names_for_enrollment(params, false); }

void policy_log_key_names_for_enrollment(const sshnpd_params *params, bool narrow) {
  if (params->policy == NULL) {
    return;
  }
  const char *device = named_device(params, narrow);
  const char *which = device != NULL ? "key names that carry its device's name"
                      : narrow       ? "the key names every device shares, as its device name keeps them"
                                     : "the key names every device shares, whatever its enrollment holds";
  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO,
               "This daemon uses %s: policy checks ask under __rpcs.%s%s%s and reports go as %s%s.devices.policy.%s\n",
               which, device != NULL ? device : "", device != NULL ? "." : "", SSHNP_NS, device != NULL ? "report." : "",
               params->device, SSHNP_NS);
}

int policy_ask_atkey(atclient_atkey *key, const sshnpd_params *params, int64_t req_id) {
  return policy_ask_atkey_for_enrollment(key, params, false, req_id);
}

int policy_ask_atkey_for_enrollment(atclient_atkey *key, const sshnpd_params *params, bool narrow, int64_t req_id) {
  if (named_device(params, narrow) != NULL) {
    return create_shared_key(key, params, "request.%lld" POLICY_RPC_INFIX ".%s", (long long)req_id, params->device);
  }
  return create_shared_key(key, params, "request.%lld" POLICY_RPC_INFIX, (long long)req_id);
}

int policy_report_atkey(atclient_atkey *key, const sshnpd_params *params) {
  return policy_report_atkey_for_enrollment(key, params, false);
}

int policy_report_atkey_for_enrollment(atclient_atkey *key, const sshnpd_params *params, bool narrow) {
  if (named_device(params, narrow) == NULL) {
    return create_shared_key(key, params, "%s.devices.policy", params->device);
  }
  return create_shared_key(key, params, "report.%s.devices.policy", params->device);
}

static int send_auth_check_request(atclient *worker, const sshnpd_params *params, const char *client_atsign,
                                   int64_t req_id) {
  int ret = 1;

  atclient_atkey key;
  if (policy_ask_atkey(&key, params, req_id) != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to create rpc request atkey\n");
    return 1;
  }

  // NPAAuthCheckRequest
  cJSON *payload = cJSON_CreateObject();
  cJSON_AddItemToObject(payload, "daemonAtsign", cJSON_CreateString(params->atsign));
  cJSON_AddItemToObject(payload, "daemonDeviceName", cJSON_CreateString(params->device));
  // csshnpd has no --device-group option; '__none__' is the Dart default
  cJSON_AddItemToObject(payload, "daemonDeviceGroupName", cJSON_CreateString("__none__"));
  cJSON_AddItemToObject(payload, "clientAtsign", cJSON_CreateString(client_atsign));
  char *payload_str = cJSON_PrintUnformatted(payload);
  cJSON_Delete(payload);
  if (payload_str == NULL) {
    atclient_atkey_free(&key);
    return 1;
  }

  // The reqId is written with snprintf rather than through cJSON so the
  // 64 bit value can't pick up floating point formatting
  size_t value_size = strlen(payload_str) + 64;
  char *value = malloc(value_size);
  if (value == NULL) {
    free(payload_str);
    atclient_atkey_free(&key);
    return 1;
  }
  snprintf(value, value_size, "{\"reqId\":%lld,\"payload\":%s}", (long long)req_id, payload_str);
  free(payload_str);

  atclient_notify_params notify_params;
  atclient_notify_params_init(&notify_params);
  if (atclient_notify_params_set_atkey(&notify_params, &key) != 0 ||
      atclient_notify_params_set_operation(&notify_params, ATCLIENT_NOTIFY_OPERATION_UPDATE) != 0 ||
      atclient_notify_params_set_value(&notify_params, value) != 0 ||
      atclient_notify_params_set_notification_expiry(&notify_params, POLICY_REQUEST_EXPIRY_MS) != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to build rpc request notify params\n");
    goto exit;
  }

  ret = atclient_notify(worker, &notify_params, NULL);
  if (ret != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to notify policy service %s: %d\n", params->policy,
                 ret);
  }

exit:
  atclient_notify_params_free(&notify_params);
  free(value);
  atclient_atkey_free(&key);
  return ret;
}

int policy_run_check(const policy_check_io *io, const sshnpd_params *params, const char *client_atsign,
                     sshnpd_policy_decision *decision) {
  return policy_run_check_for_enrollment(io, params, false, client_atsign, decision);
}

int policy_run_check_for_enrollment(const policy_check_io *io, const sshnpd_params *params, bool narrow,
                                    const char *client_atsign, sshnpd_policy_decision *decision) {
  memset(decision, 0, sizeof(*decision));

  const char *device = named_device(params, narrow);
  const char *device_ns = device != NULL ? device : "";
  const char *dot = device != NULL ? "." : "";
  const int64_t req_id = io->new_req_id();
  if (io->send(io->ctx, req_id) != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                 "Could not ask policy service %s about %s under __rpcs.%s%s%s - denying %s\n", params->policy,
                 client_atsign, device_ns, dot, SSHNP_NS, client_atsign);
    if (device == NULL && !sshnpd_device_uses_shared_names(params->device)) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                   "This daemon uses only the key names every device shares. A device whose enrollment has access "
                   "only to its own namespaces needs the Dart daemon.\n");
    }
    return 1; // fail closed
  }
  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO,
               "Sent auth check for %s to policy service %s under __rpcs.%s%s%s (reqId %lld)\n", client_atsign,
               params->policy, device_ns, dot, SSHNP_NS, (long long)req_id);

  const int64_t started = io->now_ms();
  int64_t last_progress = started;
  for (;;) {
    const int64_t now = io->now_ms();
    const int64_t deadline = policy_wait_deadline(started, last_progress);
    if (now >= deadline) {
      break;
    }
    int64_t wait = deadline - now < POLICY_READ_MIN_MS ? POLICY_READ_MIN_MS : deadline - now;
    if (wait > MONITOR_READ_TIMEOUT_MS) {
      wait = MONITOR_READ_TIMEOUT_MS;
    }
    const char *from = NULL;
    const char *key = NULL;
    const char *value = NULL;
    if (io->read(io->ctx, wait, &from, &key, &value) != 0) {
      continue; // let the deadline decide; the main loop repairs the monitor
    }
    char resp_type[16] = "";
    if (is_policy_response(from, key, params, narrow, req_id) &&
        policy_parse_response_value(value, req_id, decision, resp_type, sizeof(resp_type)) == 0) {
      if (strcmp(resp_type, "ack") == 0) {
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO,
                     "Policy service %s acknowledged the auth check for %s (reqId %lld)\n", params->policy,
                     client_atsign, (long long)req_id);
        last_progress = io->now_ms();
        continue;
      }
      return 0; // definite decision (success / nack / error)
    }
    if (atsign_equals(from, params->policy) && names_check(key, req_id)) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                   "Dropping policy service message %s: it does not answer reqId %lld under __rpcs.%s%s%s\n", key,
                   (long long)req_id, device_ns, dot, SSHNP_NS);
    } else if (atsign_equals(from, params->policy)) {
      // Config pushes and stale rpc responses from the policy service are
      // routine while a check is in flight - not worth a warning
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_DEBUG,
                   "Ignoring policy service message %s while waiting for the auth check response\n", key);
    } else {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                   "Dropping notification %s received while waiting for the policy service\n", key);
    }
  }

  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
               "No answer came from policy service %s under __rpcs.%s%s%s - denying %s\n", params->policy, device_ns,
               dot, SSHNP_NS, client_atsign);
  policy_decision_free(decision);
  return 0;
}

typedef struct {
  atclient *worker;
  atclient *monitor;
  const sshnpd_params *params;
  const char *client_atsign;
  atclient_monitor_message message;
} monitor_check_io;

static int monitor_send(void *ctx, int64_t req_id) {
  monitor_check_io *io = ctx;
  return send_auth_check_request(io->worker, io->params, io->client_atsign, req_id);
}

bool policy_monitor_notification(const atclient_monitor_message *message, const char **from, const char **key,
                                 const char **value) {
  if (message->type != ATCLIENT_MONITOR_MESSAGE_TYPE_NOTIFICATION) {
    return false;
  }
  atclient_atnotification *notification = message->notification;
  if (!atclient_atnotification_is_key_initialized(notification) ||
      !atclient_atnotification_is_from_initialized(notification) ||
      !atclient_atnotification_is_decrypted_value_initialized(notification)) {
    return false;
  }
  *from = notification->from;
  *key = notification->key;
  *value = notification->decrypted_value;
  return true;
}

static int monitor_read(void *ctx, int64_t timeout_ms, const char **from, const char **key, const char **value) {
  monitor_check_io *io = ctx;
  atclient_monitor_message_free(&io->message);
  atclient_monitor_message_init(&io->message);
  atclient_monitor_set_read_timeout(io->monitor, (int)timeout_ms);
  const int read = atclient_monitor_read(io->monitor, io->worker, &io->message, NULL);
  atclient_monitor_set_read_timeout(io->monitor, MONITOR_READ_TIMEOUT_MS);
  if (read != 0) {
    return 1; // let the deadline decide; the main loop repairs the monitor
  }
  return policy_monitor_notification(&io->message, from, key, value) ? 0 : 1;
}

static int64_t new_req_id(void) {
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return (int64_t)tv.tv_sec * 1000000 + tv.tv_usec;
}

int policy_auth_check(atclient *worker, atclient *monitor, const sshnpd_params *params, const char *client_atsign,
                      int64_t (*now_ms)(void), sshnpd_policy_decision *decision) {
  monitor_check_io ctx = {.worker = worker, .monitor = monitor, .params = params, .client_atsign = client_atsign};
  atclient_monitor_message_init(&ctx.message);
  policy_check_io io = {.send = monitor_send,
                        .read = monitor_read,
                        .now_ms = now_ms,
                        .new_req_id = new_req_id,
                        .ctx = &ctx};
  int ret = policy_run_check(&io, params, client_atsign, decision);
  atclient_monitor_message_free(&ctx.message);
  return ret;
}

void policy_send_heartbeat(atclient *worker, const sshnpd_params *params, const char *ping_response) {
  static time_t last_sent = 0;

  if (params->policy == NULL || ping_response == NULL) {
    return;
  }
  time_t now = time(NULL);
  if (last_sent != 0 && now - last_sent < POLICY_HEARTBEAT_SECONDS) {
    return;
  }
  last_sent = now;

  atclient_atkey key;
  if (policy_report_atkey(&key, params) != 0) {
    return;
  }

  atclient_notify_params notify_params;
  atclient_notify_params_init(&notify_params);
  if (atclient_notify_params_set_atkey(&notify_params, &key) == 0 &&
      atclient_notify_params_set_operation(&notify_params, ATCLIENT_NOTIFY_OPERATION_UPDATE) == 0 &&
      atclient_notify_params_set_value(&notify_params, ping_response) == 0 &&
      atclient_notify_params_set_notification_expiry(&notify_params, POLICY_HEARTBEAT_SECONDS * 1000) == 0) {
    if (atclient_notify(worker, &notify_params, NULL) == 0) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_DEBUG, "Sent device heartbeat to policy service %s\n",
                   params->policy);
    } else {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN, "Failed to send device heartbeat to policy service %s\n",
                   params->policy);
    }
  }
  atclient_notify_params_free(&notify_params);
  atclient_atkey_free(&key);
}
