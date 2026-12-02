// Given daemon @d with policy service @p, and client @c asking: the policy
// check's asks, the answers it takes and when it gives up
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
  bool sent_device_named[MAX_SENDS];
  int64_t sent_at[MAX_SENDS];
  answer answers[MAX_ANSWERS];
  size_t answers_len;
  size_t answers_read;
  int reads;
} fake_policy;

static fake_policy fake;

static int64_t fake_now(void) { return fake.now; }

static int64_t fake_req_id(void) { return fake.next_req_id++; }

static int fake_send(void *ctx, int64_t req_id, bool device_named) {
  (void)ctx;
  if (fake.sends >= MAX_SENDS) {
    printf("FAIL: the check asked %d times\n", fake.sends + 1);
    exit(1);
  }
  fake.sent_ids[fake.sends] = req_id;
  fake.sent_device_named[fake.sends] = device_named;
  fake.sent_at[fake.sends] = fake.now;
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
      .send = fake_send, .read = fake_read, .now_ms = fake_now, .new_req_id = fake_req_id, .ctx = NULL};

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

static void test_device_named_keys(void) {
  sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  params.atsign = "@d";
  params.policy = "@p";
  params.device = "pump";
  atclient_atkey key;
  bool report = atkey_is(policy_report_atkey(&key, &params), &key, "@p:report.pump.devices.policy.sshnp@d");
  bool ask = atkey_is(policy_ask_atkey(&key, &params, 42, true), &key, "@p:request.42.auth_checks.__rpcs.pump.sshnp@d");
  check(report && ask, "7 A narrow daemon uses key names that carry its device's name");
}

static void test_asks_again_under_shared_name(void) {
  fake_init();
  fake_answer(5500, "@p", "success", "", FIRST_REQ_ID + 1, "success", true);
  check_outcome outcome = run_check("pump");
  check(outcome.result == 0 && outcome.authorized && fake.sends == 2 && fake.sent_device_named[0] &&
            fake.sent_at[0] == 0 && !fake.sent_device_named[1] && fake.sent_at[1] == 5000 &&
            fake.sent_ids[1] != fake.sent_ids[0] &&
            logged("WARN", "No decision on @c has come from policy service @p under __rpcs.pump.sshnp") &&
            logged("INFO", "Asked policy service @p about @c again under __rpcs.sshnp"),
        "16 A daemon whose policy check has no decision after 5 seconds asks again under today's key name");

  sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  params.atsign = "@d";
  params.policy = "@p";
  params.device = "pump";
  atclient_atkey key;
  check(atkey_is(policy_ask_atkey(&key, &params, 43, false), &key, "@p:request.43.auth_checks.__rpcs.sshnp@d"),
        "the second ask is keyed request.<id>.auth_checks.__rpcs.sshnp");
}

static void test_first_answer_decides(void) {
  fake_init();
  fake_answer(6000, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(6100, "@p", "nack", "", FIRST_REQ_ID + 1, "nack", false);
  check_outcome first_ask = run_check("pump");
  bool first_decides = first_ask.result == 0 && first_ask.authorized && fake.answers_read == 1;

  fake_init();
  fake_answer(6000, "@p", "nack", "", FIRST_REQ_ID + 1, "nack", false);
  fake_answer(6100, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  check_outcome second_ask = run_check("pump");
  bool second_decides = second_ask.result == 0 && !second_ask.authorized && fake.answers_read == 1;

  fake_init();
  fake_answer(1000, "@mallory", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(6000, "@mallory", "success", "", FIRST_REQ_ID + 1, "success", true);
  fake_answer(7000, "@p", "success", "", FIRST_REQ_ID + 2, "success", true);
  fake_answer(8000, "@p", "success", "pump.", FIRST_REQ_ID - 1, "success", true);
  check_outcome others = run_check("pump");
  bool others_decide_nothing = others.result == 0 && !others.authorized && fake.answers_read == 4 && fake.now == 15000;

  check(first_decides && second_decides && others_decide_nothing,
        "34 The first answer to either ask decides a policy check");
}

static void test_refuses_when_unanswered(void) {
  fake_init();
  fake.fail_send = 2;
  check_outcome refused = run_check("pump");
  bool refused_ends =
      refused.result == 0 && !refused.authorized && fake.sends == 2 && fake.now == 15000 &&
      logged("WARN", "No answer came from policy service @p under __rpcs.pump.sshnp, and it could not be asked under "
                     "__rpcs.sshnp - denying @c");

  fake_init();
  check_outcome unanswered = run_check("pump");
  bool unanswered_ends =
      unanswered.result == 0 && !unanswered.authorized && fake.sends == 2 && fake.now == 15000 &&
      logged("WARN", "No answer came from policy service @p under __rpcs.pump.sshnp, nor under __rpcs.sshnp - "
                     "denying @c");

  check(refused_ends && unanswered_ends,
        "33 A daemon whose second ask is refused, or whose asks both go unanswered, refuses the client");

  fake_init();
  fake.fail_send = 2;
  fake_answer(10000, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  check_outcome late = run_check("pump");
  check(late.result == 0 && late.authorized && fake.sends == 2,
        "when the second ask cannot be sent, then an answer to the first still decides");

  fake_init();
  fake_answer(4000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(14000, "@p", "ack", "", FIRST_REQ_ID + 1, "ack", false);
  check_outcome acked = run_check("pump");
  check(acked.result == 0 && !acked.authorized && fake.answers_read == 2 && fake.now == 15000 &&
            logged("INFO", "Policy service @p acknowledged the auth check for @c"),
        "when the policy service acknowledges a check, then it is logged and the check still gives up 15 seconds "
        "after its first ask");
}

static void test_first_ask_unsent(void) {
  fake_init();
  fake.fail_send = 1;
  check_outcome outcome = run_check("pump");
  check(outcome.result != 0 && !outcome.authorized && fake.sends == 1 && fake.reads == 0,
        "when the first ask cannot be sent, then the check fails at once");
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
  bool one_ask = outcome.result == 0 && !outcome.authorized && fake.sends == 1 && !fake.sent_device_named[0] &&
                 fake.now == 15000 &&
                 logged("WARN", "No answer came from policy service @p under __rpcs.sshnp - denying @c");

  fake_init();
  fake_answer(500, "@p", "success", "", FIRST_REQ_ID, "success", true);
  check_outcome answered = run_check("a.b");
  bool answered_there = answered.result == 0 && answered.authorized && fake.sends == 1;

  sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  params.atsign = "@d";
  params.policy = "@p";
  params.device = "relays";
  atclient_atkey key;
  bool report = atkey_is(policy_report_atkey(&key, &params), &key, "@p:relays.devices.policy.sshnp@d");

  check(predicate && one_ask && answered_there && report,
        "29 A daemon whose device name enrolling refuses keeps today's key names");
}

int main(void) {
  test_device_named_keys();
  test_asks_again_under_shared_name();
  test_first_answer_decides();
  test_refuses_when_unanswered();
  test_first_ask_unsent();
  test_uses_shared_names();
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
