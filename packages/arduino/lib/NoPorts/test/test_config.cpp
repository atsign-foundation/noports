// Given an Arduino daemon for device "pump" with policy service @policy: the
// configuration noports_config_init gives it, and what it logs at start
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
  noports_policy_names_line(line, sizeof(line), cfg.device_name, cfg.narrow_enrollment);
  bool ok = strcmp(line, expected) == 0;
  if (!ok) {
    printf("  line is [%s], expected [%s]\n", line, expected);
  }
  return ok;
}

static bool asks_under(const NoPortsConfig &cfg, const char *expected) {
  char ns[64];
  noports_policy_ask_namespace(ns, sizeof(ns), cfg.device_name, cfg.narrow_enrollment);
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
  bool wide = !cfg.narrow_enrollment && asks_under(cfg, "sshnp") &&
              names_line_is(cfg, "The enrollment is taken as wide, as narrow_enrollment is not set: policy checks ask "
                                 "under __rpcs.sshnp");
  cfg.narrow_enrollment = true;
  bool narrow = asks_under(cfg, "pump.sshnp") &&
                names_line_is(cfg, "The enrollment is narrow, as narrow_enrollment sets: policy checks ask under "
                                   "__rpcs.pump.sshnp");
  check(wide && narrow,
        "39 The Arduino daemon takes its enrollment as wide unless its configuration sets \"narrow_enrollment\"");
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
