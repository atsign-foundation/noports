/**
 * @file noports_daemon.h
 * @brief Main NoPorts daemon class for Arduino/ESP32
 *
 * This is the primary interface. It mirrors the flow of main.c and daemon.c
 * from the C sshnpd, adapted for Arduino's setup()/loop() paradigm.
 *
 * Usage:
 *   1. Create a NoPortsDaemon instance
 *   2. Configure it with a NoPortsConfig
 *   3. Call begin() in setup() – this authenticates and starts monitoring
 *   4. Call loop() in loop() – this processes incoming notifications
 *   5. Optionally call stop() to shut down
 */

#ifndef NOPORTS_DAEMON_H
#define NOPORTS_DAEMON_H

#include <Arduino.h>
#include "noports_config.h"
#include "noports_policy_limits.h"
#include "noports_relay.h"
#include "noports_enrollment_signature.h"

// The `_apsk` record a relay's client signed its session request with,
// verified, and the atServer that holds it
struct ClientSigningKey {
  char    *signing_key;        // NULL when the session isn't watched
  char     atserver_host[254]; // empty until found
  uint16_t atserver_port;
  bool     due;                // to be checked this round
  bool     ending;             // found withdrawn, its relay told to stop
  uint8_t  backoff;            // rounds skipped after its last check that couldn't tell
  uint8_t  skip_rounds;        // rounds still to skip
};

// Maximum concurrent relays (limited by memory/sockets)
// S3 has more SRAM/PSRAM and a larger lwIP PCB pool (see sdkconfig.defaults.s3)
#ifdef ESP32S3_2432S028R
#define NOPORTS_MAX_RELAYS 6
#else
#define NOPORTS_MAX_RELAYS 5
#endif

// ---------------------------------------------------------------------------
// Policy-service RPC pending state
// ---------------------------------------------------------------------------

/** Type of request pending policy authorization */
enum NoPortsPolicyPendingType {
  NOPORTS_POLICY_NONE = 0,
  NOPORTS_POLICY_PING,   ///< awaiting auth for a ping response
  NOPORTS_POLICY_NPT,    ///< awaiting auth for an NPT tunnel request
};

/**
 * @brief Holds the state of a single in-flight policy authorisation check.
 *
 * Only one check can be outstanding at a time on the ESP32.
 * The asks are sent via the worker; the answers arrive on the monitor
 * (key pattern: @device:<type>.<reqId>.auth_checks.__rpcs.<ns>@policy_atsign,
 * <ns> being <device>.sshnp or sshnp).
 */
struct NoPortsPolicyPending {
  bool                     in_use;
  NoPortsPolicyPendingType type;
  uint32_t                 first_req_id;
  uint32_t                 second_req_id;   ///< 0 until the second ask is sent
  bool                     asked_again;     ///< the second ask was due and tried
  int64_t                  started_at_ms;   ///< when the first ask was sent
  char                     requesting_atsign[64];
  void                    *envelope;   ///< cJSON* for NPT, nullptr for ping
};

/**
 * @brief NoPorts daemon states
 */
enum NoPortsDaemonState {
  DAEMON_UNINITIALIZED,
  DAEMON_INITIALIZING,
  DAEMON_AUTHENTICATING,
  DAEMON_MONITORING,
  DAEMON_ERROR,
  DAEMON_STOPPED,
};

/**
 * @brief The main daemon class
 *
 * Encapsulates all the global state from the C sshnpd (atclient, monitor,
 * signing keys, etc.) into a single class suitable for Arduino.
 */
class NoPortsDaemon {
public:
  NoPortsDaemon();
  ~NoPortsDaemon();

  /**
   * @brief Initialize and start the daemon
   *
   * Performs the equivalent of sshnpd main():
   *   1. Validates config
   *   2. Loads/populates atKeys
   *   3. PKAM authenticates the monitor connection
   *   4. PKAM authenticates the worker connection
   *   5. Publishes device info (unless hide=true)
   *   6. Starts monitoring for notifications
   *
   * @param config Configuration (copied internally)
   * @return true on success, false on failure
   */
  bool begin(const NoPortsConfig &config);

  /**
   * @brief Process one iteration of the monitor loop
   *
   * Call this from Arduino's loop(). It checks for incoming notifications
   * and dispatches handlers (ping, npt_request, etc.)
   *
   * This is non-blocking with a configurable timeout. It is the equivalent
   * of one iteration of main_loop() from daemon.c.
   */
  void loop();

  /**
   * @brief Gracefully stop the daemon
   */
  void stop();

  /**
   * @brief Tell the daemon the network came back after an outage (WiFi
   * re-associated, new DHCP lease). Both atServer connections are then
   * assumed stale: the monitor is reconnected at once and the worker is
   * checked with a heartbeat, instead of waiting for their timeouts.
   */
  void notifyNetworkChanged();

  /**
   * @brief Check if the daemon is running
   */
  bool isRunning() const;

  /**
   * @brief Get current daemon state
   */
  NoPortsDaemonState getState() const;

  /**
   * @brief Get number of active relays
   */
  uint8_t getActiveRelayCount() const;

  /**
   * @brief Get aggregate throughput across all active relays
   * @param bytes_in  Total bytes RVD->local (downloaded)
   * @param bytes_out Total bytes local->RVD (uploaded)
   */
  void getThroughput(uint32_t &bytes_in, uint32_t &bytes_out) const;

  /**
   * @brief Get the last error message
   */
  const char* getLastError() const;

  /**
   * @brief Get consecutive atServer connection failure count (monitor or
   * worker). Resets to 0 when the monitor reconnects. Triggers ESP.restart()
   * when it reaches NOPORTS_MAX_RECONNECT_FAILURES.
   */
  uint8_t getReconnectFailures() const;

  /**
   * @brief Seconds since the monitor last delivered anything from the
   * atServer (a notification, its stats push, or a reply to the daemon's
   * heartbeat). Normally under 20; past NOPORTS_MONITOR_NOOP_TIMEOUT_MS the
   * monitor is reconnected.
   */
  uint32_t getMonitorSilentSecs() const;

  /**
   * @brief Get current number of relay TCP sockets in use
   */
  int getRelayPcbCount() const;

  /**
   * @brief Get the maximum number of relay TCP sockets allowed (platform-dependent)
   */
  int getRelayPcbMax() const;

  /**
   * @brief Get relay task CPU busyness percentage (0-100).
   *        Time-weighted: measures fraction of wall-clock time where data was
   *        actually forwarded, over a 1-second rolling window.
   *        Returns 0 when no relay session is active.
   */
  uint8_t getRelayCpuPct() const;

  /**
   * @brief Set worker TLS keep-alive interval.
   *        A heartbeat is sent on the worker connection every @p ms
   *        milliseconds to prevent intermediate NAT/firewall tables
   *        from expiring the session.  Set to 0 to disable.
   */
  void setWorkerKeepaliveMs(uint32_t ms);

  /**
   * @brief Set maximum concurrent relay sub-connections (1–5, default 2).
   *        Takes effect on the next NPT request; does not affect running sessions.
   */
  // Max TCP session slots per relay task (1–4, default 2).
  // Each slot = one rvd socket + one local socket.
  // The relay PCB budget check enforces the hardware limit independently.
  void setMaxRelays(uint8_t max) { _max_relays = (max >= 1 && max <= NOPORTS_MAX_RELAYS) ? max : NOPORTS_MAX_RELAYS; }
  uint8_t getMaxRelays() const { return _max_relays; }

private:
  // Daemon state
  NoPortsDaemonState _state;
  NoPortsConfig      _config;
  volatile bool      _should_run;
  char               _last_error[128];

  // atProtocol handles — stored as opaque pointers so the header
  // doesn't pull in the full atSDK type definitions.
  // The .cpp file casts these to the proper types.
  void *_monitor_ctx;       // atclient (monitor)
  void *_worker_ctx;        // atclient (worker)
  void *_atkeys;            // atclient_atkeys
  void *_signing_key;       // atchops_rsa_key_private_key (encrypt key, for notification signing)
  void *_pkam_signing_key;  // atchops_rsa_key_private_key (APKAM key, for ESCR auth)
  void *_monitor_options;   // atclient_authenticate_options
  void *_worker_options;    // atclient_authenticate_options

  // Ping response (pre-built JSON string)
  char *_ping_response;

  // Monitor regex
  char *_monitor_regex;

  // Root server (atDirectory), or the reverse proxy when _via_proxy is set
  char     _root_host[254];
  uint16_t _root_port;
  // 'proxy:' root spec — _root_host:_root_port IS the atServer address
  // (via a protocol-aware reverse proxy); no atDirectory lookups at all
  bool     _via_proxy;

  // Resolved atServer address — populated once at startup via atdirectory_lookup_once().
  // Subsequent pkam_authenticate calls use this directly, avoiding a root TLS
  // connection on every monitor/worker reconnect.  Empty string = not yet resolved.
  char     _atserver_host[254];
  uint16_t _atserver_port;

  // Active relays
  NoPortsRelay _relays[NOPORTS_MAX_RELAYS];
  uint8_t      _relay_count;

  // The signing key of each relay's client, by slot, and when they were last
  // checked
  ClientSigningKey _client_keys[NOPORTS_MAX_RELAYS];
  uint32_t         _last_key_check_ms;

  // Timeout tracking
  uint32_t _timeout_counter;       // consecutive monitor reads that returned nothing
  bool     _monitor_noop_sent;     // a noop has been sent during the current silence
  bool     _worker_check_due;      // heartbeat the worker before its next use
  int64_t  _last_monitor_msg_ms;   // when the monitor last delivered anything
  int64_t  _last_health_log_ms;    // when the health line was last logged
  uint8_t  _reconnect_failures;    // consecutive TLS connection failures (monitor + worker)

  // Worker TLS keep-alive
  uint32_t _worker_keepalive_ms;  // 0 = disabled; heartbeat interval in ms
  uint32_t _worker_last_used_ms;  // millis() of last worker activity

  // Max relay sub-connections per session (default 2, range 1-NOPORTS_MAX_RELAYS)
  uint8_t _max_relays;

  // Policy-service RPC — single in-flight pending slot
  NoPortsPolicyPending _policy_pending;
  // <device>.sshnp, the first ask's namespace; nullptr when the device name
  // may not name its own namespace, and the one ask goes under sshnp
  char *_policy_device_ns;

  // Per-sender cooldown table (LRU) used to throttle requests.
  // Ping and NPT are tracked separately so the normal client sequence
  // (ping, then immediately an NPT request from the same atSign) is not
  // throttled — only rapid repeats of the SAME request type are.
  noports_policy_cooldown _policy_cooldown;

  noports_policy_cache _policy_decisions;

  int64_t _decrypt_reconnect_at_ms;  // -1 until a decrypt failure reconnects the worker

  // Internal methods (mirror the C sshnpd functions)
  void _freeResources();  // free all allocated SDK objects
  bool _authenticate();
  bool _startMonitor();
  bool _publishDeviceInfo();
  void _buildPingResponse();
  void _publishPublicSigningKey();  // publish APKAM public key for ESCR auth

  // Notification handlers
  void _handleNotification(void *message); // atclient_monitor_message*
  void _handlePing(void *message);
  void _handleNptRequest(void *message);
  void _handleGracefulShutdown();
  // Returns true if atsign exactly matches an entry in config.manager_list.
  // Returns false on nullptr or when no managers are configured.
  bool _isManagerAtsign(const char *atsign);

  // Policy-service RPC helpers
  // Sends the first ask of the check _policy_pending holds, under the device's
  // namespace when it has one, else sshnp; cancels the check when the ask
  // can't be sent. The answer arrives on the monitor.
  void _startPolicyCheck(const char *client_atsign);
  // Sends one ask under base namespace |ns|; returns whether it was sent.
  bool _sendPolicyAsk(const char *client_atsign, const char *ns, uint32_t req_id);
  // Sends the second ask, under sshnp, once; a failed send leaves the first live.
  void _askPolicyAgain();
  // Refuses the pending check's client and remembers the refusal.
  void _givePolicyUp();
  void _handlePolicyResponse(void *message);
  void _handleDecryptFailure(void *message); // atclient_monitor_message*
  void _cleanupPolicyPending();
  // DoS throttle: returns true if a request of the given |type| from |atsign|
  // should be dropped because one was already accepted within
  // NOPORTS_POLICY_COOLDOWN_MS.  On a non-throttled call it records the
  // acceptance timestamp for that type (LRU-evicting the oldest entry when the
  // table is full).  Ping and NPT are throttled independently.
  bool _policyRateLimited(const char *atsign, NoPortsPolicyPendingType type);
  // Remembers the decision for |atsign| for NOPORTS_POLICY_CACHE_TTL_MS.
  void _cachePolicyDecision(const char *atsign, bool authorized,
                            const char **policy_po, int policy_po_count);
  // Extracts post-auth ping response logic (called directly in manager mode,
  // or from _handlePolicyResponse after a successful policy RPC).
  void _handlePingAuthorized(const char *from_atsign);
  // Contains all post-auth NPT processing (permit-open, key gen, relay launch).
  // Takes ownership of envelope (always calls cJSON_Delete before returning).
  // policy_po/policy_po_count are the permitOpen rules returned by the policy
  // service (nullptr + 0 in manager mode → falls back to config.permitopen).
  void _continueNptRequest(void *envelope, const char *requesting_atsign,
                            const char **policy_po, int policy_po_count);
  // Sends a signed error notification back to the requesting npt client.
  // Key: <session_id>.<device_name>.sshnp@daemon_atsign, shared with to_atsign.
  void _sendNptError(const char *to_atsign, const char *session_id, const char *error_msg);

  // Relay management
  int  _findFreeRelaySlot();
  void _cleanupFinishedRelays();

  // Client signing keys
  // Finds atsign's atServer, or the reverse proxy every atServer is reached
  // through. Returns false when there is no address for it.
  bool _findAtServer(const char *atsign, char *host, size_t host_size, uint16_t *port);
  // Looks a client's `_apsk` record up straight from its atServer, or from
  // this daemon's own when that doesn't serve it over HTTP; ctx says where
  static noports_lookup_result _lookupSigningKey(const char *uri, char **value, void *ctx);
  // Verifies the enrollment signature on env, filling key when it verifies.
  // Refuses the request, telling the client why, when a session with its id
  // is already being watched, when its signature doesn't verify, or, under
  // require_enrollment_signature, when it is unsigned or can't be checked.
  // Returns false when it refused.
  bool _checkClientSigningKey(void *env, const char *requesting_atsign, const char *session_id,
                              ClientSigningKey *key);
  void _forgetClientSigningKey(int slot);
  // Checks one key afresh, returning what it found
  int  _checkKey(ClientSigningKey *key);
  // Checks the key of each watched relay every client_key_check_secs, one
  // key per call, stopping each relay whose key has been withdrawn
  void _checkClientKeys();

  // Reconnection
  bool _reconnectMonitor();
  bool _reconnectWorker();
  // Reboots once _reconnect_failures reaches NOPORTS_MAX_RECONNECT_FAILURES
  void _rebootIfUnreachable(const char *which);
  // Pauses before a reconnect attempt: backs off after failures, then waits
  // (briefly) for the heap a TLS handshake needs
  void _prepareReconnect(const char *which);
  // Logs one line of health every NOPORTS_HEALTH_LOG_MS
  void _logHealth();
  // Re-runs the root-directory lookup and refreshes _atserver_host/_atserver_port
  // and both options structs if the address has changed.  Returns true if a new
  // address was discovered and cached, false if unchanged or the lookup failed.
  bool _refreshAtServerCache();

  // Notify with automatic worker reconnect on failure
  int _notifyWithRetry(void *worker, void *notify_params, char **notification_id);

  // Envelope verification
  bool _verifyEnvelopeSignature(void *envelope, const char *from_atsign);
  bool _verifyEnvelopeContents(void *envelope, int payload_type);

  // Utility
  void _setError(const char *fmt, ...);
};

#endif // NOPORTS_DAEMON_H
