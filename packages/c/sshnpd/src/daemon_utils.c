#include <atchops/aes.h>
#include <atchops/iv.h>
#include <atchops/rsa.h>
#include <atchops/rsa_key.h>
#include <atchops/sha.h>
#include <atclient/atclient.h>
#include <atclient/atclient_utils.h>
#include <atclient/atkey.h>
#include <atclient/atkeys.h>
#include <atclient/atkeys_file.h>
#include <atclient/connection.h>
#include <atclient/connection_hooks.h>
#include <atclient/json.h>
#include <atclient/monitor.h>
#include <atclient/notify.h>
#include <atclient/string_utils.h>
#include <atlogger/atlogger.h>
#include <libgen.h>
#include <mbedtls/psa_util.h>
#include <sshnpd/daemon.h>
#include <sshnpd/file_utils.h>
#include <sshnpd/handler_commons.h>
#include <sshnpd/run_srv_process.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define LOGGER_TAG "daemon"

int set_worker_hooks() {
  atclient_connection_hooks_enable(&worker.atserver_connection);
  return atclient_connection_hooks_set(&worker.atserver_connection, ATCLIENT_CONNECTION_HOOK_TYPE_PRE_WRITE,
                                       reconnect_atclient);
}

int reconnect_atclient() {
  char *TAG = "reconnect";
  int ret = 0;

  if (!atclient_is_connected(&worker)) {
    atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Worker client is not connected, attempting to reconnect:\n");
    ret = atclient_pkam_authenticate(&worker, params.atsign, &atkeys, &worker_options, NULL);

    if (ret != 0) {
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to reconnect to the atServer.\n");
      goto exit;
    }

    atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Reconnected to the atServer!\n");
    ret = set_worker_hooks();

    if (ret != 0) {
      atlogger_log(TAG, ATLOGGER_LOGGING_LEVEL_ERROR, "Failed to set worker hooks for the atServer.\n");
    }
  }

exit:
  return ret;
}

unsigned sshnpd_reconnect_delay_s(unsigned attempts) {
  // 1, 2, 4, 8, ... doubling with each attempt until the cap, which bounds
  // the loop for any count
  unsigned delay_s = attempts == 0 ? 0 : 1;
  while (attempts > 1 && delay_s < MONITOR_RECONNECT_MAX_DELAY_S) {
    delay_s *= 2;
    attempts--;
  }
  return delay_s < MONITOR_RECONNECT_MAX_DELAY_S ? delay_s : MONITOR_RECONNECT_MAX_DELAY_S;
}

// Monitor reconnect attempts since the monitor last delivered anything, and
// when (sshnpd_monotonic_ms) the next may be made. The main loop waits out
// the pause a second at a time, keeping its other duties running, rather
// than sleeping here.
static unsigned monitor_reconnect_attempts = 0;
static long monitor_reconnect_not_before_ms = 0;

bool monitor_reconnect_due(long now_ms) { return now_ms - monitor_reconnect_not_before_ms >= 0; }

void monitor_connection_alive(void) { monitor_reconnect_attempts = 0; }

int sshnpd_connect_at_startup(const char *what, int (*connect)(bool *refused), void (*wait_a_second)(void)) {
  int ret = 1;
  unsigned attempts = 0;
  while (should_run) {
    bool refused = false;
    ret = connect(&refused);
    if (attempts < UINT_MAX) {
      attempts++;
    }
    if (ret == 0) {
      if (attempts > 1) {
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Connected the %s to the atServer on attempt %u.\n", what,
                     attempts);
      }
      return 0;
    }
    if (refused) {
      atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR,
                   "The atServer refused to authenticate the %s (error %d), so the daemon won't try again\n", what,
                   ret);
      return ret;
    }
    if (!should_run) {
      break;
    }
    unsigned delay_s = sshnpd_reconnect_delay_s(attempts);
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR,
                 "Failed to connect the %s to the atServer (attempt %u, error %d), trying again in %u second%s...\n",
                 what, attempts, ret, delay_s, delay_s == 1 ? "" : "s");
    for (unsigned waited_s = 0; waited_s < delay_s && should_run; waited_s++) {
      wait_a_second();
    }
  }
  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Stopped connecting the %s to the atServer: shutting down\n",
               what);
  return ret;
}

int reconnect_monitor() {
  if (monitor_reconnect_attempts < UINT_MAX) {
    monitor_reconnect_attempts++;
  }
  // The pause before the attempt after this one is set now, whatever becomes
  // of this one: an atServer that accepts the connection and drops it at
  // once sends the loop straight back here through a failed read, and would
  // otherwise be redialled, with a TLS handshake, every iteration
  unsigned next_delay_s = sshnpd_reconnect_delay_s(monitor_reconnect_attempts);
  monitor_reconnect_not_before_ms = sshnpd_monotonic_ms() + (long)next_delay_s * 1000;

  atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR,
               "Seems the monitor connection is down, trying to reconnect (attempt %u)\n", monitor_reconnect_attempts);

  int ret = atclient_monitor_pkam_authenticate(&monitor_ctx, params.atsign, &atkeys, &monitor_options);
  if (ret != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR,
                 "Monitor connection failed to reconnect (attempt %u), trying again in %u second%s...\n",
                 monitor_reconnect_attempts, next_delay_s, next_delay_s == 1 ? "" : "s");
    return ret;
  }

  ret = atclient_monitor_start(&monitor_ctx, regex);
  if (ret != 0) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_ERROR,
                 "Monitor verb failed to restart (attempt %u), trying again in %u second%s...\n",
                 monitor_reconnect_attempts, next_delay_s, next_delay_s == 1 ? "" : "s");
    return ret;
  }

  if (monitor_reconnect_attempts > 1) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Reconnected the monitor connection on attempt %u.\n",
                 monitor_reconnect_attempts);
  } else {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_INFO, "Reconnected the monitor connection.\n");
  }
  return 0;
}

void free_atclient_without_disconnect(atclient *atclient) {
  if (atclient_is_atsign_initialized(atclient)) {
    atclient_unset_atsign(atclient);
  }
  atclient_connection *conn = &atclient->atserver_connection;

  if (atclient_connection_hooks_is_enabled(conn)) {
    atclient_connection_hooks_disable(conn);
  }
  free(conn->host);
  // clear the pointer and its initialized flag so a later atclient_free
  // cannot double-free it
  conn->host = NULL;
  conn->_is_host_initialized = false;

  // commented until https://github.com/atsign-foundation/at_c/issues/555
  // has been addressed
  // atclient_tls_socket_free(&conn->_socket);
}

size_t sshnpd_next_timeout_counter(int read_ret, enum atclient_monitor_message_type type, size_t counter) {
  size_t next = read_ret != 0 ? MONITOR_RECONNECT_COUNTER : counter;
  switch (type) {
  case ATCLIENT_MONITOR_MESSAGE_TYPE_EMPTY:
    return next + 1;
  case ATCLIENT_MONITOR_MESSAGE_TYPE_NOTIFICATION:
  case ATCLIENT_MONITOR_MESSAGE_TYPE_DATA_RESPONSE:
  case ATCLIENT_MONITOR_MESSAGE_TYPE_ERROR_RESPONSE:
  case ATCLIENT_MONITOR_ERROR_DECRYPT_NOTIFICATION:
    return 0;
  default:
    return next;
  }
}

enum notification_key sshnpd_notification_kind(const char *key, const char *to, const char *device, const char *from) {
  if (key == NULL || to == NULL || device == NULL || from == NULL) {
    return NK_NONE;
  }
  char tail[strlen(device) + strlen(SSHNP_NS) + strlen(from) + 3];
  snprintf(tail, sizeof(tail), ".%s.%s%s", device, SSHNP_NS, from);
  const char *tail_start = strstr(key, tail);
  size_t head_len = strlen(to);
  if (tail_start == NULL || (size_t)(tail_start - key) <= head_len || strncmp(key, to, head_len) != 0) {
    return NK_NONE;
  }
  const char *name = key + head_len + 1;
  size_t name_len = (size_t)(tail_start - name);
#ifdef SSHNPD_ENABLE_TESTING_SHUTDOWN_NOTIFICATION
  int keys_length = NOTIFICATION_KEYS_LEN + 1;
#else
  int keys_length = NOTIFICATION_KEYS_LEN;
#endif
  for (int i = 1; i < keys_length; i++) {
    if (strlen(notification_key_map[i].str) == name_len && strncmp(name, notification_key_map[i].str, name_len) == 0) {
      return notification_key_map[i].key;
    }
  }
  return NK_NONE;
}

sshnpd_admit_result sshnpd_admit(const sshnpd_params *params, enum notification_key kind, const char *from,
                                 policy_cache *cache, policy_throttle *throttle, int64_t (*now_ms)(void),
                                 policy_check_fn check, void *check_ctx, sshnpd_policy_decision *decision) {
  if (kind == NK_NONE) {
    return SSHNPD_ADMIT_IGNORE;
  }
  if (is_manager_atsign(params, from)) {
    return SSHNPD_ADMIT_MANAGER;
  }
  if (params->policy == NULL || from == NULL) {
    return SSHNPD_ADMIT_REJECT;
  }
  switch (policy_gate(cache, throttle, from, kind, now_ms, check, check_ctx, decision)) {
  case POLICY_GATE_ALLOW:
    return SSHNPD_ADMIT_POLICY;
  case POLICY_GATE_DROP:
    return SSHNPD_ADMIT_THROTTLED;
  default:
    return SSHNPD_ADMIT_DENY;
  }
}
