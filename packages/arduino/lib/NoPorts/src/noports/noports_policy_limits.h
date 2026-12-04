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

// How long one policy check may wait without progress, and in all
#define NOPORTS_POLICY_WAIT_MS 10000
#define NOPORTS_POLICY_WAIT_CAP_MS 30000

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
 * @brief Whether a policy check started at started_ms, whose last progress was
 * at progress_ms, has waited long enough at now_ms: NOPORTS_POLICY_WAIT_MS
 * after its last progress, or NOPORTS_POLICY_WAIT_CAP_MS after it started.
 */
bool noports_policy_wait_over(int64_t started_ms, int64_t progress_ms, int64_t now_ms);

// The labels other keys use, which a device's name may not be
extern const char *const noports_reserved_device_names[];
extern const size_t noports_reserved_device_names_len;

/**
 * @brief Whether device_name may name its own namespace, "<device>.sshnp":
 * false when, lower-cased, it holds a '.', starts with "__", or is one of
 * noports_reserved_device_names.
 */
bool noports_device_has_own_namespace(const char *device_name);

/**
 * @brief Whether a daemon for device_name asks its policy checks under its
 * device's namespace: only when narrow, its enrollment holding only the
 * device's own namespaces, and the name may name its own namespace.
 */
bool noports_policy_names_device(const char *device_name, bool narrow);

/**
 * @brief Write the namespace a daemon for device_name asks its policy checks
 * under to out, snprintf-style: "<device_name>.sshnp", lower-cased, when
 * noports_policy_names_device, else "sshnp".
 *
 * @return int the length needed without its NUL, or -1 when device_name is
 * NULL
 */
int noports_policy_ask_namespace(char *out, size_t out_len, const char *device_name, bool narrow);

/**
 * @brief Whether key answers a policy check asked under "__rpcs.<ns>": a
 * "<ack|nack|success|error>.<req_id>.auth_checks.__rpcs.<ns>@<atsign>" key,
 * compared folded.
 */
bool noports_policy_is_answer_key(const char *key, const char *ns);

/**
 * @brief Write the line a daemon logs at start, saying which key names it
 * uses and where its policy checks ask, to out, snprintf-style.
 *
 * @return int the length needed without its NUL, or -1 when device_name is
 * NULL
 */
int noports_policy_names_line(char *out, size_t out_len, const char *device_name, bool narrow);

/**
 * @brief Write why a policy check refused its client to out, snprintf-style:
 * no answer came under "__rpcs.<ns>" when sent, else it could not ask there.
 */
int noports_policy_refusal_reason(char *out, size_t out_len, const char *ns, bool sent);

// Logged when an ask that a narrow enrollment could not write is not sent
#define NOPORTS_POLICY_NARROW_HINT                                                                                    \
  "This daemon uses only the key names every device shares. A device whose enrollment has access only to its own "  \
  "namespaces needs the Dart daemon."

/**
 * @brief Whether a daemon whose ask could not be sent logs
 * NOPORTS_POLICY_NARROW_HINT: only when it asked under the names every device
 * shares and its device's name may name its own namespace.
 */
bool noports_policy_hint_narrow(const char *device_name, bool narrow);

typedef enum {
  NOPORTS_POLICY_ANSWER_NOT_POLICY = 0,
  NOPORTS_POLICY_ANSWER_OTHER_ID = 1,
  NOPORTS_POLICY_ANSWER_PENDING = 2,
} noports_policy_answer;

/**
 * @brief Whether an answer from `from` naming req_id answers the pending
 * check, whose request id is pending_id, 0 when none is pending.
 */
noports_policy_answer noports_policy_answer_of(const char *from, const char *policy_atsign, uint32_t req_id,
                                               uint32_t pending_id);

/**
 * @brief Whether key names the pending check, whose request id is pending_id,
 * under any namespace: it holds ".<pending_id>.auth_checks.__rpcs.", compared
 * folded. False when pending_id is 0, as when no check is pending.
 */
bool noports_policy_names_check(const char *key, uint32_t pending_id);

/**
 * @brief Whether a notification from `from` that couldn't be decrypted should
 * have the pending policy check sent again: only when one is pending and
 * `from` is the policy atSign.
 */
bool noports_policy_resend_after_decrypt_failure(bool pending, const char *from, const char *policy_atsign);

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
