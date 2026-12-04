// Given an Arduino daemon for device "pump" with policy service @policy: where
// its policy checks ask and what it logs at start, as the daemon passes
// narrow (false) to the rules
#include "noports/noports_config.h"
#include <stdio.h>

static int failures = 0;

static void check(bool ok, const char *what) {
  if (!ok) {
    printf("FAIL: %s\n", what);
    failures++;
  } else {
    printf("ok: %s\n", what);
  }
}

static bool names_line_is(const NoPortsConfig &cfg, const char *expected) {
  char line[256];
  noports_policy_names_line(line, sizeof(line), cfg.device_name, false);
  bool ok = strcmp(line, expected) == 0;
  if (!ok) {
    printf("  line is [%s], expected [%s]\n", line, expected);
  }
  return ok;
}

static bool asks_under(const NoPortsConfig &cfg, const char *expected) {
  char ns[64];
  noports_policy_ask_namespace(ns, sizeof(ns), cfg.device_name, false);
  bool ok = strcmp(ns, expected) == 0;
  if (!ok) {
    printf("  asks under [%s], expected [%s]\n", ns, expected);
  }
  return ok;
}

int main() {
  NoPortsConfig cfg;
  memset(&cfg, 0xff, sizeof(cfg));
  noports_config_init(&cfg);
  cfg.device_name = "pump";
  cfg.policy_atsign = "@policy";
  bool wide = asks_under(cfg, "sshnp") &&
              names_line_is(cfg, "This daemon uses the key names every device shares, whatever its enrollment "
                                 "holds: policy checks ask under __rpcs.sshnp");
  check(wide, "39 The Arduino daemon is a wide daemon whatever its enrollment holds");
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
