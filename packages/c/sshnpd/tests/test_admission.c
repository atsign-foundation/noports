// Given daemon @d for device "pump", managed by @manager, with policy service
// @p: how the daemon admits a notification before any handler runs
#include <sshnpd/daemon.h>
#include <sshnpd/params.h>
#include <sshnpd/policy.h>
#include <sshnpd/policy_limits.h>
#include <sshnpd/sshnpd.h>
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

static int64_t fake_now_ms = 0;

static int64_t fake_clock(void) { return fake_now_ms; }

// The policy service as the daemon sees it: counts the checks it is asked
// for, and allows or denies as told
typedef struct {
  int calls;
  bool authorized;
} fake_policy;

static int fake_check(void *ctx, const char *client_atsign, sshnpd_policy_decision *decision) {
  (void)client_atsign;
  fake_policy *policy = ctx;
  policy->calls++;
  memset(decision, 0, sizeof(*decision));
  decision->authorized = policy->authorized;
  return 0;
}

typedef struct {
  sshnpd_params params;
  char *managers[1];
  policy_cache cache;
  policy_throttle throttle;
  fake_policy policy;
} daemon_state;

static void daemon_init(daemon_state *d, bool with_policy, size_t cache_size) {
  apply_default_values_to_sshnpd_params(&d->params);
  d->managers[0] = "@manager";
  d->params.manager_list = d->managers;
  d->params.manager_list_len = 1;
  d->params.device = "pump";
  d->params.policy = with_policy ? "@p" : NULL;
  policy_cache_init(&d->cache, cache_size);
  policy_throttle_init(&d->throttle);
  d->policy.calls = 0;
  d->policy.authorized = true;
}

static void daemon_free(daemon_state *d) { policy_cache_free(&d->cache); }

static sshnpd_admit_result admit_kind(daemon_state *d, enum notification_key kind, const char *from) {
  sshnpd_policy_decision decision;
  memset(&decision, 0, sizeof(decision));
  sshnpd_admit_result result =
      sshnpd_admit(&d->params, kind, from, &d->cache, &d->throttle, fake_clock, fake_check, &d->policy, &decision);
  policy_decision_free(&decision);
  return result;
}

static sshnpd_admit_result admit_key(daemon_state *d, const char *key, const char *from) {
  return admit_kind(d, sshnpd_notification_kind(key, "@d", "pump", from), from);
}

int main(void) {
  daemon_state d;

  daemon_init(&d, true, POLICY_CACHE_DEFAULT_SIZE);
  const char *not_requests[][2] = {
      {"@d:ack.1.auth_checks.__rpcs.pump.sshnp@p", "@p"},
      {"@d:ack.1.auth_checks.__rpcs.pump.sshnp@c", "@c"},
      {"@d:x.ping.pump.sshnp@c", "@c"},
      {"@d:pump.sshnp@c", "@c"},
      {"@d:.pump.sshnp@c", "@c"},
      {"@d:ack.1.auth_checks.__rpcs.sshnp@p", "@p"},
  };
  bool all_ignored = true;
  for (size_t i = 0; i < sizeof(not_requests) / sizeof(not_requests[0]); i++) {
    if (admit_key(&d, not_requests[i][0], not_requests[i][1]) != SSHNPD_ADMIT_IGNORE) {
      printf("FAIL: %s is not ignored\n", not_requests[i][0]);
      all_ignored = false;
    }
  }
  check(all_ignored && d.policy.calls == 0, "13 A daemon sends no policy check for a message that is not a request");

  daemon_free(&d);
  daemon_init(&d, true, POLICY_CACHE_DEFAULT_SIZE);
  check(admit_key(&d, "@d:heartbeat.pump.sshnp@c", "@c") == SSHNPD_ADMIT_IGNORE && d.policy.calls == 0,
        "a single-label type the daemon does not handle gets no auth check");

  daemon_free(&d);
  daemon_init(&d, true, POLICY_CACHE_DEFAULT_SIZE);
  check(admit_key(&d, "@d:ping.pump.sshnp@c", "@c") == SSHNPD_ADMIT_POLICY && d.policy.calls == 1,
        "a request from a caller who is not a manager is admitted once the policy service allows it");

  daemon_free(&d);
  daemon_init(&d, true, POLICY_CACHE_DEFAULT_SIZE);
  d.policy.authorized = false;
  check(admit_key(&d, "@d:ping.pump.sshnp@c", "@c") == SSHNPD_ADMIT_DENY && d.policy.calls == 1,
        "a request the policy service refuses is denied");

  daemon_free(&d);
  daemon_init(&d, true, 0);
  admit_key(&d, "@d:ping.pump.sshnp@c", "@c");
  check(admit_key(&d, "@d:ping.pump.sshnp@c", "@c") == SSHNPD_ADMIT_THROTTLED && d.policy.calls == 1,
        "a second request too soon after its policy check is throttled");

  daemon_free(&d);
  daemon_init(&d, true, POLICY_CACHE_DEFAULT_SIZE);
  check(admit_key(&d, "@d:ping.pump.sshnp@manager", "@manager") == SSHNPD_ADMIT_MANAGER && d.policy.calls == 0,
        "a manager's request is admitted without an auth check");
  check(admit_key(&d, "@d:heartbeat.pump.sshnp@manager", "@manager") == SSHNPD_ADMIT_IGNORE,
        "a manager's message that is not a request is ignored");

  daemon_free(&d);
  daemon_init(&d, false, POLICY_CACHE_DEFAULT_SIZE);
  check(admit_key(&d, "@d:ping.pump.sshnp@c", "@c") == SSHNPD_ADMIT_REJECT && d.policy.calls == 0,
        "a request from anyone else is rejected with no policy service");

  daemon_free(&d);
  daemon_init(&d, true, POLICY_CACHE_DEFAULT_SIZE);
  check(admit_kind(&d, NK_PING, NULL) == SSHNPD_ADMIT_REJECT && d.policy.calls == 0,
        "a request with no sender is rejected without an auth check");

  daemon_free(&d);

  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
