// Given a daemon in policy mode, with policy service @policy and authorised
// client @alice: its decision cache, sender cooldown, policy-wait cap, the
// names its checks ask under, the answers it takes, and its reaction to a
// notification it can't decrypt
#include "device_grants_spec.h"
#include "noports/noports_policy_limits.h"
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

static noports_policy_decision decision(bool authorized, const char *permit_open) {
  noports_policy_decision d;
  memset(&d, 0, sizeof(d));
  d.authorized = authorized;
  if (permit_open != NULL) {
    d.permit_open = calloc(1, sizeof(char *));
    d.permit_open[0] = strdup(permit_open);
    d.permit_open_len = 1;
  }
  return d;
}

static void test_reuse_within_ttl(void) {
  noports_policy_cache cache;
  noports_policy_cache_init(&cache, NOPORTS_POLICY_CACHE_DEFAULT_SIZE);
  noports_policy_decision allowed = decision(true, "localhost:22");
  noports_policy_cache_store(&cache, "@alice", &allowed, 1000);

  noports_policy_decision got;
  memset(&got, 0, sizeof(got));
  bool hit = noports_policy_cache_lookup(&cache, "@alice", 1000 + NOPORTS_POLICY_CACHE_TTL_MS - 1, &got);
  check(hit && got.authorized && got.permit_open_len == 1 && strcmp(got.permit_open[0], "localhost:22") == 0,
        "when @alice sends another request within 15 seconds of that check, then the daemon reuses the decision");
  noports_policy_decision_free(&got);
  noports_policy_decision_free(&allowed);
  noports_policy_cache_free(&cache);
}

static void test_denial_reused(void) {
  noports_policy_cache cache;
  noports_policy_cache_init(&cache, NOPORTS_POLICY_CACHE_DEFAULT_SIZE);
  noports_policy_decision denied = decision(false, NULL);
  noports_policy_cache_store(&cache, "@carol", &denied, 1000);

  noports_policy_decision got;
  memset(&got, 0, sizeof(got));
  bool hit = noports_policy_cache_lookup(&cache, "@carol", 1000 + NOPORTS_POLICY_CACHE_TTL_MS - 1, &got);
  check(hit && !got.authorized,
        "when @carol sends another request within 15 seconds of a check that denied her, then the daemon denies it "
        "without asking again");
  noports_policy_decision_free(&got);
  noports_policy_cache_free(&cache);
}

static void test_asks_again_after_ttl(void) {
  noports_policy_cache cache;
  noports_policy_cache_init(&cache, NOPORTS_POLICY_CACHE_DEFAULT_SIZE);
  noports_policy_decision allowed = decision(true, "localhost:22");
  noports_policy_cache_store(&cache, "@alice", &allowed, 1000);

  noports_policy_decision got;
  memset(&got, 0, sizeof(got));
  check(!noports_policy_cache_lookup(&cache, "@alice", 1000 + NOPORTS_POLICY_CACHE_TTL_MS, &got),
        "when @alice sends a request 15 seconds or more after the check, then the daemon asks @policy again");
  noports_policy_decision_free(&got);
  noports_policy_decision_free(&allowed);
  noports_policy_cache_free(&cache);
}

static void test_cooldown(void) {
  noports_policy_cooldown cooldown;
  noports_policy_cooldown_init(&cooldown);
  bool first = noports_policy_cooldown_allows(&cooldown, "@alice", NOPORTS_POLICY_CHECK_NPT, 1000);
  bool soon = noports_policy_cooldown_allows(&cooldown, "@alice", NOPORTS_POLICY_CHECK_NPT,
                                             1000 + NOPORTS_POLICY_COOLDOWN_MS - 1);
  bool other = noports_policy_cooldown_allows(&cooldown, "@bob", NOPORTS_POLICY_CHECK_NPT,
                                              1000 + NOPORTS_POLICY_COOLDOWN_MS - 1);
  bool later = noports_policy_cooldown_allows(&cooldown, "@alice", NOPORTS_POLICY_CHECK_NPT,
                                              1000 + NOPORTS_POLICY_COOLDOWN_MS);
  check(first && !soon && other && later,
        "when one sender's requests come less than 2 seconds apart, then the daemon checks at most one of them in "
        "any 2 seconds and drops the rest");

  noports_policy_cooldown_init(&cooldown);
  bool ping = noports_policy_cooldown_allows(&cooldown, "@alice", NOPORTS_POLICY_CHECK_PING, 1000);
  bool npt = noports_policy_cooldown_allows(&cooldown, "@alice", NOPORTS_POLICY_CHECK_NPT, 1001);
  check(ping && npt, "a ping doesn't hold back the session request that follows it");
}

static void test_cooldown_forgets_least_recent(void) {
  noports_policy_cooldown cooldown;
  noports_policy_cooldown_init(&cooldown);
  char atsign[16];
  for (int i = 0; i < NOPORTS_POLICY_COOLDOWN_SLOTS; i++) {
    snprintf(atsign, sizeof(atsign), "@sender%d", i);
    noports_policy_cooldown_allows(&cooldown, atsign, NOPORTS_POLICY_CHECK_NPT, 1000 + i);
  }
  noports_policy_cooldown_allows(&cooldown, "@newcomer", NOPORTS_POLICY_CHECK_NPT, 1500);
  bool oldest = noports_policy_cooldown_allows(&cooldown, "@sender0", NOPORTS_POLICY_CHECK_NPT, 1600);
  bool newest = noports_policy_cooldown_allows(&cooldown, "@sender7", NOPORTS_POLICY_CHECK_NPT, 1600);
  check(oldest && !newest, "when the cooldown table is full, then the sender active longest ago is forgotten");
}

static void test_wait_cap(void) {
  check(!noports_policy_wait_over(0, 0, NOPORTS_POLICY_WAIT_MS) &&
            noports_policy_wait_over(0, 0, NOPORTS_POLICY_WAIT_MS + 1),
        "a check with no progress stops waiting after 10 seconds");
  check(!noports_policy_wait_over(0, 8000, 8000 + NOPORTS_POLICY_WAIT_MS),
        "an ack moves the deadline on by 10 seconds");
  check(noports_policy_wait_over(0, 25000, NOPORTS_POLICY_WAIT_CAP_MS + 1),
        "when @policy keeps acknowledging a check without deciding, then the daemon denies it no later than 30 "
        "seconds after first asking");
}

#define S7 "7 A narrow daemon uses key names that carry its device's name"
#define S16 "16 A narrow daemon behind an older policy service refuses its clients, and says why"
#define S29 "29 A daemon whose device name enrolling refuses never names a key or a lock for its device"
#define S33 "33 A narrow device whose daemon is a wide daemon is refused by its atServer"
#define S34 "34 Only the policy Atsign's answer to a check's own request id decides it"
#define S43 "43 A daemon logs no warning for the policy service's answer to another daemon's check"

static bool ask_namespace_is(const char *device, bool narrow, const char *expected) {
  char ns[64];
  int n = noports_policy_ask_namespace(ns, sizeof(ns), device, narrow);
  bool ok = n == (int)strlen(expected) && strcmp(ns, expected) == 0;
  if (!ok) {
    printf("  %s, narrow %d, asks under [%s], expected [%s]\n", device, narrow, ns, expected);
  }
  return ok;
}

static bool text_is(const char *text, const char *expected) {
  bool ok = strcmp(text, expected) == 0;
  if (!ok) {
    printf("  text is [%s], expected [%s]\n", text, expected);
  }
  return ok;
}

static void test_narrow_asks_under_its_device(void) {
  check(ask_namespace_is("pump", true, "pump.sshnp") && ask_namespace_is("Pump", true, "pump.sshnp") &&
            noports_policy_ask_namespace(NULL, 0, "pump", true) == (int)strlen("pump.sshnp") &&
            noports_policy_ask_namespace(NULL, 0, NULL, true) == -1,
        S7);
}

static void test_narrow_refuses_unanswered(void) {
  char reason[96];
  noports_policy_refusal_reason(reason, sizeof(reason), "pump.sshnp", true);
  check(ask_namespace_is("pump", true, "pump.sshnp") && !noports_policy_wait_over(0, 0, NOPORTS_POLICY_WAIT_MS) &&
            noports_policy_wait_over(0, 0, NOPORTS_POLICY_WAIT_MS + 1) &&
            text_is(reason, "no answer came under __rpcs.pump.sshnp"),
        S16);
}

static void test_refused_device_names(void) {
  const char *refused[] = {"policy",     "__rpcs",    "logging",   "relays", "session_mutexes", "profiles",
                           "cached_pks", "policy_v2", "heartbeat", "Relays", "POLICY",          "HeartBeat",
                           "a.b",        "pump.",     ".pump",     "__e",    "__",              "__Pump"};
  bool shared = true;
  for (size_t i = 0; i < sizeof(refused) / sizeof(refused[0]); i++) {
    shared = shared && !noports_device_has_own_namespace(refused[i]) &&
             ask_namespace_is(refused[i], true, "sshnp") && ask_namespace_is(refused[i], false, "sshnp");
  }
  const char *own[] = {"pump", "valve", "Pump", "relayss", "policy2", "my_policy", "_e", "e__", "heartbeats"};
  bool named = true;
  for (size_t i = 0; i < sizeof(own) / sizeof(own[0]); i++) {
    if (!noports_device_has_own_namespace(own[i])) {
      printf("  %s may not name its own namespace\n", own[i]);
      named = false;
    }
  }
  char line[256];
  noports_policy_names_line(line, sizeof(line), "relays", true);
  check(shared && named &&
            text_is(line, "This daemon uses the key names every device shares, as its device name keeps them: "
                          "policy checks ask under __rpcs.sshnp"),
        S29);
}

static void test_wide_ask_refused(void) {
  char unsent[96];
  noports_policy_refusal_reason(unsent, sizeof(unsent), "sshnp", false);
  char unanswered[96];
  noports_policy_refusal_reason(unanswered, sizeof(unanswered), "sshnp", true);
  check(ask_namespace_is("pump", false, "sshnp") && text_is(unsent, "could not ask under __rpcs.sshnp") &&
            text_is(unanswered, "no answer came under __rpcs.sshnp") && noports_policy_hint_narrow("pump", false) &&
            text_is(NOPORTS_POLICY_NARROW_HINT, "This daemon uses only the key names every device shares. A device "
                                                "whose enrollment has access only to its own namespaces needs the "
                                                "Dart daemon."),
        S33);
  check(!noports_policy_hint_narrow("pump", true) && !noports_policy_hint_narrow("relays", false) &&
            !noports_policy_hint_narrow("relays", true),
        "when the daemon asks under its device's name, or its device's name keeps the names every device shares, "
        "then a refused ask's log does not point to the Dart daemon");
}

static void test_answers_to_its_own_id(void) {
  bool decides = noports_policy_answer_of("@policy", "@policy", 7, 7) == NOPORTS_POLICY_ANSWER_PENDING &&
                 noports_policy_answer_of("@Policy", "@policy", 7, 7) == NOPORTS_POLICY_ANSWER_PENDING;
  bool others = noports_policy_answer_of("@other", "@policy", 7, 7) == NOPORTS_POLICY_ANSWER_NOT_POLICY &&
                noports_policy_answer_of(NULL, "@policy", 7, 7) == NOPORTS_POLICY_ANSWER_NOT_POLICY &&
                noports_policy_answer_of("@policy", "@policy", 6, 7) == NOPORTS_POLICY_ANSWER_OTHER_ID &&
                noports_policy_answer_of("@policy", "@policy", 8, 7) == NOPORTS_POLICY_ANSWER_OTHER_ID;
  bool repeat_ignored = noports_policy_answer_of("@policy", "@policy", 7, 0) == NOPORTS_POLICY_ANSWER_OTHER_ID &&
                        noports_policy_answer_of("@policy", "@policy", 0, 0) == NOPORTS_POLICY_ANSWER_OTHER_ID;
  check(decides && others && repeat_ignored, S34);
}

static void test_oldest_dropped_when_full(void) {
  noports_policy_cache cache;
  noports_policy_cache_init(&cache, 2);
  noports_policy_decision allowed = decision(true, "localhost:22");
  noports_policy_cache_store(&cache, "@one", &allowed, 1000);
  noports_policy_cache_store(&cache, "@two", &allowed, 2000);
  noports_policy_cache_store(&cache, "@three", &allowed, 3000);

  noports_policy_decision got;
  memset(&got, 0, sizeof(got));
  bool oldest = noports_policy_cache_lookup(&cache, "@one", 4000, &got);
  noports_policy_decision_free(&got);
  bool newest = noports_policy_cache_lookup(&cache, "@three", 4000, &got);
  noports_policy_decision_free(&got);
  check(!oldest && newest,
        "when more clients are checked within 15 seconds than the cache holds, then the oldest decision is dropped");
  noports_policy_decision_free(&allowed);
  noports_policy_cache_free(&cache);
}

static void test_size_zero(void) {
  noports_policy_cache cache;
  check(noports_policy_cache_init(&cache, 0) == 0, "a cache of size 0 can be set up");
  noports_policy_decision allowed = decision(true, "localhost:22");
  noports_policy_cache_store(&cache, "@alice", &allowed, 1000);
  noports_policy_decision got;
  memset(&got, 0, sizeof(got));
  check(!noports_policy_cache_lookup(&cache, "@alice", 1001, &got),
        "when the operator sets the cache size to 0, then every request is checked");
  noports_policy_decision_free(&allowed);
  noports_policy_cache_free(&cache);
}

static void test_size_cap(void) {
  noports_policy_cache cache;
  check(noports_policy_cache_init(&cache, NOPORTS_POLICY_CACHE_MAX_SIZE) == 0,
        "the operator can set the cache size up to the cap");
  noports_policy_cache_free(&cache);
  check(noports_policy_cache_init(&cache, NOPORTS_POLICY_CACHE_MAX_SIZE + 1) != 0,
        "when the operator sets a cache size above the cap, then the daemon refuses to start");
}

static void test_decrypt_failure(void) {
  check(!noports_policy_resend_after_decrypt_failure(true, "@carol", "@policy"),
        "when @carol sends a notification the daemon can't decrypt, then the daemon doesn't send its pending policy "
        "check again");
  check(noports_policy_resend_after_decrypt_failure(true, "@policy", "@policy"),
        "when @policy's answer can't be decrypted, then the daemon sends its pending policy check again");
  check(!noports_policy_resend_after_decrypt_failure(false, "@policy", "@policy"),
        "with no policy check pending, the daemon sends nothing");
  check(!noports_policy_resend_after_decrypt_failure(true, NULL, "@policy"),
        "a notification with no sender sends nothing");
}

static void test_reconnect_after_decrypt_failure(void) {
  check(noports_reconnect_after_decrypt_failure(-1, 1000),
        "given no worker reconnect after a decrypt failure yet, when a notification can't be decrypted, then the "
        "daemon reconnects the worker");
  check(noports_reconnect_after_decrypt_failure(1000, 1000 + NOPORTS_DECRYPT_RECONNECT_MS + 1000),
        "given no such reconnect in the last 30 seconds, when a notification can't be decrypted, then the daemon "
        "reconnects the worker");
  check(!noports_reconnect_after_decrypt_failure(1000, 1000 + NOPORTS_DECRYPT_RECONNECT_MS - 1),
        "given such a reconnect under 30 seconds ago, when another notification can't be decrypted, then the daemon "
        "doesn't reconnect");
  check(noports_reconnect_after_decrypt_failure(1000, 1000 + NOPORTS_DECRYPT_RECONNECT_MS),
        "given such a reconnect 30 seconds or more ago, when a notification can't be decrypted, then the daemon "
        "reconnects again");
}

static void test_reconnect_backoff(void) {
  check(noports_reconnect_backoff_ms(0) == 0,
        "given no failed reconnect attempt, when the daemon reconnects, then it doesn't pause first");
  check(noports_reconnect_backoff_ms(1) == 2500 && noports_reconnect_backoff_ms(2) == 5000 &&
            noports_reconnect_backoff_ms(3) == 10000,
        "given failed reconnect attempts in a row, when the daemon tries again, then it pauses twice as long as "
        "after the last one");
  check(noports_reconnect_backoff_ms(4) == NOPORTS_RECONNECT_BACKOFF_MAX_MS &&
            noports_reconnect_backoff_ms(10) == NOPORTS_RECONNECT_BACKOFF_MAX_MS &&
            noports_reconnect_backoff_ms(255) == NOPORTS_RECONNECT_BACKOFF_MAX_MS,
        "given many failed attempts, when the daemon tries again, then the pause never passes the cap, however "
        "long the atServer has been unreachable");
}

// Whether a daemon asking under ns takes each of own and none of others
static bool answered_only_under(const char *ns, const char *const *own, size_t own_len, const char *const *others,
                                size_t others_len) {
  bool ok = true;
  for (size_t i = 0; i < own_len; i++) {
    if (!noports_policy_is_answer_key(own[i], ns)) {
      printf("  %s: not taken: %s\n", ns, own[i]);
      ok = false;
    }
  }
  for (size_t i = 0; i < others_len; i++) {
    if (noports_policy_is_answer_key(others[i], ns)) {
      printf("  %s: taken: %s\n", ns, others[i]);
      ok = false;
    }
  }
  return ok;
}

static void test_answers_under_its_own_namespace(void) {
  const char *narrow_own[] = {"@d:success.7.auth_checks.__rpcs.valve.sshnp@p",
                              "@d:ACK.7.AUTH_CHECKS.__RPCS.VALVE.sshnp@p"};
  const char *narrow_others[] = {"@d:success.7.auth_checks.__rpcs.pump.sshnp@p",
                                 "@d:success.7.auth_checks.__rpcs.pumps.sshnp@p",
                                 "@d:success.7.auth_checks.__rpcs.sshnp@p",
                                 "@d:success.7.auth_checks.__rpcs.bigvalve.sshnp@p",
                                 "@d:success.7.auth_checks.__rpcs.valve.sshnp.pump.sshnp@p",
                                 "@d:success.7.auth_checkz.__rpcs.valve.sshnp@p",
                                 "@d:success.7.auth_checks.__rpcs.valve.sshnq@p",
                                 "@d:success.7.auth_checks.__rpcs@p",
                                 "@d:success.auth_checks.__rpcs.valve.sshnp@p",
                                 "@d:success..auth_checks.__rpcs.valve.sshnp@p",
                                 "@d:7.auth_checks.__rpcs.valve.sshnp@p",
                                 "@d:request.7.auth_checks.__rpcs.valve.sshnp@p",
                                 "success.7.auth_checks.__rpcs.valve.sshnp"};
  const char *wide_own[] = {"@d:nack.7.auth_checks.__rpcs.sshnp@p"};
  const char *wide_others[] = {"@d:nack.7.auth_checks.__rpcs.valve.sshnp@p",
                               "@d:nack.7.auth_checks.__rpcs.sshnp.pump.sshnp@p",
                               "@d:nack.7.auth_checkz.__rpcs.sshnp@p",
                               "@d:nack.7.auth_checks.__rpcs.sshnq@p"};
  char narrow_ns[64];
  char wide_ns[64];
  noports_policy_ask_namespace(narrow_ns, sizeof(narrow_ns), "Valve", true);
  noports_policy_ask_namespace(wide_ns, sizeof(wide_ns), "Valve", false);
  bool narrow = answered_only_under(narrow_ns, narrow_own, sizeof(narrow_own) / sizeof(narrow_own[0]), narrow_others,
                                    sizeof(narrow_others) / sizeof(narrow_others[0]));
  bool wide = answered_only_under(wide_ns, wide_own, sizeof(wide_own) / sizeof(wide_own[0]), wide_others,
                                  sizeof(wide_others) / sizeof(wide_others[0]));
  bool no_input = !noports_policy_is_answer_key(NULL, narrow_ns) && !noports_policy_is_answer_key(narrow_own[0], NULL);
  check(narrow && wide && no_input, "when the policy Atsign answers a check under a namespace other than the one it "
                                    "asked in, then the answer decides nothing");
}

static void test_names_the_pending_check(void) {
  check(noports_policy_names_check("@d:success.123.auth_checks.__rpcs.sshnp@p", 123) &&
            noports_policy_names_check("@d:success.123.auth_checks.__rpcs.valve.sshnp@p", 123) &&
            noports_policy_names_check("@d:NACK.123.AUTH_CHECKS.__RPCS.pump.sshnp@p", 123),
        "when an answer names the pending check's id, then it matches under any namespace");
  check(!noports_policy_names_check("@d:success.1234.auth_checks.__rpcs.sshnp@p", 123) &&
            !noports_policy_names_check("@d:success.0123.auth_checks.__rpcs.sshnp@p", 123) &&
            !noports_policy_names_check("@d:success.12.auth_checks.__rpcs.sshnp@p", 123) &&
            !noports_policy_names_check("@d:success.123.auth_checkz.__rpcs.sshnp@p", 123),
        "when an answer names another id, then it does not match");
  check(!noports_policy_names_check("@d:success.0.auth_checks.__rpcs.sshnp@p", 0) &&
            !noports_policy_names_check(NULL, 123),
        "when no check is pending, then nothing matches");
  const char *siblings[] = {"@d:success.77.auth_checks.__rpcs.sshnp@policy",
                            "@d:ack.77.auth_checks.__rpcs.valve.sshnp@policy"};
  bool debug_only = true;
  for (size_t i = 0; i < sizeof(siblings) / sizeof(siblings[0]); i++) {
    debug_only = debug_only && noports_policy_answer_of("@policy", "@policy", 77, 5) != NOPORTS_POLICY_ANSWER_PENDING &&
                 !noports_policy_names_check(siblings[i], 5) && !noports_policy_names_check(siblings[i], 0);
  }
  check(debug_only, S43);
}

static void test_reserved_names_match_the_spec(void) {
  bool all = spec_reserved_names_are(noports_reserved_device_names, noports_reserved_device_names_len);
  for (size_t i = 0; i < noports_reserved_device_names_len; i++) {
    if (noports_device_has_own_namespace(noports_reserved_device_names[i])) {
      printf("  %s has a namespace of its own\n", noports_reserved_device_names[i]);
      all = false;
    }
  }
  check(all, "the labels scenario 29 of the device grants spec lists are the ones that keep the names every device "
             "shares");
}

int main(void) {
  test_reuse_within_ttl();
  test_denial_reused();
  test_asks_again_after_ttl();
  test_cooldown();
  test_cooldown_forgets_least_recent();
  test_wait_cap();
  test_narrow_asks_under_its_device();
  test_narrow_refuses_unanswered();
  test_refused_device_names();
  test_reserved_names_match_the_spec();
  test_wide_ask_refused();
  test_answers_to_its_own_id();
  test_answers_under_its_own_namespace();
  test_names_the_pending_check();
  test_oldest_dropped_when_full();
  test_size_zero();
  test_size_cap();
  test_decrypt_failure();
  test_reconnect_after_decrypt_failure();
  test_reconnect_backoff();
  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
