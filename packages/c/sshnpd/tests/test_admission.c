// Given daemon @d for device "pump", with a policy service @p: how the daemon
// admits a notification before any handler runs
#include <sshnpd/daemon.h>
#include <sshnpd/sshnpd.h>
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

static enum sshnpd_admission from_caller(const char *key, const char *from) {
  enum notification_key kind = sshnpd_notification_kind(key, "@d", "pump", from);
  return sshnpd_admission_of(kind, false, true, true);
}

int main(void) {
  const char *not_requests[][2] = {
      {"@d:ack.1.auth_checks.__rpcs.pump.sshnp@p", "@p"},
      {"@d:ack.1.auth_checks.__rpcs.pump.sshnp@c", "@c"},
      {"@d:x.ping.pump.sshnp@c", "@c"},
      {"@d:pump.sshnp@c", "@c"},
  };
  bool none_checked = true;
  for (size_t i = 0; i < sizeof(not_requests) / sizeof(not_requests[0]); i++) {
    if (from_caller(not_requests[i][0], not_requests[i][1]) != SSHNPD_IGNORE) {
      printf("FAIL: %s reaches the auth gate\n", not_requests[i][0]);
      none_checked = false;
    }
  }
  check(none_checked, "13 A daemon sends no auth check for a message that is not a request");

  check(from_caller("@d:ping.pump.sshnp@c", "@c") == SSHNPD_POLICY_CHECK,
        "a request from a caller who is not a manager gets an auth check");
  check(sshnpd_admission_of(NK_PING, true, true, true) == SSHNPD_ACCEPT,
        "a manager's request is accepted without an auth check");
  check(sshnpd_admission_of(NK_NONE, true, true, true) == SSHNPD_IGNORE,
        "a manager's message that is not a request is ignored");
  check(sshnpd_admission_of(NK_PING, false, false, true) == SSHNPD_REJECT,
        "a request from anyone else is rejected with no policy service");
  check(sshnpd_admission_of(NK_PING, false, true, false) == SSHNPD_REJECT,
        "a request with no sender is rejected");

  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
