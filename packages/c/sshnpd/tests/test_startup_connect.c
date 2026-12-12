#include <limits.h>
#include <mbedtls/net_sockets.h>
#include <sshnpd/daemon.h>
#include <stdio.h>
#include <string.h>

#define MAX_ATTEMPTS 64

static struct {
  int fail_first;
  bool refuse;
  int stop_on_attempt;
  int stop_after_seconds;
  int attempts;
  int seconds_waited;
  int pause_s;
  int pauses[MAX_ATTEMPTS];
} atserver;

static int failures = 0;

static void check(bool ok, const char *what) {
  if (!ok) {
    printf("FAIL: %s\n", what);
    failures++;
  } else {
    printf("ok: %s\n", what);
  }
}

static void reset(int fail_first) {
  memset(&atserver, 0, sizeof(atserver));
  atserver.fail_first = fail_first;
  atserver.stop_after_seconds = -1;
  should_run = 1;
}

static int connect_to_atserver(bool *refused) {
  if (atserver.attempts < MAX_ATTEMPTS) {
    atserver.pauses[atserver.attempts] = atserver.pause_s;
  }
  atserver.pause_s = 0;
  atserver.attempts++;
  if (atserver.attempts == atserver.stop_on_attempt) {
    should_run = 0;
  }
  if (atserver.refuse) {
    *refused = true;
    return 1;
  }
  return atserver.attempts <= atserver.fail_first ? MBEDTLS_ERR_NET_UNKNOWN_HOST : 0;
}

static void wait_a_second(void) {
  atserver.seconds_waited++;
  atserver.pause_s++;
  if (atserver.seconds_waited == atserver.stop_after_seconds) {
    should_run = 0;
  }
}

static int connect_at_startup(void) {
  return sshnpd_connect_at_startup("monitor", connect_to_atserver, wait_a_second);
}

int main(void) {
  reset(0);
  check(connect_at_startup() == 0 && atserver.attempts == 1 && atserver.seconds_waited == 0,
        "when the atServer answers the daemon's first attempt, then the daemon connects without pausing");

  reset(3);
  check(connect_at_startup() == 0 && atserver.attempts == 4 && atserver.pauses[1] == 1 && atserver.pauses[2] == 2 &&
            atserver.pauses[3] == 4 && atserver.seconds_waited == 7,
        "when @alice's atServer can't be found for the daemon's first three attempts, then the daemon pauses 1, 2 then "
        "4 seconds between them and connects on the fourth");

  reset(20);
  int ret = connect_at_startup();
  bool capped = true;
  for (int i = 0; i < atserver.attempts && i < MAX_ATTEMPTS; i++) {
    capped = capped && atserver.pauses[i] <= MONITOR_RECONNECT_MAX_DELAY_S;
  }
  check(ret == 0 && atserver.attempts == 21 && capped && atserver.pauses[20] == MONITOR_RECONNECT_MAX_DELAY_S,
        "when the atServer stays unreachable, then the daemon keeps trying, pausing at most "
        "MONITOR_RECONNECT_MAX_DELAY_S between attempts, until it connects");

  reset(INT_MAX);
  atserver.stop_after_seconds = 5;
  check(connect_at_startup() == MBEDTLS_ERR_NET_UNKNOWN_HOST && atserver.attempts == 3 &&
            atserver.seconds_waited == 5,
        "when the daemon is told to stop while it pauses between attempts, then it stops within a second, makes no "
        "further attempt, and returns the last attempt's error");

  reset(INT_MAX);
  atserver.stop_on_attempt = 2;
  check(connect_at_startup() == MBEDTLS_ERR_NET_UNKNOWN_HOST && atserver.attempts == 2 &&
            atserver.seconds_waited == 1,
        "when the daemon is told to stop during an attempt that fails, then it gives up without pausing");

  reset(0);
  atserver.refuse = true;
  check(connect_at_startup() == 1 && atserver.attempts == 1 && atserver.seconds_waited == 0,
        "when @alice's atServer refuses the daemon's authentication, then the daemon gives up at once without "
        "trying again");

  reset(0);
  should_run = 0;
  check(connect_at_startup() != 0 && atserver.attempts == 0,
        "when the daemon is already stopping, then it makes no attempt and doesn't report a connection");

  if (failures > 0) {
    printf("%d check(s) failed\n", failures);
    return 1;
  }
  return 0;
}
