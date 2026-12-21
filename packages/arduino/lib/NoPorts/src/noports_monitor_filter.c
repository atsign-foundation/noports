#include "noports/noports_monitor_filter.h"

#include <stdio.h>

#define REQUESTS "(^%s|\\.%s)\\.%s@"
#define RPC_ANSWERS "(success|error|ack|nack)\\.\\d+\\." NOPORTS_POLICY_DOMAIN_NS "\\.__rpcs"

int noports_monitor_filter(char *out, size_t out_len, const char *device_name, const char *ns,
                           bool policy_mode) {
  if (device_name == NULL || ns == NULL) {
    return -1;
  }
  if (policy_mode) {
    return snprintf(out, out_len, REQUESTS "|" RPC_ANSWERS, device_name, device_name, ns);
  }
  return snprintf(out, out_len, REQUESTS, device_name, device_name, ns);
}
