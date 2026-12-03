#ifndef NOPORTS_MONITOR_FILTER_H
#define NOPORTS_MONITOR_FILTER_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// The AtRpc domain of the policy service's auth checks
#define NOPORTS_POLICY_DOMAIN_NS "auth_checks"

// Writes the regex the daemon's monitor subscribes with, snprintf-style: it
// selects requests to this device under namespace ns, and in policy mode also
// the policy service's AtRpc answers, with or without the namespace suffix.
// Returns the length the regex needs without its NUL, or -1 when device_name
// or ns is NULL.
int noports_monitor_filter(char *out, size_t out_len, const char *device_name, const char *ns,
                           bool policy_mode);

#ifdef __cplusplus
}
#endif

#endif
