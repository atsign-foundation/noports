// Given a daemon in policy mode, with policy service @policy and authorised
// client @alice: its decision cache, sender cooldown, its two asks and when it
// gives up, and its reaction to a notification it can't decrypt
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

#define S16 "16 A daemon whose policy check has no decision after 5 seconds asks again under today's key name"
#define S29 "29 A daemon whose device name enrolling refuses keeps today's key names"
#define S33 "33 A daemon whose second ask is refused, or whose asks both go unanswered, refuses the client"
#define S34 "34 The first answer to either ask decides a policy check"

static void test_refused_device_names(void) {
  const char *refused[] = {"policy",     "__rpcs",    "logging", "relays",  "session_mutexes", "profiles",
                           "cached_pks", "policy_v2", "heartbeat", "Relays", "POLICY",         "HeartBeat",
                           "a.b",        "pump.",     ".pump",   "__e",     "__",              "__Pump"};
  for (size_t i = 0; i < sizeof(refused) / sizeof(refused[0]); i++) {
    char what[256];
    snprintf(what, sizeof(what), S29 ": %s asks only under sshnp", refused[i]);
    check(!noports_device_has_own_namespace(refused[i]), what);
  }
  const char *own[] = {"pump", "valve", "Pump", "relayss", "policy2", "my_policy", "_e", "e__", "heartbeats"};
  for (size_t i = 0; i < sizeof(own) / sizeof(own[0]); i++) {
    char what[256];
    snprintf(what, sizeof(what), S29 ": %s asks under its own namespace", own[i]);
    check(noports_device_has_own_namespace(own[i]), what);
  }
  for (int64_t t = 0; t <= 15000; t += 100) {
    if (noports_policy_step_at(0, t, false) == NOPORTS_POLICY_ASK_AGAIN) {
      check(false, S29 ": a check under sshnp alone never asks again");
      return;
    }
  }
  check(noports_policy_step_at(0, 14999, false) == NOPORTS_POLICY_WAITING &&
            noports_policy_step_at(0, 15000, false) == NOPORTS_POLICY_GIVE_UP,
        S29 ": a check under sshnp alone never asks again, and gives up 15 seconds after its ask");
  char reason[160];
  noports_policy_give_up_reason(reason, sizeof(reason), "sshnp", NULL, false);
  check(strcmp(reason, "no answer came under __rpcs.sshnp") == 0,
        S29 ": its refusal says no answer came under __rpcs.sshnp");
}

static void test_reask(void) {
  char ns[32];
  int n = noports_device_namespace(ns, sizeof(ns), "Pump", "sshnp");
  check(n == (int)strlen("pump.sshnp") && strcmp(ns, "pump.sshnp") == 0,
        S16 ": the first ask is under pump.sshnp, lower-cased, so the answer to it is too");
  check(noports_device_namespace(NULL, 0, "pump", "sshnp") == (int)strlen("pump.sshnp") &&
            noports_device_namespace(ns, sizeof(ns), NULL, "sshnp") == -1,
        S16 ": the namespace's length can be asked for first, and a missing device name is refused");
  check(noports_policy_step_at(1000, 5999, true) == NOPORTS_POLICY_WAITING,
        S16 ": before 5 seconds the daemon waits");
  check(noports_policy_step_at(1000, 6000, true) == NOPORTS_POLICY_ASK_AGAIN,
        S16 ": 5 seconds after the first ask, with no decision, it asks again");
  check(noports_policy_answer_of("@policy", "@policy", 8, 7, 8) == NOPORTS_POLICY_ANSWER_SECOND,
        S16 ": the policy service's answer to the second ask decides the request");
}

static void test_give_up(void) {
  check(noports_policy_step_at(1000, 15999, false) == NOPORTS_POLICY_WAITING &&
            noports_policy_step_at(1000, 16000, false) == NOPORTS_POLICY_GIVE_UP,
        S33 ": the daemon refuses the request 15 seconds after its first ask");
  bool asked_a_third_time = false;
  for (int64_t t = 5000; t <= 20000; t += 100) {
    asked_a_third_time = asked_a_third_time || noports_policy_step_at(0, t, false) == NOPORTS_POLICY_ASK_AGAIN;
  }
  check(!asked_a_third_time, S33 ": once it has asked again it asks no third time");
  check(noports_policy_step_at(0, 15000, true) == NOPORTS_POLICY_GIVE_UP,
        S33 ": a check that reaches 15 seconds without asking again gives up rather than ask");
  char reason[160];
  noports_policy_give_up_reason(reason, sizeof(reason), "pump.sshnp", "sshnp", false);
  check(strcmp(reason, "no answer came under __rpcs.pump.sshnp, and it could not ask under __rpcs.sshnp") == 0,
        S33 ": when the second ask was refused, it logs that no answer came under __rpcs.pump.sshnp and that it "
            "could not ask under __rpcs.sshnp");
  noports_policy_give_up_reason(reason, sizeof(reason), "pump.sshnp", "sshnp", true);
  check(strcmp(reason, "no answer came under __rpcs.pump.sshnp, and none came under __rpcs.sshnp either") == 0,
        S33 ": when both asks went unanswered, it logs that no answer came under __rpcs.pump.sshnp, and none "
            "came under __rpcs.sshnp either");
}

static void test_first_answer_decides(void) {
  check(noports_policy_answer_of("@policy", "@policy", 7, 7, 8) == NOPORTS_POLICY_ANSWER_FIRST &&
            noports_policy_answer_of("@policy", "@policy", 8, 7, 8) == NOPORTS_POLICY_ANSWER_SECOND,
        S34 ": an answer from the policy Atsign to either ask is taken");
  check(noports_policy_answer_of("@policy", "@policy", 8, 0, 0) == NOPORTS_POLICY_ANSWER_UNKNOWN_ID,
        S34 ": once the first answer has decided and the check is gone, the answer to the second ask is ignored");
  check(noports_policy_answer_of("@mallory", "@policy", 7, 7, 8) == NOPORTS_POLICY_ANSWER_NOT_POLICY &&
            noports_policy_answer_of("@mallory", "@policy", 8, 7, 8) == NOPORTS_POLICY_ANSWER_NOT_POLICY &&
            noports_policy_answer_of(NULL, "@policy", 7, 7, 8) == NOPORTS_POLICY_ANSWER_NOT_POLICY,
        S34 ": an answer from any Atsign but the policy Atsign decides nothing");
  check(noports_policy_answer_of("@Policy", "@policy", 7, 7, 8) == NOPORTS_POLICY_ANSWER_FIRST,
        S34 ": the policy Atsign is recognised in any case");
  check(noports_policy_answer_of("@policy", "@policy", 9, 7, 8) == NOPORTS_POLICY_ANSWER_UNKNOWN_ID &&
            noports_policy_answer_of("@policy", "@policy", 6, 7, 0) == NOPORTS_POLICY_ANSWER_UNKNOWN_ID,
        S34 ": an answer naming a request id that is neither of the check's two decides nothing");
  check(noports_policy_answer_of("@policy", "@policy", 0, 7, 0) == NOPORTS_POLICY_ANSWER_UNKNOWN_ID,
        S34 ": an answer naming request id 0 does not match a second ask not yet sent");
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
  check(!noports_policy_resend_after_decrypt_failure(true, false, "@carol", "@policy"),
        "when @carol sends a notification the daemon can't decrypt, then the daemon doesn't send its pending policy "
        "check again");
  check(noports_policy_resend_after_decrypt_failure(true, false, "@policy", "@policy"),
        "when @policy's answer can't be decrypted, then the daemon sends its pending policy check again");
  check(!noports_policy_resend_after_decrypt_failure(false, false, "@policy", "@policy"),
        "with no policy check pending, the daemon sends nothing");
  check(!noports_policy_resend_after_decrypt_failure(true, false, NULL, "@policy"),
        "a notification with no sender sends nothing");
  check(noports_policy_resend_after_decrypt_failure(true, false, "@policy", "@policy"),
        S33 ": while only the first ask is out, a decrypt failure from the policy Atsign sends the first ask again");
  check(!noports_policy_resend_after_decrypt_failure(true, true, "@policy", "@policy"),
        S33 ": once two asks are out, the second sent or refused, a decrypt failure sends no third");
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

int main(void) {
  test_reuse_within_ttl();
  test_denial_reused();
  test_asks_again_after_ttl();
  test_cooldown();
  test_cooldown_forgets_least_recent();
  test_refused_device_names();
  test_reask();
  test_give_up();
  test_first_answer_decides();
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
