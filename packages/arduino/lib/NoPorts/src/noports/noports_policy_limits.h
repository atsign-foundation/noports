#ifndef NOPORTS_POLICY_LIMITS_H
#define NOPORTS_POLICY_LIMITS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// How long a policy decision is reused for its client
#define NOPORTS_POLICY_CACHE_TTL_MS 15000

// How many decisions are held by default, and at most
#define NOPORTS_POLICY_CACHE_DEFAULT_SIZE 8
#define NOPORTS_POLICY_CACHE_MAX_SIZE 64

// How many senders' last checks are remembered, and how far apart one
// sender's checks of the same kind must be
#define NOPORTS_POLICY_COOLDOWN_SLOTS 8
#define NOPORTS_POLICY_COOLDOWN_MS 2000

// How long after its first ask a policy check with no decision asks again,
// and gives up
#define NOPORTS_POLICY_REASK_MS 5000
#define NOPORTS_POLICY_WAIT_MS 15000

// Longest atSign, and the buffer holding one in canonical form
#define NOPORTS_ATSIGN_MAX_LEN 55
#define NOPORTS_ATSIGN_BUFFER_LEN (NOPORTS_ATSIGN_MAX_LEN + 2)

typedef struct {
  bool authorized;
  char **permit_open;
  size_t permit_open_len;
} noports_policy_decision;

typedef struct {
  bool used;
  char atsign[NOPORTS_ATSIGN_BUFFER_LEN];
  int64_t checked_at_ms;
  noports_policy_decision decision;
} noports_policy_cache_entry;

typedef struct {
  noports_policy_cache_entry *entries;
  size_t size;
} noports_policy_cache;

typedef enum {
  NOPORTS_POLICY_CHECK_PING = 0,
  NOPORTS_POLICY_CHECK_NPT = 1,
} noports_policy_check_kind;

typedef struct {
  bool used;
  char atsign[NOPORTS_ATSIGN_BUFFER_LEN];
  bool checked[2];
  int64_t checked_at_ms[2];
} noports_policy_cooldown_slot;

typedef struct {
  noports_policy_cooldown_slot slots[NOPORTS_POLICY_COOLDOWN_SLOTS];
} noports_policy_cooldown;

/**
 * @brief Write atsign to out in canonical form: one leading '@', lower case,
 * no dots.
 *
 * @return int 0 on success, non-zero if atsign is empty, holds a character no
 * atSign may hold, or doesn't fit in out_len
 */
int noports_normalize_atsign(const char *atsign, char *out, size_t out_len);

/**
 * @brief Whether a and b name the same atSign.
 */
bool noports_atsign_equals(const char *a, const char *b);

/**
 * @brief Free the permitOpen rules a decision holds.
 */
void noports_policy_decision_free(noports_policy_decision *decision);

/**
 * @brief Prepare a cache holding up to size decisions; a size of 0 holds
 * none, so every request is checked.
 *
 * @return int 0 on success, non-zero if size is above
 * NOPORTS_POLICY_CACHE_MAX_SIZE or the entries can't be allocated
 */
int noports_policy_cache_init(noports_policy_cache *cache, size_t size);

/**
 * @brief Free every decision the cache holds, and its entries.
 */
void noports_policy_cache_free(noports_policy_cache *cache);

/**
 * @brief Copy into decision the decision for atsign checked less than
 * NOPORTS_POLICY_CACHE_TTL_MS before now_ms, if the cache holds one.
 *
 * @return bool true when the cache held a decision; the copy is the caller's
 * to free with noports_policy_decision_free
 */
bool noports_policy_cache_lookup(noports_policy_cache *cache, const char *atsign, int64_t now_ms,
                                 noports_policy_decision *decision);

/**
 * @brief Hold a copy of decision for atsign, checked at now_ms, replacing any
 * decision already held for atsign, or else the oldest when the cache is
 * full. Does nothing for a cache of size 0.
 *
 * @return int 0 on success, non-zero if the copy can't be made
 */
int noports_policy_cache_store(noports_policy_cache *cache, const char *atsign,
                               const noports_policy_decision *decision, int64_t now_ms);

/**
 * @brief Forget every sender.
 */
void noports_policy_cooldown_init(noports_policy_cooldown *cooldown);

/**
 * @brief Whether a check of the given kind for atsign may go ahead at now_ms,
 * its last one being at least NOPORTS_POLICY_COOLDOWN_MS earlier; when it
 * may, records now_ms as its last, replacing the sender active longest ago
 * when the table is full.
 */
bool noports_policy_cooldown_allows(noports_policy_cooldown *cooldown, const char *atsign,
                                    noports_policy_check_kind kind, int64_t now_ms);

/**
 * @brief Whether device_name may name its own namespace, "<device>.sshnp":
 * false when, lower-cased, it holds a '.', starts with "__", or is one of
 * policy, __rpcs, logging, relays, session_mutexes, profiles, cached_pks,
 * policy_v2 and heartbeat.
 */
bool noports_device_has_own_namespace(const char *device_name);

/**
 * @brief Write "<device_name>.<ns>" to out, snprintf-style, with device_name
 * lower-cased.
 *
 * @return int the length needed without its NUL, or -1 when device_name or ns
 * is NULL
 */
int noports_device_namespace(char *out, size_t out_len, const char *device_name, const char *ns);

typedef enum {
  NOPORTS_POLICY_WAITING = 0,
  NOPORTS_POLICY_ASK_AGAIN = 1,
  NOPORTS_POLICY_GIVE_UP = 2,
} noports_policy_step;

/**
 * @brief What a policy check first asked at started_ms does at now_ms: gives
 * up from NOPORTS_POLICY_WAIT_MS on; otherwise asks again from
 * NOPORTS_POLICY_REASK_MS on, when may_ask_again; otherwise waits.
 */
noports_policy_step noports_policy_step_at(int64_t started_ms, int64_t now_ms, bool may_ask_again);

typedef enum {
  NOPORTS_POLICY_ANSWER_NOT_POLICY = 0,
  NOPORTS_POLICY_ANSWER_UNKNOWN_ID = 1,
  NOPORTS_POLICY_ANSWER_FIRST = 2,
  NOPORTS_POLICY_ANSWER_SECOND = 3,
} noports_policy_answer;

/**
 * @brief Which of a policy check's asks an answer from `from` naming req_id
 * answers. first_id and second_id are the asks' request ids, 0 for an ask not
 * sent; a req_id of 0 answers neither.
 */
noports_policy_answer noports_policy_answer_of(const char *from, const char *policy_atsign, uint32_t req_id,
                                               uint32_t first_id, uint32_t second_id);

/**
 * @brief Write why a policy check gave up to out, snprintf-style: no answer
 * came under "__rpcs.<first_ns>"; when second_ns is not NULL, also that the
 * daemon could not ask under "__rpcs.<second_ns>" or, when second_sent, that
 * no answer came there either.
 *
 * @return int the length needed without its NUL, or -1 when first_ns is NULL
 */
int noports_policy_give_up_reason(char *out, size_t out_len, const char *first_ns, const char *second_ns,
                                  bool second_sent);

/**
 * @brief Whether a notification from `from` that couldn't be decrypted should
 * have the pending policy check's first ask sent again: only when one is
 * pending, it has not yet asked again, and `from` is the policy atSign.
 */
bool noports_policy_resend_after_decrypt_failure(bool pending, bool asked_again, const char *from,
                                                 const char *policy_atsign);

// How long after reconnecting the worker for a decrypt failure before another
// decrypt failure may reconnect it again
#define NOPORTS_DECRYPT_RECONNECT_MS 30000

/**
 * @brief Whether a decrypt failure at now_ms should reconnect the worker, the
 * last reconnect for one being at last_ms (negative when there has been none).
 */
bool noports_reconnect_after_decrypt_failure(int64_t last_ms, int64_t now_ms);

// Longest pause before a reconnect attempt. It sits inside loop(), so with
// the heap wait and the connect it must stay well under the sketch's task
// watchdog (60 s)
#define NOPORTS_RECONNECT_BACKOFF_MAX_MS 15000

/**
 * @brief Milliseconds to pause before the next reconnect attempt, the last
 * `failures` attempts (monitor or worker, in a row, until either succeeds)
 * having failed: none after none, else 2.5 s doubling with each failure up
 * to NOPORTS_RECONNECT_BACKOFF_MAX_MS.
 */
uint32_t noports_reconnect_backoff_ms(uint8_t failures);

#ifdef __cplusplus
}
#endif

#endif
