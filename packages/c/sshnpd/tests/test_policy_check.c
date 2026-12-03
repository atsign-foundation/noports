// Given daemon @d with policy service @p, and client @c asking: the policy
// check's ask, the answers it takes and when it gives up
#include <atclient/atkey.h>
#include <atlogger/atlogger.h>
#include <sshnpd/params.h>
#include <sshnpd/policy.h>
#include <sshnpd/policy_limits.h>
#include <stdio.h>
#include <stdlib.h>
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

#define MAX_SENDS 4
#define MAX_ANSWERS 4
#define MAX_READS 1000
#define FIRST_REQ_ID 1001

typedef struct {
  int64_t at_ms;
  const char *from;
  char key[128];
  char value[256];
} answer;

typedef struct {
  int64_t now;
  int64_t next_req_id;
  int fail_send;
  int sends;
  int64_t sent_ids[MAX_SENDS];
  char sent_keys[MAX_SENDS][128];
  answer answers[MAX_ANSWERS];
  size_t answers_len;
  size_t answers_read;
  int reads;
} fake_policy;

static fake_policy fake;

static int64_t fake_now(void) { return fake.now; }

static int64_t fake_req_id(void) { return fake.next_req_id++; }

static int fake_send(void *ctx, int64_t req_id) {
  const sshnpd_params *params = ctx;
  if (fake.sends >= MAX_SENDS) {
    printf("FAIL: the check asked %d times\n", fake.sends + 1);
    exit(1);
  }
  fake.sent_ids[fake.sends] = req_id;
  atclient_atkey key;
  char *str = NULL;
  if (policy_ask_atkey(&key, params, req_id) == 0 && atclient_atkey_to_string(&key, &str) == 0) {
    snprintf(fake.sent_keys[fake.sends], sizeof(fake.sent_keys[0]), "%s", str);
  }
  free(str);
  atclient_atkey_free(&key);
  fake.sends++;
  return fake.sends == fake.fail_send ? 1 : 0;
}

static int fake_read(void *ctx, int64_t timeout_ms, const char **from, const char **key, const char **value) {
  (void)ctx;
  if (++fake.reads > MAX_READS) {
    printf("FAIL: the check never ended\n");
    exit(1);
  }
  if (fake.answers_read < fake.answers_len && fake.answers[fake.answers_read].at_ms <= fake.now + timeout_ms) {
    answer *a = &fake.answers[fake.answers_read++];
    if (a->at_ms > fake.now) {
      fake.now = a->at_ms;
    }
    *from = a->from;
    *key = a->key;
    *value = a->value;
    return 0;
  }
  fake.now += timeout_ms;
  return 1;
}

static void fake_init(void) {
  memset(&fake, 0, sizeof(fake));
  fake.next_req_id = FIRST_REQ_ID;
}

static void fake_answer(int64_t at_ms, const char *from, const char *type, const char *ns, int64_t req_id,
                        const char *resp_type, bool authorized) {
  answer *a = &fake.answers[fake.answers_len++];
  a->at_ms = at_ms;
  a->from = from;
  snprintf(a->key, sizeof(a->key), "@d:%s.%lld.auth_checks.__rpcs.%ssshnp%s", type, (long long)req_id, ns, from);
  snprintf(a->value, sizeof(a->value),
           "{\"reqId\":%lld,\"respType\":\"%s\",\"payload\":{\"authorized\":%s,\"permitOpen\":[\"*:*\"]}}",
           (long long)req_id, resp_type, authorized ? "true" : "false");
}

static char log_text[8192];

typedef struct {
  int result;
  bool authorized;
} check_outcome;

static check_outcome run_check(const char *device) {
  sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  params.atsign = "@d";
  params.policy = "@p";
  params.device = (char *)device;
  policy_check_io io = {
      .send = fake_send, .read = fake_read, .now_ms = fake_now, .new_req_id = fake_req_id, .ctx = &params};

  FILE *log = tmpfile();
  if (log == NULL) {
    printf("Failed to open a log file\n");
    exit(1);
  }
  atlogger_set_logging_stream(log);
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_INFO);
  sshnpd_policy_decision decision;
  check_outcome outcome;
  outcome.result = policy_run_check(&io, &params, "@c", &decision);
  outcome.authorized = decision.authorized;
  policy_decision_free(&decision);
  atlogger_set_logging_stream(stdout);
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_NONE);
  rewind(log);
  size_t n = fread(log_text, 1, sizeof(log_text) - 1, log);
  log_text[n] = '\0';
  fclose(log);
  return outcome;
}

// Whether one line of the check's log is at level ("WARN" or "INFO") and
// holds text
static bool logged(const char *level, const char *text) {
  char tag[16];
  snprintf(tag, sizeof(tag), "[%s]", level);
  for (const char *line = log_text; *line != '\0';) {
    const char *end = strchr(line, '\n');
    size_t len = end != NULL ? (size_t)(end - line) : strlen(line);
    char buf[512];
    snprintf(buf, sizeof(buf), "%.*s", (int)len, line);
    if (strstr(buf, tag) != NULL && strstr(buf, text) != NULL) {
      return true;
    }
    line += len + (end != NULL ? 1 : 0);
  }
  printf("  log has no %s line holding [%s]:\n%s\n", level, text, log_text);
  return false;
}

static bool atkey_is(int made, atclient_atkey *key, const char *expected) {
  char *str = NULL;
  bool ok = made == 0 && atclient_atkey_to_string(key, &str) == 0 && strcmp(str, expected) == 0;
  if (!ok) {
    printf("  key is [%s], expected [%s]\n", str == NULL ? "(none)" : str, expected);
  }
  free(str);
  atclient_atkey_free(key);
  return ok;
}

static bool sent_one_ask(const char *expected) {
  bool ok = fake.sends == 1 && strcmp(fake.sent_keys[0], expected) == 0;
  if (!ok) {
    printf("  %d ask(s), the first [%s], expected one [%s]\n", fake.sends, fake.sent_keys[0], expected);
  }
  return ok;
}

static void params_for(sshnpd_params *params, const char *device) {
  apply_default_values_to_sshnpd_params(params);
  params->atsign = "@d";
  params->policy = "@p";
  params->device = (char *)device;
}

static void test_device_named_keys(void) {
  sshnpd_params params;
  params_for(&params, "pump");
  atclient_atkey key;
  bool report = atkey_is(policy_report_atkey(&key, &params), &key, "@p:report.pump.devices.policy.sshnp@d");
  fake_init();
  fake_answer(500, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  check_outcome outcome = run_check("pump");
  bool ask = outcome.result == 0 && outcome.authorized &&
             sent_one_ask("@p:request.1001.auth_checks.__rpcs.pump.sshnp@d");
  check(report && ask, "7 A narrow daemon uses key names that carry its device's name");
}

static void test_one_ask_then_refuses(void) {
  fake_init();
  check_outcome outcome = run_check("pump");
  check(outcome.result == 0 && !outcome.authorized && sent_one_ask("@p:request.1001.auth_checks.__rpcs.pump.sshnp@d") &&
            fake.now == POLICY_WAIT_MS &&
            logged("WARN", "No answer came from policy service @p under __rpcs.pump.sshnp - denying @c"),
        "16 A narrow daemon behind an older policy service refuses its clients, and says why");
}

static void test_answers_to_its_own_id(void) {
  fake_init();
  fake_answer(1000, "@other", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(2000, "@p", "success", "pump.", FIRST_REQ_ID - 1, "success", true);
  fake_answer(3000, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(3100, "@p", "nack", "pump.", FIRST_REQ_ID, "nack", false);
  check_outcome decided = run_check("pump");
  bool first_decides = decided.result == 0 && decided.authorized && fake.answers_read == 3 && fake.now == 3000;

  fake_init();
  fake_answer(1000, "@other", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(2000, "@p", "success", "pump.", FIRST_REQ_ID - 1, "success", true);
  check_outcome others = run_check("pump");
  bool others_decide_nothing =
      others.result == 0 && !others.authorized && fake.answers_read == 2 && fake.now == POLICY_WAIT_MS;

  sshnpd_params params;
  memset(&params, 0, sizeof(params));
  params.policy = "@p";
  atclient_atnotification repeat;
  memset(&repeat, 0, sizeof(repeat));
  repeat.from = "@p";
  repeat.key = "@d:nack.1001.auth_checks.__rpcs.pump.sshnp@p";
  bool repeat_ignored = policy_is_policy_service_message(&repeat, &params);

  check(first_decides && others_decide_nothing && repeat_ignored,
        "34 Only the policy Atsign's answer to a check's own request id decides it");
}

static void test_ack_restarts_the_wait(void) {
  fake_init();
  fake_answer(8000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  check_outcome acked = run_check("pump");
  check(acked.result == 0 && !acked.authorized && fake.now == 8000 + POLICY_WAIT_MS &&
            logged("INFO", "Policy service @p acknowledged the auth check for @c"),
        "when the policy service acknowledges a check, then the check waits 10 seconds from the acknowledgement");

  fake_init();
  fake_answer(9000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(18000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(27000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  check_outcome capped = run_check("pump");
  check(capped.result == 0 && !capped.authorized && fake.answers_read == 3 && fake.now == POLICY_WAIT_CAP_MS,
        "when @policy keeps acknowledging a check without deciding, then the daemon denies it no later than 30 "
        "seconds after first asking");

  fake_init();
  fake_answer(8000, "@other", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  check_outcome forged = run_check("pump");
  check(forged.result == 0 && !forged.authorized && fake.now == POLICY_WAIT_MS,
        "an acknowledgement from any Atsign but the policy Atsign does not restart the wait");
}

static void test_ask_unsent(void) {
  fake_init();
  fake.fail_send = 1;
  check_outcome outcome = run_check("pump");
  check(outcome.result != 0 && !outcome.authorized && fake.sends == 1 && fake.reads == 0 &&
            logged("WARN", "Could not ask policy service @p about @c under __rpcs.pump.sshnp - denying @c"),
        "when the ask cannot be sent, then the check fails at once, naming where it could not ask");
}

static void test_uses_shared_names(void) {
  const char *keeps[] = {"a.b",      "__e",        "__rpcs",    "policy",
                         "POLICY",   "logging",    "relays",    "session_mutexes",
                         "profiles", "cached_pks", "policy_v2", "heartbeat"};
  const char *named[] = {"pump", "default", "policyx", "_e", "e__", "relay", "heartbeats", "policy_v3"};
  bool predicate = true;
  for (size_t i = 0; i < sizeof(keeps) / sizeof(keeps[0]); i++) {
    if (!sshnpd_device_uses_shared_names(keeps[i])) {
      printf("  %s does not use the shared names\n", keeps[i]);
      predicate = false;
    }
  }
  for (size_t i = 0; i < sizeof(named) / sizeof(named[0]); i++) {
    if (sshnpd_device_uses_shared_names(named[i])) {
      printf("  %s uses the shared names\n", named[i]);
      predicate = false;
    }
  }

  fake_init();
  check_outcome outcome = run_check("relays");
  bool one_ask = outcome.result == 0 && !outcome.authorized &&
                 sent_one_ask("@p:request.1001.auth_checks.__rpcs.sshnp@d") && fake.now == POLICY_WAIT_MS &&
                 logged("WARN", "No answer came from policy service @p under __rpcs.sshnp - denying @c");

  sshnpd_params params;
  params_for(&params, "relays");
  atclient_atkey key;
  bool report = atkey_is(policy_report_atkey(&key, &params), &key, "@p:relays.devices.policy.sshnp@d");

  check(predicate && one_ask && report,
        "29 A daemon whose device name enrolling refuses never names a key or a lock for its device");
}

int main(void) {
  test_device_named_keys();
  test_one_ask_then_refuses();
  test_answers_to_its_own_id();
  test_ack_restarts_the_wait();
  test_ask_unsent();
  test_uses_shared_names();
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
