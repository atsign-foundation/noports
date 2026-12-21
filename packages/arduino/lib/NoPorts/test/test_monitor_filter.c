// Given an Arduino daemon for device iot: the regex its monitor subscribes
// with, in policy mode and in manager mode. With --print it prints both
// regexes instead, policy mode first, for monitor_filter_regexp_check.dart.
#include "noports/noports_monitor_filter.h"
#include <stdio.h>
#include <string.h>

static int failures = 0;

static void check(bool ok, const char *what) {
  if (!ok) {
    printf("FAIL: %s\n", what);
    failures++;
  } else {
    printf("ok: %s\n", what);
  }
}

static void test_policy_mode(void) {
  char out[160];
  int n = noports_monitor_filter(out, sizeof(out), "iot", "sshnp", true);
  check(n == (int)strlen(out) &&
            strcmp(out, "(^iot|\\.iot)\\.sshnp@|(success|error|ack|nack)\\.\\d+\\.auth_checks\\.__rpcs") == 0,
        "given a daemon for iot with a policy Atsign, when it builds its monitor filter, then the filter is "
        "(^iot|\\.iot)\\.sshnp@|(success|error|ack|nack)\\.\\d+\\.auth_checks\\.__rpcs");
}

static void test_manager_mode(void) {
  char out[160];
  int n = noports_monitor_filter(out, sizeof(out), "iot", "sshnp", false);
  check(n == (int)strlen(out) && strcmp(out, "(^iot|\\.iot)\\.sshnp@") == 0,
        "given a daemon for iot with no policy Atsign, when it builds its monitor filter, then the filter is "
        "(^iot|\\.iot)\\.sshnp@");
}

static void test_size_query(void) {
  char out[160];
  int needed = noports_monitor_filter(NULL, 0, "iot", "sshnp", true);
  int written = noports_monitor_filter(out, (size_t)needed + 1, "iot", "sshnp", true);
  check(needed > 0 && written == needed && (int)strlen(out) == needed,
        "given no buffer, when the filter is built, then it returns the length the daemon allocates for");
}

static void test_short_buffer(void) {
  char out[8];
  int needed = noports_monitor_filter(out, sizeof(out), "iot", "sshnp", false);
  check(needed == (int)strlen("(^iot|\\.iot)\\.sshnp@") && strlen(out) == sizeof(out) - 1,
        "given a buffer too short, when the filter is built, then it is cut and terminated and the full length "
        "is returned");
}

static void test_missing_input(void) {
  char out[160];
  check(noports_monitor_filter(out, sizeof(out), NULL, "sshnp", true) == -1 &&
            noports_monitor_filter(out, sizeof(out), "iot", NULL, false) == -1,
        "given no device name or no namespace, when the filter is built, then it refuses");
}

static int print_filters(void) {
  char out[160];
  if (noports_monitor_filter(out, sizeof(out), "iot", "sshnp", true) < 0) return 1;
  printf("%s\n", out);
  if (noports_monitor_filter(out, sizeof(out), "iot", "sshnp", false) < 0) return 1;
  printf("%s\n", out);
  return 0;
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "--print") == 0) {
    return print_filters();
  }
  test_policy_mode();
  test_manager_mode();
  test_size_query();
  test_short_buffer();
  test_missing_input();
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
