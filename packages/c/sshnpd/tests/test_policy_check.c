// Given daemon @d with policy service @p, and client @c asking: the policy
// check's ask, the answers it takes and when it gives up
#include "device_grants_spec.h"
#include <atclient/atkey.h>
#include <atclient/atnotification.h>
#include <atclient/monitor.h>
#include <atlogger/atlogger.h>
#include <sshnpd/daemon.h>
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
#define MAX_ANSWERS 16
#define MAX_READS 1000
#define MAX_TIMEOUTS 1000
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
  int timeouts[MAX_TIMEOUTS];
  int timeouts_len;
} fake_policy;

static fake_policy fake;

static int64_t fake_now(void) { return fake.now; }

static int64_t fake_req_id(void) { return fake.next_req_id++; }

// The daemon whose check sends: as narrow or not, or as the daemon runs it
typedef struct {
  const sshnpd_params *params;
  bool narrow;
  bool as_daemon;
} sender;

static int fake_send(void *ctx, int64_t req_id) {
  const sender *from = ctx;
  if (fake.sends >= MAX_SENDS) {
    printf("FAIL: the check asked %d times\n", fake.sends + 1);
    exit(1);
  }
  fake.sent_ids[fake.sends] = req_id;
  atclient_atkey key;
  char *str = NULL;
  int made = from->as_daemon ? policy_ask_atkey(&key, from->params, req_id)
                             : policy_ask_atkey_for_enrollment(&key, from->params, from->narrow, req_id);
  if (made == 0 && atclient_atkey_to_string(&key, &str) == 0) {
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
  if (fake.timeouts_len < MAX_TIMEOUTS) {
    fake.timeouts[fake.timeouts_len++] = (int)timeout_ms;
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

// An answer whose key names key_id and whose value names value_id
static void fake_answer_ids(int64_t at_ms, const char *from, const char *type, const char *ns, int64_t key_id,
                            int64_t value_id, const char *resp_type, bool authorized) {
  answer *a = &fake.answers[fake.answers_len++];
  a->at_ms = at_ms;
  a->from = from;
  snprintf(a->key, sizeof(a->key), "@d:%s.%lld.auth_checks.__rpcs.%ssshnp%s", type, (long long)key_id, ns, from);
  snprintf(a->value, sizeof(a->value),
           "{\"reqId\":%lld,\"respType\":\"%s\",\"payload\":{\"authorized\":%s,\"permitOpen\":[\"*:*\"]}}",
           (long long)value_id, resp_type, authorized ? "true" : "false");
}

static void fake_answer(int64_t at_ms, const char *from, const char *type, const char *ns, int64_t req_id,
                        const char *resp_type, bool authorized) {
  fake_answer_ids(at_ms, from, type, ns, req_id, req_id, resp_type, authorized);
}

static char log_text[8192];
static FILE *log_file;

static void log_begin(void) {
  log_file = tmpfile();
  if (log_file == NULL) {
    printf("Failed to open a log file\n");
    exit(1);
  }
  atlogger_set_logging_stream(log_file);
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_INFO);
}

static void log_end(void) {
  atlogger_set_logging_stream(stdout);
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_NONE);
  rewind(log_file);
  size_t n = fread(log_text, 1, sizeof(log_text) - 1, log_file);
  log_text[n] = '\0';
  fclose(log_file);
}

typedef struct {
  int result;
  bool authorized;
} check_outcome;

static void params_for(sshnpd_params *params, const char *device) {
  apply_default_values_to_sshnpd_params(params);
  params->atsign = "@d";
  params->policy = "@p";
  params->device = (char *)device;
}

static check_outcome check_as(const sshnpd_params *params, bool narrow, bool as_daemon) {
  sender from = {.params = params, .narrow = narrow, .as_daemon = as_daemon};
  policy_check_io io = {.send = fake_send,
                        .read = fake_read,
                        .now_ms = fake_now,
                        .new_req_id = fake_req_id,
                        .ctx = &from};

  log_begin();
  sshnpd_policy_decision decision;
  check_outcome outcome;
  outcome.result = as_daemon ? policy_run_check(&io, params, "@c", &decision)
                             : policy_run_check_for_enrollment(&io, params, narrow, "@c", &decision);
  outcome.authorized = decision.authorized;
  policy_decision_free(&decision);
  log_end();
  return outcome;
}

static check_outcome run_check(const char *device, bool narrow) {
  sshnpd_params params;
  params_for(&params, device);
  return check_as(&params, narrow, false);
}

// A check as the daemon runs it
static check_outcome run_daemon_check(const char *device) {
  sshnpd_params params;
  params_for(&params, device);
  return check_as(&params, false, true);
}

static void log_key_names(const sshnpd_params *params, bool narrow) {
  log_begin();
  policy_log_key_names_for_enrollment(params, narrow);
  log_end();
}

static bool not_logged(const char *text) {
  if (strstr(log_text, text) != NULL) {
    printf("  log holds [%s]:\n%s\n", text, log_text);
    return false;
  }
  return true;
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

static bool report_is(const char *device, bool narrow, const char *expected) {
  sshnpd_params params;
  params_for(&params, device);
  atclient_atkey key;
  return atkey_is(policy_report_atkey_for_enrollment(&key, &params, narrow), &key, expected);
}

static void test_device_named_keys(void) {
  bool report = report_is("pump", true, "@p:report.pump.devices.policy.sshnp@d");
  fake_init();
  fake_answer(500, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  check_outcome outcome = run_check("pump", true);
  bool ask = outcome.result == 0 && outcome.authorized &&
             sent_one_ask("@p:request.1001.auth_checks.__rpcs.pump.sshnp@d");
  check(report && ask, "7 A narrow daemon uses key names that carry its device's name");
}

static void test_wide_whatever_the_enrollment(void) {
  const char *argv[] = {"sshnpd", "-a", "@d", "-p", "@p", "-d", "pump"};
  sshnpd_params params;
  apply_default_values_to_sshnpd_params(&params);
  bool parsed = parse_sshnpd_params(&params, sizeof(argv) / sizeof(argv[0]), argv) == 0;
  atclient_atkey key;
  bool report = atkey_is(policy_report_atkey(&key, &params), &key, "@p:pump.devices.policy.sshnp@d");
  bool ask = atkey_is(policy_ask_atkey(&key, &params, 42), &key, "@p:request.42.auth_checks.__rpcs.sshnp@d");
  fake_init();
  fake_answer(500, "@p", "success", "", FIRST_REQ_ID, "success", true);
  check_outcome outcome = check_as(&params, false, true);
  bool checked =
      outcome.result == 0 && outcome.authorized && sent_one_ask("@p:request.1001.auth_checks.__rpcs.sshnp@d");
  log_begin();
  policy_log_key_names(&params);
  log_end();
  bool says = logged("INFO", "This daemon uses the key names every device shares, whatever its enrollment holds: "
                             "policy checks ask under __rpcs.sshnp and reports go as pump.devices.policy.sshnp");

  check(parsed && report && ask && checked && says, "38 The C daemon is a wide daemon whatever its enrollment holds");
}

static void test_one_ask_then_refuses(void) {
  fake_init();
  check_outcome outcome = run_check("pump", true);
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
  check_outcome decided = run_check("pump", true);
  bool first_decides = decided.result == 0 && decided.authorized && fake.answers_read == 3 && fake.now == 3000;

  fake_init();
  fake_answer(1000, "@other", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(2000, "@p", "success", "pump.", FIRST_REQ_ID - 1, "success", true);
  fake_answer_ids(3000, "@p", "success", "pump.", FIRST_REQ_ID - 1, FIRST_REQ_ID, "success", true);
  fake_answer_ids(4000, "@p", "success", "pump.", FIRST_REQ_ID, FIRST_REQ_ID - 1, "success", true);
  check_outcome others = run_check("pump", true);
  bool others_decide_nothing =
      others.result == 0 && !others.authorized && fake.answers_read == 4 && fake.now == POLICY_WAIT_MS;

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

// An answer under key, whose value names FIRST_REQ_ID
static void fake_answer_key(int64_t at_ms, const char *key) {
  fake_answer(at_ms, "@p", "success", "", FIRST_REQ_ID, "success", true);
  snprintf(fake.answers[fake.answers_len - 1].key, sizeof(fake.answers[0].key), "%s", key);
}

// Whether a check by device's daemon is decided by own, and by none of others
static bool answered_only_under(const char *device, bool narrow, const char *own, const char *const *others,
                                size_t others_len) {
  fake_init();
  for (size_t i = 0; i < others_len; i++) {
    fake_answer_key(500 + (int64_t)i * 100, others[i]);
  }
  check_outcome refused = run_check(device, narrow);
  bool others_decide_nothing = refused.result == 0 && !refused.authorized && fake.answers_read == others_len &&
                               fake.now == POLICY_WAIT_MS && logged("WARN", others[0]);

  fake_init();
  fake_answer_key(500, own);
  check_outcome taken = run_check(device, narrow);
  bool own_decides = taken.result == 0 && taken.authorized && fake.now == 500;
  if (!others_decide_nothing || !own_decides) {
    printf("  %s (%s): others decide nothing %d, own decides %d\n", device, narrow ? "narrow" : "wide",
           others_decide_nothing, own_decides);
  }
  return others_decide_nothing && own_decides;
}

static void test_answers_under_its_own_namespace(void) {
  const char *narrow_others[] = {
      "@d:success.1001.auth_checks.__rpcs.pump.sshnp@p",       "@d:success.1001.auth_checks.__rpcs.sshnp@p",
      "@d:success.1001.auth_checks.__rpcs.bigvalve.sshnp@p",   "@d:success.1001.auth_checks.__rpcs.valve.sshnp.pump.sshnp@p",
      "@d:success.1001.auth_checkz.__rpcs.valve.sshnp@p",      "@d:success.1001.auth_checks.__rpcs.valve.sshnq@p",
      "@d:request.1001.auth_checks.__rpcs.valve.sshnp@p",      "@d:xsuccess.1001.auth_checks.__rpcs.valve.sshnp@p",
  };
  const char *wide_others[] = {
      "@d:success.1001.auth_checks.__rpcs.valve.sshnp@p",      "@d:success.1001.auth_checks.__rpcs.pump.sshnp@p",
      "@d:success.1001.auth_checks.__rpcs.sshnp.pump.sshnp@p", "@d:success.1001.auth_checkz.__rpcs.sshnp@p",
      "@d:success.1001.auth_checks.__rpcs.sshnq@p",            "@d:request.1001.auth_checks.__rpcs.sshnp@p",
  };
  bool narrow = answered_only_under("valve", true, "@d:SUCCESS.1001.AUTH_CHECKS.__RPCS.VALVE.sshnp@p", narrow_others,
                                    sizeof(narrow_others) / sizeof(narrow_others[0]));
  bool wide = answered_only_under("valve", false, "@d:success.1001.auth_checks.__rpcs.sshnp@p", wide_others,
                                  sizeof(wide_others) / sizeof(wide_others[0]));
  check(narrow && wide, "when the policy Atsign answers a check under a namespace other than the one it asked in, "
                        "then the answer decides nothing");
}

static void test_ack_restarts_the_wait(void) {
  fake_init();
  fake_answer(8000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  check_outcome acked = run_check("pump", true);
  check(acked.result == 0 && !acked.authorized && fake.now == 8000 + POLICY_WAIT_MS &&
            logged("INFO", "Policy service @p acknowledged the auth check for @c"),
        "when the policy service acknowledges a check, then the check waits 10 seconds from the acknowledgement");

  fake_init();
  fake_answer(9000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(18000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(27000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  check_outcome capped = run_check("pump", true);
  check(capped.result == 0 && !capped.authorized && fake.answers_read == 3 && fake.now == POLICY_WAIT_CAP_MS,
        "when @policy keeps acknowledging a check without deciding, then the daemon denies it no later than 30 "
        "seconds after first asking");

  fake_init();
  fake_answer(8000, "@other", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  check_outcome forged = run_check("pump", true);
  check(forged.result == 0 && !forged.authorized && fake.now == POLICY_WAIT_MS,
        "an acknowledgement from any Atsign but the policy Atsign does not restart the wait");
}

#define DART_DAEMON_HINT                                                                                               \
  "This daemon uses only the key names every device shares. A device whose enrollment has access only to its own "     \
  "namespaces needs the Dart daemon."

static void test_wide_ask_refused(void) {
  fake_init();
  fake.fail_send = 1;
  check_outcome refused = run_daemon_check("pump");
  bool refused_ends = refused.result != 0 && !refused.authorized && fake.reads == 0 &&
                      sent_one_ask("@p:request.1001.auth_checks.__rpcs.sshnp@d") &&
                      logged("WARN", "Could not ask policy service @p about @c under __rpcs.sshnp - denying @c") &&
                      logged("WARN", DART_DAEMON_HINT);

  fake_init();
  check_outcome unanswered = run_daemon_check("pump");
  bool unanswered_ends = unanswered.result == 0 && !unanswered.authorized &&
                         sent_one_ask("@p:request.1001.auth_checks.__rpcs.sshnp@d") &&
                         logged("WARN", "No answer came from policy service @p under __rpcs.sshnp - denying @c");

  check(refused_ends && unanswered_ends, "33 A narrow device whose daemon is a wide daemon is refused by its atServer");
}

static void test_hint_only_where_the_dart_daemon_helps(void) {
  fake_init();
  fake.fail_send = 1;
  check_outcome narrow = run_check("pump", true);
  bool narrow_no_hint = narrow.result != 0 && !narrow.authorized &&
                        logged("WARN", "Could not ask policy service @p about @c under __rpcs.pump.sshnp - denying @c") &&
                        not_logged("Dart daemon");

  fake_init();
  fake.fail_send = 1;
  check_outcome shared = run_daemon_check("relays");
  bool shared_no_hint = shared.result != 0 && !shared.authorized &&
                        logged("WARN", "Could not ask policy service @p about @c under __rpcs.sshnp - denying @c") &&
                        not_logged("Dart daemon");

  check(narrow_no_hint && shared_no_hint,
        "when the daemon asks under its device's name, or its device's name keeps the names every device shares, "
        "then a refused ask's log does not point to the Dart daemon");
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

  bool shared_either_way = true;
  for (int narrow = 0; narrow <= 1; narrow++) {
    fake_init();
    check_outcome outcome = run_check("relays", narrow);
    shared_either_way = shared_either_way && outcome.result == 0 && !outcome.authorized &&
                        sent_one_ask("@p:request.1001.auth_checks.__rpcs.sshnp@d") && fake.now == POLICY_WAIT_MS &&
                        logged("WARN", "No answer came from policy service @p under __rpcs.sshnp - denying @c") &&
                        report_is("relays", narrow, "@p:relays.devices.policy.sshnp@d");
  }
  sshnpd_params params;
  params_for(&params, "relays");
  log_key_names(&params, true);
  bool says_why = logged("INFO", "This daemon uses the key names every device shares, as its device name keeps them: "
                                 "policy checks ask under __rpcs.sshnp and reports go as relays.devices.policy.sshnp");

  check(predicate && shared_either_way && says_why,
        "29 A daemon whose device name enrolling refuses never names a key or a lock for its device");
}

static void test_reserved_names_match_the_spec(void) {
  bool all = spec_reserved_names_are(sshnpd_reserved_device_names, sshnpd_reserved_device_names_len);
  for (size_t i = 0; i < sshnpd_reserved_device_names_len; i++) {
    if (!sshnpd_device_uses_shared_names(sshnpd_reserved_device_names[i])) {
      printf("  %s does not use the shared names\n", sshnpd_reserved_device_names[i]);
      all = false;
    }
  }
  check(all, "the labels scenario 29 of the device grants spec lists are the ones that keep the names every device "
             "shares");
}

// Given the device grants spec: its reader of scenario 29's table
static void test_spec_reader(void) {
  static const char table[] = "Feature: f\n"
                              "  Scenario: 29 A title\n"
                              "    Given a name that is one of the labels in this table:\n"
                              "      | label  |\n"
                              "      | policy |\n"
                              "      |  __rpcs|\n"
                              "    And a step\n"
                              "      | other |\n"
                              "      | x     |\n"
                              "\n"
                              "  @tag\n"
                              "  Scenario: 30 Next\n";
  char names[32][32];
  size_t count = spec_table_labels(table, names, 32);
  check(count == 2 && strcmp(names[0], "policy") == 0 && strcmp(names[1], "__rpcs") == 0,
        "when scenario 29's first step has a table of labels, then the reader gives its labels in order");

  static const char *const stops[] = {"@tag",         "Scenario: 30 Next", "Scenario Outline: Next",
                                      "Rule: r",      "Examples:",         "Given a step",
                                      "When a step",  "Then a step",       "And a step",
                                      "But a step"};
  bool all_stop = spec_table_labels("Feature: f\n  Scenario: 30 No 29\n      | label |\n      | x |\n", names, 32) == 0;
  for (size_t i = 0; i < sizeof(stops) / sizeof(stops[0]); i++) {
    char text[256];
    snprintf(text, sizeof(text), "\n  Scenario: 29 T\n    Given a step\n    %s\n      | label |\n      | x |\n",
             stops[i]);
    if (spec_table_labels(text, names, 32) != 0) {
      printf("  a table after \"%s\" was read\n", stops[i]);
      all_stop = false;
    }
  }
  check(all_stop, "when scenario 29's first step has no table of labels, then the reader refuses the spec");

  char rows[34 * 16 + 128];
  size_t at = (size_t)snprintf(rows, sizeof(rows), "\n  Scenario: 29 T\n      | label |\n");
  for (int i = 0; i < 33; i++) {
    at += (size_t)snprintf(rows + at, sizeof(rows) - at, "      | l%d |\n", i);
  }
  static const char long_label[] = "\n  Scenario: 29 T\n      | label |\n"
                                   "      | abcdefghijklmnopqrstuvwxyz012345 |\n";
  static const char unclosed[] = "\n  Scenario: 29 T\n      | label |\n      | policy\n";
  check(spec_table_labels(rows, names, 32) == 0 && spec_table_labels(long_label, names, 32) == 0 &&
            spec_table_labels(unclosed, names, 32) == 0,
        "when scenario 29's table has a 33rd row, a label of 32 bytes or more, or a row with no closing \"|\", then "
        "the reader refuses the spec");

  static char whole[65536];
  char part[16];
  check(spec_read(DEVICE_GRANTS_FEATURE, whole, sizeof(whole)) &&
            !spec_read(DEVICE_GRANTS_FEATURE, part, sizeof(part)) &&
            !spec_read(DEVICE_GRANTS_FEATURE ".missing", whole, sizeof(whole)),
        "when the spec does not fit the reader's buffer, or cannot be read, then the reader refuses it");
}

// Whether the check's read timeouts were, in order, the count given
static bool timeouts_are(int count, const int *expected) {
  bool ok = fake.timeouts_len == count;
  for (int i = 0; ok && i < count; i++) {
    ok = fake.timeouts[i] == expected[i];
  }
  if (!ok) {
    printf("  read timeouts:");
    for (int i = 0; i < fake.timeouts_len; i++) {
      printf(" %d", fake.timeouts[i]);
    }
    printf("\n");
  }
  return ok;
}

static void test_read_timeouts(void) {
  fake_init();
  fake_answer(9600, "@other", "success", "pump.", FIRST_REQ_ID, "success", true);
  run_check("pump", true);
  const int past_a_stranger[] = {5000, 5000, 1000};
  bool short_last = timeouts_are(3, past_a_stranger);

  fake_init();
  fake_answer(9000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(18000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  fake_answer(27000, "@p", "ack", "pump.", FIRST_REQ_ID, "ack", false);
  run_check("pump", true);
  const int capped[] = {5000, 5000, 5000, 5000, 5000, 5000, 3000};
  bool time_left = timeouts_are(7, capped);

  fake_init();
  fake_answer(500, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  run_check("pump", true);
  const int decided[] = {5000};
  bool one_read = timeouts_are(1, decided);

  check(short_last && time_left && one_read,
        "when a check reads, then each read waits the time left, at least 1 second and at most 5");
}

static void test_monitor_notification(void) {
  atclient_atnotification *n = malloc(sizeof(*n));
  atclient_atnotification_init(n);
  atclient_monitor_message message;
  atclient_monitor_message_init(&message);
  message.type = ATCLIENT_MONITOR_MESSAGE_TYPE_NOTIFICATION;
  message.notification = n;
  const char *from = NULL;
  const char *key = NULL;
  const char *value = NULL;

  atclient_atnotification_set_from(n, "@p");
  atclient_atnotification_set_decrypted_value(n, "{}");
  bool needs_key = !policy_monitor_notification(&message, &from, &key, &value);
  atclient_atnotification_set_key(n, "@d:success.1.auth_checks.__rpcs.sshnp@p");
  atclient_atnotification_unset_from(n);
  bool needs_from = !policy_monitor_notification(&message, &from, &key, &value);
  atclient_atnotification_set_from(n, "@p");
  atclient_atnotification_unset_decrypted_value(n);
  bool needs_value = !policy_monitor_notification(&message, &from, &key, &value);
  atclient_atnotification_set_decrypted_value(n, "{}");
  bool taken = policy_monitor_notification(&message, &from, &key, &value) && strcmp(from, "@p") == 0 &&
               strcmp(key, "@d:success.1.auth_checks.__rpcs.sshnp@p") == 0 && strcmp(value, "{}") == 0;
  message.type = ATCLIENT_MONITOR_MESSAGE_TYPE_DATA_RESPONSE;
  bool needs_notification = !policy_monitor_notification(&message, &from, &key, &value);
  message.type = ATCLIENT_MONITOR_MESSAGE_TYPE_NOTIFICATION;
  atclient_monitor_message_free(&message);

  check(needs_key && needs_from && needs_value && taken && needs_notification,
        "when the monitor gives a policy check a message, then only a notification with a key, a sender and a "
        "decrypted value is read");
}

static void test_answer_names_the_rpc(void) {
  fake_init();
  fake_answer(500, "@p", "success", "pump.", FIRST_REQ_ID, "success", true);
  snprintf(fake.answers[0].key, sizeof(fake.answers[0].key), "@d:success.%lld.other.pump.sshnp@p",
           (long long)FIRST_REQ_ID);
  check_outcome outcome = run_check("pump", true);
  check(outcome.result == 0 && !outcome.authorized && fake.answers_read == 1 && fake.now == POLICY_WAIT_MS,
        "when the policy Atsign's answer for the check's id is not an auth_checks rpc, then it decides nothing");
}

static void test_own_id_folded_warns(void) {
  fake_init();
  fake_answer_key(500, "@d:SUCCESS.1001.AUTH_CHECKS.__RPCS.valve.sshnp@p");
  check_outcome outcome = run_daemon_check("pump");
  check(outcome.result == 0 && !outcome.authorized && fake.answers_read == 1 && fake.now == POLICY_WAIT_MS &&
            logged("WARN", "Dropping policy service message @d:SUCCESS.1001.AUTH_CHECKS.__RPCS.valve.sshnp@p"),
        "when the policy Atsign's answer names the check's request id in other letter case under another "
        "namespace, then it is dropped at warning");
}

static void test_unshaped_stranger_warns(void) {
  fake_init();
  fake_answer_key(500, "@d:ping.pump.sshnp@c");
  fake.answers[0].from = "@c";
  check_outcome outcome = run_daemon_check("pump");
  check(outcome.result == 0 && !outcome.authorized && fake.answers_read == 1 && fake.now == POLICY_WAIT_MS &&
            logged("WARN", "Dropping notification @d:ping.pump.sshnp@c received while waiting for the policy "
                           "service"),
        "when a check waits, then a notification from another Atsign that is not shaped like an answer is dropped "
        "at warning");
}

static void test_logs_while_waiting(void) {
  fake_init();
  fake_answer(1000, "@other", "success", "pump.", FIRST_REQ_ID, "success", true);
  fake_answer(2000, "@p", "success", "pump.", FIRST_REQ_ID - 1, "success", true);
  run_check("pump", true);
  bool stranger_warned = logged("WARN", "Dropping notification @d:success.1001.auth_checks.__rpcs.pump.sshnp@other");
  bool stale_quiet = not_logged("1000.auth_checks");

  sshnpd_params params;
  params_for(&params, "pump");
  params.policy = NULL;
  log_key_names(&params, true);
  bool narrow_quiet = not_logged("This daemon uses");
  log_begin();
  policy_log_key_names(&params);
  log_end();
  bool no_service_quiet = narrow_quiet && not_logged("This daemon uses");

  check(stranger_warned && stale_quiet && no_service_quiet,
        "when a check waits, then a stranger's message is dropped at warning, and a daemon with no policy "
        "service logs no key names");
}

static bool private_and_encrypted(int made, atclient_atkey *key) {
  bool ok = made == 0 && !key->metadata.is_public && key->metadata.is_encrypted;
  atclient_atkey_free(key);
  return ok;
}

static void test_keys_are_private(void) {
  bool all = true;
  for (int narrow = 0; narrow <= 1; narrow++) {
    sshnpd_params params;
    params_for(&params, "pump");
    atclient_atkey key;
    all = all && private_and_encrypted(policy_ask_atkey_for_enrollment(&key, &params, narrow, 42), &key) &&
          private_and_encrypted(policy_report_atkey_for_enrollment(&key, &params, narrow), &key);
  }
  check(all, "a policy check's ask and the device report are shared with the policy Atsign alone, encrypted");
}

int main(void) {
  test_device_named_keys();
  test_wide_whatever_the_enrollment();
  test_one_ask_then_refuses();
  test_answers_to_its_own_id();
  test_answers_under_its_own_namespace();
  test_ack_restarts_the_wait();
  test_wide_ask_refused();
  test_hint_only_where_the_dart_daemon_helps();
  test_uses_shared_names();
  test_reserved_names_match_the_spec();
  test_spec_reader();
  test_read_timeouts();
  test_monitor_notification();
  test_answer_names_the_rpc();
  test_own_id_folded_warns();
  test_unshaped_stranger_warns();
  test_logs_while_waiting();
  test_keys_are_private();
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
