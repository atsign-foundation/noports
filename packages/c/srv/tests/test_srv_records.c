// Tunnel records through the srv, over real loopback sockets: the srv
// bridges a local service to a stand-in relay, which joins it to a test-side
// client built from the same record module, and which can alter, drop,
// duplicate, truncate, reflect and reset what the client sends.
//
// Run with one part: single <cipher>, half-close <cipher>,
// half-close-traffic <cipher>, altered <cipher>, multi <cipher>, refusals, or
// controls.
#include <srv/params.h>
#include <srv/side.h>
#include <srv/srv.h>
#include <srv/tunnel_keys.h>
#include <srv/tunnel_records.h>

#include <arpa/inet.h>
#include <atchops/base64.h>
#include <atlogger/atlogger.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

// How long any wait on the srv may take before the test fails
#define WAIT_MS 3000
// Bytes sent each way: several records
#define PAYLOAD 5000
#define AUTH_LINE "relay-auth"
// How long a check that the srv opened no connection watches for one; the
// srv starts any connection thread before its control loop returns
#define ABSENCE_MS 200

static int failures = 0;

static void check(bool ok, const char *format, ...) {
  va_list args;
  va_start(args, format);
  printf("%s: ", ok ? "ok" : "FAIL");
  vprintf(format, args);
  printf("\n");
  va_end(args);
  fflush(stdout);
  if (!ok) {
    failures++;
  }
}

static void fatal(const char *what) {
  printf("FAIL: %s\n", what);
  fflush(stdout);
  _exit(1);
}

static void *zeroed(size_t size) {
  void *bytes = calloc(1, size);
  if (bytes == NULL) {
    fatal("out of memory");
  }
  return bytes;
}

// ---------------------------------------------------------------------------
// How the local service socket ends

enum ending { END_CLEAN, END_RESET, END_TIMEOUT, END_OTHER };

static const char *ending_name(enum ending e) {
  switch (e) {
  case END_CLEAN:
    return "normal end";
  case END_RESET:
    return "reset";
  case END_TIMEOUT:
    return "no end within the wait";
  default:
    return "other error";
  }
}

// ---------------------------------------------------------------------------
// Log capture

static char log_path[] = "/tmp/srv_records_log_XXXXXX";
static FILE *log_file = NULL;

static void log_open(void) {
  int fd = mkstemp(log_path);
  if (fd < 0) {
    fatal("could not open the log file");
  }
  log_file = fdopen(fd, "w+");
  setvbuf(log_file, NULL, _IOLBF, 0);
  atlogger_set_logging_stream(log_file);
  atlogger_set_logging_level(ATLOGGER_LOGGING_LEVEL_INFO);
}

static FILE *log_reader(void) {
  fflush(log_file);
  FILE *f = fopen(log_path, "r");
  if (f == NULL) {
    fatal("could not read the log file");
  }
  return f;
}

static long log_mark(void) {
  FILE *f = log_reader();
  fseek(f, 0, SEEK_END);
  long at = ftell(f);
  fclose(f);
  return at;
}

// What the srv has logged since mark; the caller frees it
static char *log_since(long mark) {
  FILE *f = log_reader();
  fseek(f, 0, SEEK_END);
  long end = ftell(f);
  size_t len = end > mark ? (size_t)(end - mark) : 0;
  char *text = zeroed(len + 1);
  fseek(f, mark, SEEK_SET);
  len = fread(text, 1, len, f);
  text[len] = '\0';
  fclose(f);
  return text;
}

static int count_of(const char *text, const char *needle) {
  int count = 0;
  for (const char *at = strstr(text, needle); at != NULL; at = strstr(at + 1, needle)) {
    count++;
  }
  return count;
}

// Every key value a test hands the srv, to check that no log line names one
static char *given_values[256];
static int given_count = 0;

static void remember_value(char *value) {
  if (given_count < 256) {
    given_values[given_count++] = value;
  }
}

// ---------------------------------------------------------------------------
// Keys

typedef struct {
  unsigned char secret_c2d[TUNNEL_RECORD_SECRET_LEN], iv_c2d[TUNNEL_RECORD_IV_LEN];
  unsigned char secret_d2c[TUNNEL_RECORD_SECRET_LEN], iv_d2c[TUNNEL_RECORD_IV_LEN];
  char b64_secret_c2d[64], b64_iv_c2d[32], b64_secret_d2c[64], b64_iv_d2c[32];
} record_keys_t;

// AES-CTR keys and 16-byte IVs, base64 only
typedef struct {
  char key_c2d[64], iv_c2d[32], key_d2c[64], iv_d2c[32];
} ctr_keys_t;

static void encode(const unsigned char *bytes, size_t len, char *out, size_t out_size) {
  size_t out_len = 0;
  if (atchops_base64_encode(bytes, len, out, out_size, &out_len) != 0) {
    fatal("base64 encode");
  }
  out[out_len] = '\0';
  remember_value(out);
}

static void fill(unsigned char *bytes, size_t len, unsigned char seed) {
  for (size_t i = 0; i < len; i++) {
    bytes[i] = (unsigned char)(seed * 37 + i * 11 + 5);
  }
}

static record_keys_t *make_record_keys(unsigned char seed) {
  record_keys_t *k = zeroed(sizeof(record_keys_t));
  fill(k->secret_c2d, sizeof(k->secret_c2d), seed);
  fill(k->iv_c2d, sizeof(k->iv_c2d), seed + 1);
  fill(k->secret_d2c, sizeof(k->secret_d2c), seed + 2);
  fill(k->iv_d2c, sizeof(k->iv_d2c), seed + 3);
  encode(k->secret_c2d, sizeof(k->secret_c2d), k->b64_secret_c2d, sizeof(k->b64_secret_c2d));
  encode(k->iv_c2d, sizeof(k->iv_c2d), k->b64_iv_c2d, sizeof(k->b64_iv_c2d));
  encode(k->secret_d2c, sizeof(k->secret_d2c), k->b64_secret_d2c, sizeof(k->b64_secret_d2c));
  encode(k->iv_d2c, sizeof(k->iv_d2c), k->b64_iv_d2c, sizeof(k->b64_iv_d2c));
  return k;
}

static ctr_keys_t *make_ctr_keys(unsigned char seed) {
  ctr_keys_t *k = zeroed(sizeof(ctr_keys_t));
  unsigned char key[32], iv[16];
  fill(key, sizeof(key), seed);
  fill(iv, sizeof(iv), seed + 1);
  encode(key, sizeof(key), k->key_c2d, sizeof(k->key_c2d));
  encode(iv, sizeof(iv), k->iv_c2d, sizeof(k->iv_c2d));
  fill(key, sizeof(key), seed + 2);
  fill(iv, sizeof(iv), seed + 3);
  encode(key, sizeof(key), k->key_d2c, sizeof(k->key_d2c));
  encode(iv, sizeof(iv), k->iv_d2c, sizeof(k->iv_d2c));
  return k;
}

// ---------------------------------------------------------------------------
// Threads whose end the test waits for, within a bound

static pthread_mutex_t done_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t done_cond = PTHREAD_COND_INITIALIZER;

typedef struct {
  pthread_t thread;
  bool started;
  bool done;
  void *(*fn)(void *);
  void *arg;
} task_t;

static void *task_main(void *p) {
  task_t *t = p;
  t->fn(t->arg);
  pthread_mutex_lock(&done_mutex);
  t->done = true;
  pthread_cond_broadcast(&done_cond);
  pthread_mutex_unlock(&done_mutex);
  return NULL;
}

static bool task_done(task_t *t) {
  pthread_mutex_lock(&done_mutex);
  bool done = t->done;
  pthread_mutex_unlock(&done_mutex);
  return done;
}

static void task_start(task_t *t, void *(*fn)(void *), void *arg) {
  t->fn = fn;
  t->arg = arg;
  t->done = false;
  t->started = pthread_create(&t->thread, NULL, task_main, t) == 0;
  if (!t->started) {
    fatal("pthread_create");
  }
}

static bool deadline_passed(const struct timespec *deadline) {
  struct timespec now;
  clock_gettime(CLOCK_REALTIME, &now);
  return now.tv_sec > deadline->tv_sec || (now.tv_sec == deadline->tv_sec && now.tv_nsec >= deadline->tv_nsec);
}

static struct timespec deadline_in(int ms) {
  struct timespec d;
  clock_gettime(CLOCK_REALTIME, &d);
  d.tv_sec += ms / 1000;
  d.tv_nsec += (long)(ms % 1000) * 1000000L;
  if (d.tv_nsec >= 1000000000L) {
    d.tv_sec++;
    d.tv_nsec -= 1000000000L;
  }
  return d;
}

// Waits for t to finish, or fails the whole test once ms have passed
static void task_join_within(task_t *t, int ms, const char *what) {
  if (!t->started) {
    return;
  }
  struct timespec deadline = deadline_in(ms);
  pthread_mutex_lock(&done_mutex);
  while (!t->done && !deadline_passed(&deadline)) {
    pthread_cond_timedwait(&done_cond, &done_mutex, &deadline);
  }
  bool done = t->done;
  pthread_mutex_unlock(&done_mutex);
  if (!done) {
    printf("FAIL: %s did not finish within %d ms\n", what, ms);
    fatal("a wait on the srv ran out");
  }
  pthread_join(t->thread, NULL);
  t->started = false;
}

// ---------------------------------------------------------------------------
// Sockets

static int make_listener(uint16_t *port_out) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  socklen_t addr_len = sizeof(addr);
  if (fd < 0 || bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 16) != 0 ||
      getsockname(fd, (struct sockaddr *)&addr, &addr_len) != 0) {
    fatal("listener");
  }
  *port_out = ntohs(addr.sin_port);
  return fd;
}

static void set_recv_timeout(int fd, int ms) {
  struct timeval tv = {.tv_sec = ms / 1000, .tv_usec = (ms % 1000) * 1000};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
}

// Accepts within WAIT_MS, or returns -1
static int accept_within(int listener) {
  struct pollfd p = {.fd = listener, .events = POLLIN};
  if (poll(&p, 1, WAIT_MS) <= 0) {
    return -1;
  }
  return accept(listener, NULL, NULL);
}

static bool connection_pending(int listener, int ms) {
  struct pollfd p = {.fd = listener, .events = POLLIN};
  return poll(&p, 1, ms) > 0;
}

static int connect_to(uint16_t port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons(port);
  if (fd < 0 || connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    fatal("connect");
  }
  set_recv_timeout(fd, WAIT_MS);
  return fd;
}

static bool send_bytes(int fd, const void *buf, size_t len) {
  const unsigned char *p = buf;
  while (len > 0) {
    ssize_t n = send(fd, p, len, 0);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      return false;
    }
    p += n;
    len -= (size_t)n;
  }
  return true;
}

static bool recv_exact(int fd, void *buf, size_t len) {
  unsigned char *p = buf;
  while (len > 0) {
    ssize_t n = recv(fd, p, len, 0);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      return false;
    }
    p += n;
    len -= (size_t)n;
  }
  return true;
}

static void close_by_reset(int fd) {
  struct linger reset = {1, 0};
  setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset));
  close(fd);
}

// Reads from fd until it ends, keeping up to cap bytes; returns how it ended
static enum ending read_to_end(int fd, unsigned char *buf, size_t cap, size_t *len) {
  *len = 0;
  for (;;) {
    unsigned char chunk[4096];
    ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
    if (n > 0) {
      size_t keep = (size_t)n < cap - *len ? (size_t)n : cap - *len;
      memcpy(buf + *len, chunk, keep);
      *len += keep;
      continue;
    }
    if (n == 0) {
      return END_CLEAN;
    }
    if (errno == EINTR) {
      continue;
    }
    if (errno == ECONNRESET) {
      return END_RESET;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      return END_TIMEOUT;
    }
    return END_OTHER;
  }
}

// ---------------------------------------------------------------------------
// The stand-in relay: joins one srv connection to one client connection

enum relay_action {
  T_PASS,
  T_FLIP,      // flip one bit of the record's ciphertext (its tag, for an end record)
  T_LENGTH,    // lower the record's length field by one
  T_OVERSIZE,  // send a length field above the maximum instead, then nothing more
  T_DUPLICATE, // send the record twice
  T_DROP,      // do not send the record
  T_TRUNCATE,  // send half the record, then end the stream
  T_CUT,       // send the record, then end the stream
  T_RESET,     // send the record, then reset the srv's connection
  T_REFLECT,   // send the first record the srv sent instead
  T_END_RESET, // send the record, then reset the srv's connection once the srv has ended what it sends
  T_BATCH_CUT, // send every record up to this one in one write, then end the stream
  T_AFTER_GO,  // send the record, then once the test says go, send it again
  T_RESET_GO,  // send the record, then once the test says go, reset the srv's connection
  T_PIECES,    // send one more byte of the record, never its last, each time the test says go, until it says stop
  T_CLOSE,     // send the record, then close the srv's connection without a reset
};

typedef struct {
  int daemon_fd, client_fd;
  bool records;
  enum relay_action action;
  int at;
  int wake[2]; // a byte here asks the daemon-to-client forwarder to reset the srv's connection, or with
               // CLOSE_BYTE to close it without a reset
  int go[2];   // a byte here from the test lets a waiting action go on
  pthread_mutex_t mutex;
  pthread_cond_t captured_cond;
  unsigned char d2c[65536];
  size_t d2c_len;
  bool reset_when_closed;
  task_t c2d_task, d2c_task;
} pair_t;

#define CLOSE_BYTE 2

static void drain(int fd) {
  unsigned char chunk[4096];
  while (recv(fd, chunk, sizeof(chunk), 0) > 0) {
  }
}

// The first whole record the srv sent, or 0 when none has arrived within WAIT_MS
static size_t first_d2c_record(pair_t *p, unsigned char *out) {
  struct timespec deadline = deadline_in(WAIT_MS);
  size_t len = 0;
  pthread_mutex_lock(&p->mutex);
  for (;;) {
    if (p->d2c_len >= TUNNEL_RECORD_HEADER_LEN) {
      size_t frame = TUNNEL_RECORD_OVERHEAD + (((size_t)p->d2c[0] << 8) | p->d2c[1]);
      if (p->d2c_len >= frame) {
        memcpy(out, p->d2c, frame);
        len = frame;
        break;
      }
    }
    if (deadline_passed(&deadline) || pthread_cond_timedwait(&p->captured_cond, &p->mutex, &deadline) != 0) {
      break;
    }
  }
  pthread_mutex_unlock(&p->mutex);
  return len;
}

static void *forward_d2c(void *arg) {
  pair_t *p = arg;
  for (;;) {
    struct pollfd fds[2] = {{.fd = p->daemon_fd, .events = POLLIN}, {.fd = p->wake[0], .events = POLLIN}};
    if (poll(fds, 2, -1) < 0) {
      if (errno == EINTR) {
        continue;
      }
      break;
    }
    if (fds[1].revents != 0) {
      unsigned char how = 0;
      ssize_t ignored = read(p->wake[0], &how, 1);
      (void)ignored;
      pthread_mutex_lock(&p->mutex);
      if (how == CLOSE_BYTE) {
        shutdown(p->daemon_fd, SHUT_RDWR);
        close(p->daemon_fd);
      } else {
        close_by_reset(p->daemon_fd);
      }
      p->daemon_fd = -1;
      pthread_mutex_unlock(&p->mutex);
      break;
    }
    unsigned char chunk[4096];
    ssize_t n = recv(p->daemon_fd, chunk, sizeof(chunk), 0);
    if (n <= 0) {
      pthread_mutex_lock(&p->mutex);
      if (p->reset_when_closed) {
        close_by_reset(p->daemon_fd);
        p->daemon_fd = -1;
      }
      pthread_mutex_unlock(&p->mutex);
      break;
    }
    pthread_mutex_lock(&p->mutex);
    size_t keep = (size_t)n < sizeof(p->d2c) - p->d2c_len ? (size_t)n : sizeof(p->d2c) - p->d2c_len;
    memcpy(p->d2c + p->d2c_len, chunk, keep);
    p->d2c_len += keep;
    pthread_cond_broadcast(&p->captured_cond);
    pthread_mutex_unlock(&p->mutex);
    if (!send_bytes(p->client_fd, chunk, (size_t)n)) {
      break;
    }
  }
  shutdown(p->client_fd, SHUT_WR);
  return NULL;
}

static void *forward_c2d(void *arg) {
  pair_t *p = arg;
  pthread_mutex_lock(&p->mutex);
  int daemon_fd = p->daemon_fd;
  pthread_mutex_unlock(&p->mutex);
  if (!p->records) {
    unsigned char chunk[4096];
    ssize_t n;
    while ((n = recv(p->client_fd, chunk, sizeof(chunk), 0)) > 0) {
      if (!send_bytes(daemon_fd, chunk, (size_t)n)) {
        break;
      }
    }
    shutdown(daemon_fd, SHUT_WR);
    return NULL;
  }

  unsigned char batch[4 * TUNNEL_RECORD_MAX_FRAME];
  size_t batch_len = 0;
  for (int k = 0;; k++) {
    unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
    if (!recv_exact(p->client_fd, frame, TUNNEL_RECORD_HEADER_LEN)) {
      break;
    }
    size_t len = ((size_t)frame[0] << 8) | frame[1];
    if (len > TUNNEL_RECORD_MAX_PLAINTEXT || !recv_exact(p->client_fd, frame + 2, len + TUNNEL_RECORD_TAG_LEN)) {
      break;
    }
    size_t frame_len = len + TUNNEL_RECORD_OVERHEAD;
    if (p->action == T_BATCH_CUT) {
      memcpy(batch + batch_len, frame, frame_len);
      batch_len += frame_len;
      if (k == p->at) {
        send_bytes(daemon_fd, batch, batch_len);
        shutdown(daemon_fd, SHUT_WR);
        drain(p->client_fd);
        return NULL;
      }
      continue;
    }
    if (k != p->at || p->action == T_PASS) {
      send_bytes(daemon_fd, frame, frame_len);
      continue;
    }
    switch (p->action) {
    case T_FLIP:
      frame[TUNNEL_RECORD_HEADER_LEN] ^= 0x01;
      send_bytes(daemon_fd, frame, frame_len);
      continue;
    case T_LENGTH:
      frame[1] = (unsigned char)(frame[1] - 1);
      send_bytes(daemon_fd, frame, frame_len);
      continue;
    case T_DUPLICATE:
      send_bytes(daemon_fd, frame, frame_len);
      send_bytes(daemon_fd, frame, frame_len);
      continue;
    case T_DROP:
      continue;
    case T_REFLECT: {
      unsigned char reflected[TUNNEL_RECORD_MAX_FRAME];
      size_t reflected_len = first_d2c_record(p, reflected);
      if (reflected_len == 0) {
        fatal("the srv sent no record to reflect");
      }
      send_bytes(daemon_fd, reflected, reflected_len);
      continue;
    }
    case T_OVERSIZE: {
      unsigned char oversize[2] = {(TUNNEL_RECORD_MAX_PLAINTEXT + 1) >> 8, (TUNNEL_RECORD_MAX_PLAINTEXT + 1) & 0xff};
      send_bytes(daemon_fd, oversize, sizeof(oversize));
      drain(p->client_fd);
      return NULL;
    }
    case T_TRUNCATE:
      send_bytes(daemon_fd, frame, frame_len / 2);
      shutdown(daemon_fd, SHUT_WR);
      drain(p->client_fd);
      return NULL;
    case T_CUT:
      send_bytes(daemon_fd, frame, frame_len);
      shutdown(daemon_fd, SHUT_WR);
      drain(p->client_fd);
      return NULL;
    case T_END_RESET:
      pthread_mutex_lock(&p->mutex);
      p->reset_when_closed = true;
      pthread_mutex_unlock(&p->mutex);
      send_bytes(daemon_fd, frame, frame_len);
      drain(p->client_fd);
      return NULL;
    case T_PIECES: {
      size_t piece = 0;
      unsigned char byte = 0;
      struct pollfd go = {.fd = p->go[0], .events = POLLIN};
      while (poll(&go, 1, WAIT_MS) > 0 && read(p->go[0], &byte, 1) == 1 && byte != 0 && piece + 1 < frame_len) {
        send_bytes(daemon_fd, frame + piece, 1);
        piece++;
      }
      drain(p->client_fd);
      return NULL;
    }
    case T_AFTER_GO:
    case T_RESET_GO: {
      send_bytes(daemon_fd, frame, frame_len);
      struct pollfd go = {.fd = p->go[0], .events = POLLIN};
      unsigned char byte = 0;
      if (poll(&go, 1, WAIT_MS) <= 0 || read(p->go[0], &byte, 1) != 1) {
        fatal("the test never said go");
      }
      if (p->action == T_AFTER_GO) {
        send_bytes(daemon_fd, frame, frame_len);
      } else {
        ssize_t ignored = write(p->wake[1], &byte, 1);
        (void)ignored;
      }
      drain(p->client_fd);
      return NULL;
    }
    case T_CLOSE:
    case T_RESET: {
      send_bytes(daemon_fd, frame, frame_len);
      unsigned char wake = p->action == T_CLOSE ? CLOSE_BYTE : 1;
      ssize_t ignored = write(p->wake[1], &wake, 1);
      (void)ignored;
      drain(p->client_fd);
      return NULL;
    }
    default:
      break;
    }
  }
  pthread_mutex_lock(&p->mutex);
  if (p->daemon_fd >= 0) {
    shutdown(p->daemon_fd, SHUT_WR);
  }
  pthread_mutex_unlock(&p->mutex);
  return NULL;
}

// Accepts the srv's next relay connection and the client's, reads the srv's
// relay authentication line, and starts forwarding between them
static pair_t *relay_join(int daemon_listener, int client_listener, bool records, enum relay_action action, int at) {
  pair_t *p = zeroed(sizeof(pair_t));
  p->records = records;
  p->action = action;
  p->at = at;
  pthread_mutex_init(&p->mutex, NULL);
  pthread_cond_init(&p->captured_cond, NULL);
  if (pipe(p->wake) != 0 || pipe(p->go) != 0) {
    fatal("pipe");
  }
  p->daemon_fd = accept_within(daemon_listener);
  if (p->daemon_fd < 0) {
    free(p);
    return NULL;
  }
  set_recv_timeout(p->daemon_fd, WAIT_MS);
  char line[sizeof(AUTH_LINE) + 1];
  if (!recv_exact(p->daemon_fd, line, sizeof(line) - 1) || memcmp(line, AUTH_LINE "\n", sizeof(line) - 1) != 0) {
    fatal("the srv did not authenticate to the relay");
  }
  set_recv_timeout(p->daemon_fd, 0);
  p->client_fd = accept_within(client_listener);
  if (p->client_fd < 0) {
    fatal("the client did not reach the relay");
  }
  task_start(&p->c2d_task, forward_c2d, p);
  task_start(&p->d2c_task, forward_d2c, p);
  return p;
}

// Waits for both forwarders, once the client has closed its end and the srv
// its own, and copies what the srv sent into d2c when it is not NULL
static void relay_finish(pair_t *p, unsigned char *d2c, size_t *d2c_len) {
  task_join_within(&p->c2d_task, WAIT_MS, "the relay's client-to-daemon forwarder");
  task_join_within(&p->d2c_task, WAIT_MS, "the relay's daemon-to-client forwarder");
  if (d2c != NULL) {
    memcpy(d2c, p->d2c, p->d2c_len);
    *d2c_len = p->d2c_len;
  }
  if (p->daemon_fd >= 0) {
    close(p->daemon_fd);
  }
  close(p->client_fd);
  close(p->wake[0]);
  close(p->wake[1]);
  close(p->go[0]);
  close(p->go[1]);
  pthread_mutex_destroy(&p->mutex);
  pthread_cond_destroy(&p->captured_cond);
  free(p);
}

// ---------------------------------------------------------------------------
// The client: seals what it sends and opens what it receives

enum protection { PLAIN, AES_CTR, RECORDS };

typedef struct {
  int fd;
  enum protection protection;
  struct tunnel_record_sealer sealer;
  struct tunnel_record_opener opener;
  unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
  chunked_transformer_t encrypter, decrypter;
} client_t;

static void client_records(client_t *c, uint16_t port, enum tunnel_cipher cipher, const unsigned char *seal_secret,
                           const unsigned char *seal_iv, const unsigned char *open_secret,
                           const unsigned char *open_iv) {
  memset(c, 0, sizeof(*c));
  c->protection = RECORDS;
  if (tunnel_record_sealer_init(&c->sealer, cipher, seal_secret, seal_iv) != 0 ||
      tunnel_record_opener_init(&c->opener, cipher, open_secret, open_iv, c->frame, sizeof(c->frame)) != 0) {
    fatal("client record init");
  }
  c->fd = connect_to(port);
}

// The client of a record connection, with the right directions
static void client_for(client_t *c, uint16_t port, enum tunnel_cipher cipher, const record_keys_t *k) {
  client_records(c, port, cipher, k->secret_c2d, k->iv_c2d, k->secret_d2c, k->iv_d2c);
}

static void client_ctr(client_t *c, uint16_t port, const char *key_c2d, const char *iv_c2d, const char *key_d2c,
                       const char *iv_d2c) {
  memset(c, 0, sizeof(*c));
  c->protection = AES_CTR;
  if (create_transformer(key_c2d, iv_c2d, &c->encrypter) != 0 ||
      create_transformer(key_d2c, iv_d2c, &c->decrypter) != 0) {
    fatal("client AES-CTR init");
  }
  c->fd = connect_to(port);
}

static void client_plain(client_t *c, uint16_t port) {
  memset(c, 0, sizeof(*c));
  c->protection = PLAIN;
  c->fd = connect_to(port);
}

// Sends len bytes, as records of at most record_size bytes in a record connection
static bool client_send(client_t *c, const unsigned char *data, size_t len, size_t record_size) {
  while (len > 0) {
    size_t n = len < record_size ? len : record_size;
    unsigned char out[TUNNEL_RECORD_MAX_FRAME];
    size_t out_len = n;
    if (c->protection == RECORDS) {
      int sealed = tunnel_record_seal(&c->sealer, data, n, out, sizeof(out));
      if (sealed < 0) {
        fatal("client seal");
      }
      out_len = (size_t)sealed;
    } else if (c->protection == AES_CTR) {
      c->encrypter.transform(&c->encrypter, n, data, out);
    } else {
      memcpy(out, data, n);
    }
    if (!send_bytes(c->fd, out, out_len)) {
      return false;
    }
    data += n;
    len -= n;
  }
  return true;
}

static bool client_send_text(client_t *c, const char *text) {
  return client_send(c, (const unsigned char *)text, strlen(text), TUNNEL_RECORD_MAX_PLAINTEXT);
}

// Sends the end record, then ends the stream, as a client does when its
// application has finished sending
static bool client_finish(client_t *c) {
  unsigned char out[TUNNEL_RECORD_OVERHEAD];
  int len = tunnel_record_finish(&c->sealer, out, sizeof(out));
  bool sent = len > 0 && send_bytes(c->fd, out, (size_t)len);
  shutdown(c->fd, SHUT_WR);
  return sent;
}

typedef struct {
  size_t len;
  bool ended;      // the end record verified
  int failed;      // a tunnel_record_result when a record failed
  bool stream_end; // the socket ended or failed
} received_t;

// Reads until want bytes have arrived, or the stream ends or fails
static received_t client_read(client_t *c, unsigned char *out, size_t want) {
  received_t r = {0, false, 0, false};
  while (r.len < want || (want == 0 && !r.stream_end && !r.ended)) {
    unsigned char chunk[4096];
    ssize_t n = recv(c->fd, chunk, sizeof(chunk), 0);
    if (n <= 0) {
      r.stream_end = n == 0;
      break;
    }
    if (c->protection == PLAIN) {
      memcpy(out + r.len, chunk, (size_t)n);
      r.len += (size_t)n;
      continue;
    }
    if (c->protection == AES_CTR) {
      c->decrypter.transform(&c->decrypter, (size_t)n, chunk, out + r.len);
      r.len += (size_t)n;
      continue;
    }
    size_t used = 0;
    while (used < (size_t)n) {
      size_t consumed = 0;
      const unsigned char *plaintext = NULL;
      size_t plaintext_len = 0;
      int opened = tunnel_record_open(&c->opener, chunk + used, (size_t)n - used, &consumed, &plaintext, &plaintext_len);
      used += consumed;
      if (opened == TUNNEL_RECORD_NEED_MORE) {
        break;
      }
      if (opened != TUNNEL_RECORD_OK) {
        r.failed = opened;
        return r;
      }
      memcpy(out + r.len, plaintext, plaintext_len);
      r.len += plaintext_len;
    }
    r.ended = tunnel_record_opener_ended(&c->opener);
  }
  return r;
}

// Reads until the end record or the end of the stream
static received_t client_read_to_end(client_t *c, unsigned char *out) {
  received_t r = client_read(c, out, 0);
  if (r.ended && !r.stream_end) {
    unsigned char rest[64];
    r.stream_end = recv(c->fd, rest, sizeof(rest), 0) == 0;
  }
  return r;
}

static void client_close(client_t *c) {
  close(c->fd);
  if (c->protection == RECORDS) {
    tunnel_record_sealer_free(&c->sealer);
    tunnel_record_opener_free(&c->opener);
  } else if (c->protection == AES_CTR) {
    mbedtls_aes_free(&c->encrypter.aes_ctr.ctx);
    mbedtls_aes_free(&c->decrypter.aes_ctr.ctx);
  }
}

// Opens captured bytes with a fresh opener: the bytes they carried, and
// TUNNEL_RECORD_OK only when every record verified
static int open_captured(enum tunnel_cipher cipher, const unsigned char *secret, const unsigned char *iv,
                         const unsigned char *bytes, size_t len, unsigned char *out, size_t *out_len, bool *ended) {
  unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
  struct tunnel_record_opener o;
  *out_len = 0;
  *ended = false;
  if (tunnel_record_opener_init(&o, cipher, secret, iv, frame, sizeof(frame)) != 0) {
    fatal("capture opener init");
  }
  size_t used = 0;
  int result = TUNNEL_RECORD_OK;
  while (used < len) {
    size_t consumed = 0;
    const unsigned char *plaintext = NULL;
    size_t plaintext_len = 0;
    result = tunnel_record_open(&o, bytes + used, len - used, &consumed, &plaintext, &plaintext_len);
    used += consumed;
    if (result == TUNNEL_RECORD_NEED_MORE) {
      break;
    }
    if (result != TUNNEL_RECORD_OK) {
      break;
    }
    memcpy(out + *out_len, plaintext, plaintext_len);
    *out_len += plaintext_len;
  }
  *ended = tunnel_record_opener_ended(&o);
  tunnel_record_opener_free(&o);
  return result == TUNNEL_RECORD_NEED_MORE ? TUNNEL_RECORD_OK : result;
}

// ---------------------------------------------------------------------------
// The rig: listeners, the srv under test, and its parameters

typedef struct {
  int service_listener, daemon_listener, client_listener;
  uint16_t service_port, daemon_port, client_port;
  char host[16];
  char auth[sizeof(AUTH_LINE)];
  srv_params_t params;
  bool multi;
  int result;
  task_t srv_task;
} rig_t;

// Rigs outlive the connection threads a multi-mode srv detaches
static rig_t rigs[64];
static int rig_count = 0;

static void *run_srv_thread(void *arg) {
  rig_t *r = arg;
  r->result = r->multi ? run_srv_daemon_side_multi(&r->params) : run_srv_daemon_side_single(&r->params);
  return NULL;
}

static rig_t *rig_new(bool multi) {
  if (rig_count == 64) {
    fatal("too many rigs");
  }
  rig_t *r = &rigs[rig_count++];
  memset(r, 0, sizeof(*r));
  r->service_listener = make_listener(&r->service_port);
  r->daemon_listener = make_listener(&r->daemon_port);
  r->client_listener = make_listener(&r->client_port);
  strcpy(r->host, "127.0.0.1");
  strcpy(r->auth, AUTH_LINE);
  apply_default_values_to_srv_params(&r->params);
  r->params.host = r->host;
  r->params.port = r->daemon_port;
  r->params.local_host = r->host;
  r->params.local_port = r->service_port;
  r->params.rv_auth = true;
  r->params.rvd_auth_string = r->auth;
  r->params.multi = multi;
  r->params.timeout = 30;
  r->multi = multi;
  return r;
}

static void rig_records(rig_t *r, enum tunnel_cipher cipher, record_keys_t *k) {
  r->params.rv_e2ee = true;
  r->params.tunnel_cipher = cipher;
  if (srv_tunnel_keys_decode(cipher, k->b64_secret_c2d, k->b64_iv_c2d, k->b64_secret_d2c, k->b64_iv_d2c,
                             &r->params.tunnel_keys) != SRV_TUNNEL_KEYS_OK) {
    fatal("the session keys do not decode");
  }
  r->params.session_aes_key_c2d_string = k->b64_secret_c2d;
  r->params.session_aes_iv_c2d_string = k->b64_iv_c2d;
  r->params.session_aes_key_d2c_string = k->b64_secret_d2c;
  r->params.session_aes_iv_d2c_string = k->b64_iv_d2c;
}

static void rig_ctr(rig_t *r, ctr_keys_t *k, bool twin) {
  r->params.rv_e2ee = true;
  r->params.session_aes_key_c2d_string = k->key_c2d;
  r->params.session_aes_iv_c2d_string = k->iv_c2d;
  if (twin) {
    r->params.session_aes_key_d2c_string = k->key_d2c;
    r->params.session_aes_iv_d2c_string = k->iv_d2c;
  }
}

static void rig_start(rig_t *r) { task_start(&r->srv_task, run_srv_thread, r); }

static void rig_wait(rig_t *r, const char *what) { task_join_within(&r->srv_task, WAIT_MS, what); }

static void rig_close(rig_t *r) {
  close(r->service_listener);
  close(r->daemon_listener);
  close(r->client_listener);
}

static void payload(unsigned char *out, size_t len, unsigned char seed) {
  for (size_t i = 0; i < len; i++) {
    out[i] = (unsigned char)(seed + i * 7 + (i >> 8));
  }
}


static bool no_value_in(const char *text) {
  for (int i = 0; i < given_count; i++) {
    if (strstr(text, given_values[i]) != NULL) {
      return false;
    }
  }
  return true;
}

// What the srv sent on a record connection opens with the daemon-to-client
// secret and IV, as want and its end record when ended, and not with the
// client-to-daemon ones
static void check_d2c_direction(const char *what, enum tunnel_cipher cipher, const unsigned char *secret_d2c,
                                const unsigned char *iv_d2c, const unsigned char *secret_c2d,
                                const unsigned char *iv_c2d, const unsigned char *captured, size_t captured_len,
                                const unsigned char *want, size_t want_len, bool want_ended) {
  static unsigned char opened[sizeof(((pair_t *)0)->d2c)];
  size_t opened_len = 0;
  bool ended = false;
  int right = open_captured(cipher, secret_d2c, iv_d2c, captured, captured_len, opened, &opened_len, &ended);
  check(right == TUNNEL_RECORD_OK && opened_len == want_len && memcmp(opened, want, want_len) == 0 &&
            ended == want_ended,
        "%s: what the srv sent opens with the daemon-to-client secret and IV (%d, %zu bytes, end record %s)", what,
        right, opened_len, ended ? "seen" : "not seen");
  int wrong = open_captured(cipher, secret_c2d, iv_c2d, captured, captured_len, opened, &opened_len, &ended);
  check(captured_len > 0 && wrong == TUNNEL_RECORD_ERR_AUTH && opened_len == 0,
        "%s: and fails with the client-to-daemon ones (%d)", what, wrong);
}

// ---------------------------------------------------------------------------
// Single mode

// One single-mode connection: the srv, the service socket, the relay and the client
typedef struct {
  rig_t *rig;
  int service_fd;
  pair_t *pair;
  client_t client;
  unsigned char d2c[sizeof(((pair_t *)0)->d2c)];
  size_t d2c_len;
} single_t;

// Starts the srv and takes its connection to the service; the caller then
// connects the client and calls single_join
static void single_start(single_t *s, rig_t *r) {
  s->rig = r;
  s->d2c_len = 0;
  rig_start(r);
  s->service_fd = accept_within(r->service_listener);
  if (s->service_fd < 0) {
    fatal("the srv did not reach the service");
  }
  set_recv_timeout(s->service_fd, WAIT_MS);
}

static void single_join(single_t *s, enum relay_action action, int at) {
  rig_t *r = s->rig;
  s->pair = relay_join(r->daemon_listener, r->client_listener, r->params.tunnel_cipher != TUNNEL_CIPHER_UNKNOWN,
                       action, at);
  if (s->pair == NULL) {
    fatal("the srv did not reach the relay");
  }
}

static void single_finish(single_t *s, const char *what) {
  rig_wait(s->rig, what);
  if (s->service_fd >= 0) {
    close(s->service_fd);
  }
  client_close(&s->client);
  relay_finish(s->pair, s->d2c, &s->d2c_len);
  rig_close(s->rig);
}

static single_t single_state;

// Bytes both ways, then the service ends first: the client gets the
// daemon-to-client end record, the client's later bytes still reach the
// service, and the client's end record then closes the service socket cleanly
static void single_service_ends(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(1);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PASS, 0);

  static unsigned char up[PAYLOAD], down[PAYLOAD], later[PAYLOAD], got[PAYLOAD * 2];
  payload(up, sizeof(up), 1);
  payload(down, sizeof(down), 2);
  payload(later, sizeof(later), 3);
  client_send(&s->client, up, sizeof(up), 1000);
  bool up_ok = recv_exact(s->service_fd, got, sizeof(up)) && memcmp(got, up, sizeof(up)) == 0;
  check(up_ok, "%s single: %d bytes from the client reach the service", name, PAYLOAD);

  send_bytes(s->service_fd, down, sizeof(down));
  received_t rx = client_read(&s->client, got, sizeof(down));
  check(rx.len == sizeof(down) && memcmp(got, down, sizeof(down)) == 0 && rx.failed == 0,
        "%s single: %d bytes from the service reach the client", name, PAYLOAD);

  long mark = log_mark();
  shutdown(s->service_fd, SHUT_WR);
  rx = client_read_to_end(&s->client, got);
  check(rx.ended && rx.stream_end && rx.len == 0,
        "%s single: A direction that ends normally sends an end record: when the service finishes sending, the "
        "client gets the end record, then the end of the stream",
        name);
  client_send(&s->client, later, sizeof(later), 1000);
  check(recv_exact(s->service_fd, got, sizeof(later)) && memcmp(got, later, sizeof(later)) == 0,
        "%s single: A direction that has ended leaves the other direction open: the client's later %d bytes still "
        "reach the service",
        name, PAYLOAD);
  client_finish(&s->client);
  size_t rest = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &rest);
  check(ending == END_CLEAN && rest == 0,
        "%s single: the client's end record then closes the service socket cleanly (saw %s, %zu more bytes)", name,
        ending_name(ending), rest);
  single_finish(s, "single-mode srv after both ends");
  check(r->result == 0, "%s single: the srv returns 0 (%d)", name, r->result);
  char *logged = log_since(mark);
  check(count_of(logged, "[WARN]") == 0 && count_of(logged, "[ERROR]") == 0,
        "%s single: a service ending first logs no warning and no error", name);
  free(logged);

  check_d2c_direction(name, cipher, k->secret_d2c, k->iv_d2c, k->secret_c2d, k->iv_c2d, s->d2c, s->d2c_len, down,
                      sizeof(down), true);
}

// The client ends first: the service gets every byte and the end of the
// stream, the service's later bytes still reach the client, and the
// service's end sends the daemon-to-client end record
static void single_client_ends(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(2);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PASS, 0);

  static unsigned char up[PAYLOAD], down[PAYLOAD], got[PAYLOAD * 2];
  payload(up, sizeof(up), 3);
  payload(down, sizeof(down), 4);
  client_send(&s->client, up, sizeof(up), TUNNEL_RECORD_MAX_PLAINTEXT);
  long mark = log_mark();
  client_finish(&s->client);
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  check(ending == END_CLEAN && len == sizeof(up) && memcmp(got, up, sizeof(up)) == 0,
        "%s single: after the client's end record the service has every byte and a clean end (saw %s, %zu bytes)",
        name, ending_name(ending), len);
  send_bytes(s->service_fd, down, sizeof(down));
  received_t rx = client_read(&s->client, got, sizeof(down));
  check(rx.len == sizeof(down) && memcmp(got, down, sizeof(down)) == 0 && rx.failed == 0,
        "%s single: the service's later %d bytes still reach the client", name, PAYLOAD);
  shutdown(s->service_fd, SHUT_WR);
  rx = client_read_to_end(&s->client, got);
  check(rx.ended && rx.stream_end && rx.len == 0 && rx.failed == 0,
        "%s single: when the service then finishes, the client gets the end record, then the end of the stream",
        name);
  single_finish(s, "single-mode srv after both ends");
  check(r->result == 0, "%s single: the srv returns 0 (%d)", name, r->result);
  char *logged = log_since(mark);
  check(count_of(logged, "[WARN]") == 0 && count_of(logged, "[ERROR]") == 0,
        "%s single: a clean client end logs no warning and no error", name);
  free(logged);
  check_d2c_direction(name, cipher, k->secret_d2c, k->iv_d2c, k->secret_c2d, k->iv_c2d, s->d2c, s->d2c_len, down,
                      sizeof(down), true);
}

// Once the service has ended, a failure in the client's direction still ends

// A cut-short connection logs its WARN line and nothing else at WARN or
// ERROR; a failed record logs its ERROR line and no warning
static void check_levels(const char *logged, const char *name, const char *what, const char *logged_once) {
  bool cut = strstr(logged_once, "cut short") != NULL;
  int warns = count_of(logged, "[WARN]"), errors = count_of(logged, "[ERROR]");
  check(cut ? warns == 1 && errors == 0 : warns == 0 && errors == 1,
        "%s %s: logged %s (%d warnings, %d errors)", name, what, cut ? "one warning and no error" : "one error and no warning",
        warns, errors);
}

// the connection at once, well inside the half-close bound
static void single_half_closed_failure(enum tunnel_cipher cipher, const char *what, enum relay_action action,
                                       size_t delivered, const char *logged_once) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys((unsigned char)(30 + action));
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, action, 0);

  unsigned char records[100], got[256];
  payload(records, sizeof(records), 5);
  long mark = log_mark();
  shutdown(s->service_fd, SHUT_WR);
  received_t rx = client_read_to_end(&s->client, got);
  check(rx.ended, "%s %s: the service's end record reached the client", name, what);
  client_send(&s->client, records, sizeof(records), sizeof(records));
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  check(len == delivered && memcmp(got, records, delivered) == 0 && ending == END_CLEAN,
        "%s %s: the service gets %zu bytes then a normal end, not a reset (saw %zu bytes then %s)", name, what,
        delivered, len, ending_name(ending));
  single_finish(s, what);
  char *logged = log_since(mark);
  check(count_of(logged, logged_once) == 1, "%s %s: logged once: \"%s\"", name, what, logged_once);
  check_levels(logged, name, what, logged_once);
  free(logged);
}

// The half-close bound the bound tests give the srv
#define TEST_HALF_CLOSE_MS 300

static long ms_since(const struct timespec *start) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (long)(now.tv_sec - start->tv_sec) * 1000 + (now.tv_nsec - start->tv_nsec) / 1000000;
}

// One direction ends and nothing more is relayed: the srv ends the
// connection once the half-close bound has passed, and not before
static void single_half_close_bound(enum tunnel_cipher cipher, bool client_first) {
  const char *name = tunnel_cipher_name(cipher);
  const char *who = client_first ? "after the client's end" : "after the service's end";
  record_keys_t *k = make_record_keys(client_first ? 5 : 6);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  r->params.half_close_timeout_ms = TEST_HALF_CLOSE_MS;
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PASS, 0);

  unsigned char got[256];
  long mark = log_mark();
  struct timespec ended;
  clock_gettime(CLOCK_MONOTONIC, &ended);
  if (client_first) {
    client_finish(&s->client);
  } else {
    shutdown(s->service_fd, SHUT_WR);
  }
  received_t rx = client_read_to_end(&s->client, got);
  rig_wait(s->rig, "single-mode srv waiting out its half-close bound");
  long waited = ms_since(&ended);
  check(waited >= TEST_HALF_CLOSE_MS,
        "%s single: A half-closed connection that goes quiet is closed: %s with nothing relayed, the srv ends the "
        "connection after %d ms, not before (%ld ms)",
        name, who, TEST_HALF_CLOSE_MS, waited);
  check(rx.stream_end && rx.ended == !client_first,
        "%s single: %s the client %s the daemon-to-client end record", name, who,
        client_first ? "does not get" : "gets");
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  check(len == 0 && ending == END_CLEAN, "%s single: %s the service socket gets a normal end, not a reset (saw %s)",
        name, who, ending_name(ending));
  single_finish(s, "single-mode srv after its half-close bound");
  char *logged = log_since(mark);
  check(count_of(logged, "Tunnel connection closed: nothing relayed for") == 1 && count_of(logged, "cut short") == 0,
        "%s single: %s the bound's end is logged once, and not as cut short", name, who);
  free(logged);
}

// The client ends, the service has its end, then the relay acts after the end
// record: the srv ends the connection at once, the service still open
static void single_after_client_end(enum tunnel_cipher cipher, const char *what, enum relay_action action,
                                    const char *logged_once) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys((unsigned char)(40 + action));
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, action, 2);

  unsigned char records[200], got[512];
  payload(records, sizeof(records), 6);
  long mark = log_mark();
  client_send(&s->client, records, 100, 100);
  client_send(&s->client, records + 100, 100, 100);
  client_finish(&s->client);
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  check(len == sizeof(records) && memcmp(got, records, len) == 0 && ending == END_CLEAN,
        "%s %s: the service has every byte and the end of its input (saw %zu bytes then %s)", name, what, len,
        ending_name(ending));
  unsigned char byte = 1;
  ssize_t ignored = write(s->pair->go[1], &byte, 1);
  (void)ignored;
  rig_wait(s->rig, what);
  check(r->result == 0, "%s %s: the srv ends the connection without waiting for the service (%d)", name, what,
        r->result);
  single_finish(s, what);
  char *logged = log_since(mark);
  if (logged_once != NULL) {
    check(count_of(logged, logged_once) == 1, "%s %s: logged once: \"%s\"", name, what, logged_once);
  } else {
    check(count_of(logged, "cut short") == 0 && count_of(logged, "[ERROR]") == 0,
          "%s %s: no cut-short warning and no error logged", name, what);
  }
  free(logged);
}

// The half-close bound starts when the first direction ends, however long the
// connection was quiet before
static void single_half_close_after_idle(enum tunnel_cipher cipher, bool client_first) {
  const char *name = tunnel_cipher_name(cipher);
  const char *who = client_first ? "the client's end" : "the service's end";
  record_keys_t *k = make_record_keys(client_first ? 8 : 10);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  r->params.half_close_timeout_ms = TEST_HALF_CLOSE_MS;
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PASS, 0);

  struct timespec quiet = {.tv_sec = 0, .tv_nsec = (TEST_HALF_CLOSE_MS + 100) * 1000000L};
  nanosleep(&quiet, NULL);
  long mark = log_mark();
  unsigned char got[256];
  size_t len = 0;
  bool late = false, ended_cleanly = false;
  if (client_first) {
    client_finish(&s->client);
    read_to_end(s->service_fd, got, sizeof(got), &len);
    send_bytes(s->service_fd, "late", 4);
    received_t rx = client_read(&s->client, got, 4);
    late = rx.len == 4 && memcmp(got, "late", 4) == 0;
    shutdown(s->service_fd, SHUT_WR);
    ended_cleanly = client_read_to_end(&s->client, got).ended;
  } else {
    shutdown(s->service_fd, SHUT_WR);
    client_read_to_end(&s->client, got);
    client_send(&s->client, (const unsigned char *)"late", 4, 4);
    late = recv_exact(s->service_fd, got, 4) && memcmp(got, "late", 4) == 0;
    client_finish(&s->client);
    ended_cleanly = read_to_end(s->service_fd, got, sizeof(got), &len) == END_CLEAN;
  }
  check(late && ended_cleanly, "%s single: after %d ms quiet, %s still leaves the other direction open", name,
        TEST_HALF_CLOSE_MS + 100, who);
  single_finish(s, "single-mode srv after a quiet start");
  char *logged = log_since(mark);
  check(count_of(logged, "nothing relayed for") == 0, "%s single: after %s the bound did not end it", name, who);
  free(logged);
}

// The half-close bound and traffic step the traffic test uses: a stall of up
// to the difference between them cannot close the connection early
#define TRAFFIC_BOUND_MS 800
#define TRAFFIC_STEP_MS 200

// Traffic in the open direction restarts the half-close bound: once one end
// has finished, bytes from the other keep arriving after more than a bound has
// passed, and once they stop the connection closes a bound after the last
static void single_half_close_traffic(enum tunnel_cipher cipher, bool client_first) {
  const char *name = tunnel_cipher_name(cipher);
  const char *who = client_first ? "after the client's end" : "after the service's end";
  record_keys_t *k = make_record_keys(client_first ? 7 : 9);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  r->params.half_close_timeout_ms = TRAFFIC_BOUND_MS;
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PASS, 0);

  long mark = log_mark();
  unsigned char got[256];
  size_t len = 0;
  if (client_first) {
    client_finish(&s->client);
    read_to_end(s->service_fd, got, sizeof(got), &len);
  } else {
    shutdown(s->service_fd, SHUT_WR);
    client_read_to_end(&s->client, got);
  }
  // NOTE: the srv's direction ended before the test saw it end, so time
  // measured from here is never more than the srv has measured
  struct timespec ended, last_sent;
  clock_gettime(CLOCK_MONOTONIC, &ended);
  last_sent = ended;
  int sent = 0, received = 0;
  long last_arrived = 0;
  struct timespec step = {.tv_sec = 0, .tv_nsec = TRAFFIC_STEP_MS * 1000000L};
  while (received == sent && ms_since(&ended) <= TRAFFIC_BOUND_MS + TRAFFIC_STEP_MS) {
    nanosleep(&step, NULL);
    clock_gettime(CLOCK_MONOTONIC, &last_sent);
    sent++;
    bool arrived;
    if (client_first) {
      send_bytes(s->service_fd, "tick", 4);
      received_t rx = client_read(&s->client, got, 4);
      arrived = rx.len == 4 && memcmp(got, "tick", 4) == 0;
    } else {
      client_send(&s->client, (const unsigned char *)"tick", 4, 4);
      arrived = recv_exact(s->service_fd, got, 4) && memcmp(got, "tick", 4) == 0;
    }
    if (arrived) {
      received++;
      last_arrived = ms_since(&ended);
    }
  }
  check(received == sent && last_arrived > TRAFFIC_BOUND_MS,
        "%s single: %s, bytes every %d ms keep arriving past the %d ms bound (%d of %d, the last %ld ms after the end)",
        name, who, TRAFFIC_STEP_MS, TRAFFIC_BOUND_MS, received, sent, last_arrived);

  if (client_first) {
    client_read_to_end(&s->client, got);
  } else {
    read_to_end(s->service_fd, got, sizeof(got), &len);
  }
  long quiet = ms_since(&last_sent);
  check(quiet >= TRAFFIC_BOUND_MS, "%s single: %s, once the bytes stop the connection closes no sooner than %d ms after "
        "the last (%ld ms)", name, who, TRAFFIC_BOUND_MS, quiet);
  rig_wait(s->rig, "single-mode srv after traffic stops");
  single_finish(s, "single-mode srv after traffic stops");
  char *logged = log_since(mark);
  check(count_of(logged, "nothing relayed for") == 1 && count_of(logged, "cut short") == 0,
        "%s single: %s the bound ended it once, with no cut-short warning", name, who);
  free(logged);
}

// Bytes that never make up a whole record are not relayed: after the
// service's end, the relay sends less than a whole record a byte at a time,
// each step inside the bound, for longer than the bound, and the connection
// still closes once the bound has passed
static void single_half_close_partial_frame(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(11);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  r->params.half_close_timeout_ms = TRAFFIC_BOUND_MS;
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PIECES, 0);

  long mark = log_mark();
  unsigned char got[256], record[100];
  payload(record, sizeof(record), 11);
  shutdown(s->service_fd, SHUT_WR);
  client_read_to_end(&s->client, got);
  struct timespec ended;
  clock_gettime(CLOCK_MONOTONIC, &ended);
  client_send(&s->client, record, sizeof(record), sizeof(record));
  int pieces = 0, most = 3 * TRAFFIC_BOUND_MS / TRAFFIC_STEP_MS;
  long closed_at = -1;
  struct timespec step = {.tv_sec = 0, .tv_nsec = TRAFFIC_STEP_MS * 1000000L};
  unsigned char go = 1;
  while (pieces < most) {
    nanosleep(&step, NULL);
    if (task_done(&s->rig->srv_task)) {
      closed_at = ms_since(&ended);
      break;
    }
    ssize_t ignored = write(s->pair->go[1], &go, 1);
    (void)ignored;
    pieces++;
  }
  unsigned char stop = 0;
  ssize_t ignored = write(s->pair->go[1], &stop, 1);
  (void)ignored;
  check(closed_at >= TRAFFIC_BOUND_MS,
        "%s single: after the service's end, a byte of an incomplete record every %d ms does not keep the connection "
        "open: it closed %ld ms after the end, no sooner than the %d ms bound, while bytes were still arriving (%d "
        "sent)",
        name, TRAFFIC_STEP_MS, closed_at, TRAFFIC_BOUND_MS, pieces);
  rig_wait(s->rig, "single-mode srv while an incomplete record arrives");
  single_finish(s, "single-mode srv while an incomplete record arrives");
  char *logged = log_since(mark);
  check(count_of(logged, "nothing relayed for") == 1, "%s single: the bound's end is logged once", name);
  free(logged);
}

// A service that resets its socket has not finished sending: the srv sends
// no end record
static void single_service_resets(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(4);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_PASS, 0);

  unsigned char got[256];
  send_bytes(s->service_fd, "partial", 7);
  received_t rx = client_read(&s->client, got, 7);
  check(rx.len == 7 && memcmp(got, "partial", 7) == 0, "%s single: the service's bytes reach the client", name);
  long mark = log_mark();
  close_by_reset(s->service_fd);
  s->service_fd = -1;
  rx = client_read_to_end(&s->client, got);
  check(rx.stream_end && !rx.ended && rx.len == 0 && rx.failed == 0,
        "%s single: a service that resets its socket gets no end record sent for it", name);
  single_finish(s, "single-mode srv after the service reset");
  char *logged = log_since(mark);
  check(count_of(logged, "cut short") == 0, "%s single: a connection the service ended is not logged as cut short",
        name);
  free(logged);
}

// A client that seals with the daemon-to-client secret and IV is refused
static void single_wrong_direction(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(3);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_records(&s->client, r->client_port, cipher, k->secret_d2c, k->iv_d2c, k->secret_c2d, k->iv_c2d);
  single_join(s, T_PASS, 0);

  long mark = log_mark();
  client_send_text(&s->client, "sealed the wrong way");
  unsigned char got[256];
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  check(len == 0 && ending == END_CLEAN,
        "%s single: records sealed daemon-to-client deliver nothing, and the service socket gets a normal end, not "
        "a reset (saw %s, %zu bytes)",
        name, ending_name(ending), len);
  single_finish(s, "single-mode srv after a wrong-direction record");
  char *logged = log_since(mark);
  check(count_of(logged, "Tunnel connection ended: a record failed authentication") == 1,
        "%s single: the failed record is logged once", name);
  free(logged);
}

// ---------------------------------------------------------------------------
// The relay alters a connection, single mode: the client sends two 100-byte
// records (and its end record when asked) and the relay acts on one of them

static void altered_case(enum tunnel_cipher cipher, const char *what, enum relay_action action, int at, bool send_end,
                        size_t delivered_records, const char *logged_once,
                        bool no_cut_short) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys((unsigned char)(10 + action));
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, action, at);

  unsigned char records[200], got[1024];
  payload(records, sizeof(records), 9);
  long mark = log_mark();
  if (action == T_REFLECT) {
    // The srv's first record exists before the client sends
    send_bytes(s->service_fd, "hello", 5);
    received_t rx = client_read(&s->client, got, 5);
    check(rx.len == 5, "%s %s: the srv's first record reached the client", name, what);
  }
  client_send(&s->client, records, 100, 100);
  client_send(&s->client, records + 100, 100, 100);
  if (send_end) {
    client_finish(&s->client);
  }
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  shutdown(s->service_fd, SHUT_WR);
  size_t want = delivered_records * 100;
  check(len == want && memcmp(got, records, want) == 0 && ending == END_CLEAN,
        "%s %s: the service gets %zu bytes then a normal end, not a reset (saw %zu bytes then %s)", name, what, want,
        len, ending_name(ending));
  single_finish(s, what);
  char *logged = log_since(mark);
  if (logged_once != NULL) {
    check(count_of(logged, logged_once) == 1, "%s %s: logged once: \"%s\"", name, what, logged_once);
    check_levels(logged, name, what, logged_once);
  }
  if (no_cut_short) {
    check(count_of(logged, "[WARN]") == 0 && count_of(logged, "[ERROR]") == 0,
          "%s %s: no warning and no error logged", name, what);
  }
  free(logged);
}

// The srv's own socket to the service, found by its two ports
static int srv_service_socket(const rig_t *r, int service_fd) {
  struct sockaddr_in peer;
  socklen_t len = sizeof(peer);
  if (getpeername(service_fd, (struct sockaddr *)&peer, &len) != 0) {
    fatal("the service socket has no peer");
  }
  for (int fd = 0; fd < FD_SETSIZE; fd++) {
    struct sockaddr_in local, remote;
    socklen_t local_len = sizeof(local), remote_len = sizeof(remote);
    if (getsockname(fd, (struct sockaddr *)&local, &local_len) == 0 && local.sin_family == AF_INET &&
        getpeername(fd, (struct sockaddr *)&remote, &remote_len) == 0 && ntohs(remote.sin_port) == r->service_port &&
        local.sin_port == peer.sin_port) {
      return fd;
    }
  }
  fatal("the srv's socket to the service was not found");
  return -1;
}

// Fills what the srv's socket to the service can hold, so that the srv's next
// write to it waits until the service reads; returns how many bytes it took.
// A send that makes no progress within the bound means the service's window
// and the srv's send buffer are full, since the service never reads.
static size_t fill_toward_service(int srv_fd) {
  static const unsigned char junk[4096];
  struct timeval bound = {.tv_sec = 0, .tv_usec = 100 * 1000}, none = {0, 0};
  setsockopt(srv_fd, SOL_SOCKET, SO_SNDTIMEO, &bound, sizeof(bound));
  size_t filled = 0;
  for (;;) {
    ssize_t n = send(srv_fd, junk, sizeof(junk), 0);
    if (n > 0) {
      filled += (size_t)n;
      continue;
    }
    if (n < 0 && errno == EINTR) {
      continue;
    }
    break;
  }
  bool full = errno == EAGAIN || errno == EWOULDBLOCK;
  setsockopt(srv_fd, SOL_SOCKET, SO_SNDTIMEO, &none, sizeof(none));
  if (!full) {
    fatal("filling the srv's socket to the service failed");
  }
  return filled;
}

// The service sends until the srv closes its socket, which it does once a send
// to the relay has failed
static void service_sends_until_closed(single_t *s) {
  struct timeval bound = {.tv_sec = WAIT_MS / 1000, .tv_usec = 0};
  setsockopt(s->service_fd, SOL_SOCKET, SO_SNDTIMEO, &bound, sizeof(bound));
  struct timespec deadline = deadline_in(WAIT_MS);
  unsigned char chunk[TUNNEL_RECORD_MAX_PLAINTEXT];
  payload(chunk, sizeof(chunk), 12);
  while (send(s->service_fd, chunk, sizeof(chunk), 0) > 0) {
    if (deadline_passed(&deadline)) {
      fatal("the srv kept taking the service's bytes after the relay closed its connection");
    }
  }
}

// The relay resets the srv's connection while the srv is still delivering the
// client's records to a service that does not read, then the service sends: the
// srv first sees the reset when it sends that to the relay
static void single_reset_seen_sending(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  const char *what = "A connection cut short is reported as cut short: a reset the srv sees first when sending";
  record_keys_t *k = make_record_keys(50);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  int small = 4096;
  setsockopt(r->service_listener, SOL_SOCKET, SO_RCVBUF, &small, sizeof(small));
  single_t *s = &single_state;
  single_start(s, r);
  size_t filled = fill_toward_service(srv_service_socket(r, s->service_fd));
  check(filled > 0, "%s %s: the srv's socket to the service is full (%zu bytes)", name, what, filled);
  client_for(&s->client, r->client_port, cipher, k);
  enum { RECORDS = 16 };
  single_join(s, T_RESET, RECORDS - 1);

  static unsigned char records[RECORDS * TUNNEL_RECORD_MAX_PLAINTEXT];
  payload(records, sizeof(records), 11);
  long mark = log_mark();
  client_send(&s->client, records, sizeof(records), TUNNEL_RECORD_MAX_PLAINTEXT);
  task_join_within(&s->pair->d2c_task, WAIT_MS, "the relay's reset of the srv's connection");

  service_sends_until_closed(s);
  single_finish(s, what);
  char *logged = log_since(mark);
  check(count_of(logged, "Tunnel connection was cut short") == 1, "%s %s: logged once: \"%s\"", name, what,
        "Tunnel connection was cut short");
  check_levels(logged, name, what, "Tunnel connection was cut short");
  free(logged);
}

// The client's end record arrives, then the relay closes the srv's connection,
// then the service sends: the srv sees the close when it sends that to the
// relay, after the end record, so nothing was cut short
static void single_close_seen_sending_after_end(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  const char *what = "the end record, then a close the srv sees first when sending";
  record_keys_t *k = make_record_keys(51);
  rig_t *r = rig_new(false);
  rig_records(r, cipher, k);
  single_t *s = &single_state;
  single_start(s, r);
  client_for(&s->client, r->client_port, cipher, k);
  single_join(s, T_CLOSE, 2);

  unsigned char records[200], got[512];
  payload(records, sizeof(records), 13);
  long mark = log_mark();
  client_send(&s->client, records, 100, 100);
  client_send(&s->client, records + 100, 100, 100);
  client_finish(&s->client);
  size_t len = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &len);
  check(len == sizeof(records) && memcmp(got, records, len) == 0 && ending == END_CLEAN,
        "%s %s: the service has every byte and the end of its input (saw %zu bytes then %s)", name, what, len,
        ending_name(ending));
  task_join_within(&s->pair->d2c_task, WAIT_MS, "the relay's close of the srv's connection");
  service_sends_until_closed(s);
  single_finish(s, what);
  char *logged = log_since(mark);
  check(count_of(logged, "cut short") == 0 && count_of(logged, "[WARN]") == 0 && count_of(logged, "[ERROR]") == 0,
        "%s %s: no cut-short warning and no error logged", name, what);
  free(logged);
}

static void altered_cases(enum tunnel_cipher cipher) {
  const char *auth = "Tunnel connection ended: a record failed authentication";
  const char *length = "Tunnel connection ended: a record's length is above the maximum";
  const char *cut_short = "Tunnel connection was cut short";
  altered_case(cipher, "A record with one bit changed ends the connection: one bit of the second record changed",
               T_FLIP, 1, false, 1, auth, false);
  altered_case(cipher,
               "A record whose length field was changed ends the connection: the second record's length changed",
               T_LENGTH, 1, false, 1, auth, false);
  altered_case(cipher,
               "A length above the maximum is refused before anything is buffered: a length above the maximum, then "
               "nothing",
               T_OVERSIZE, 1, false, 1, length, false);
  altered_case(cipher, "A record sent twice ends the connection: the first record sent twice", T_DUPLICATE, 0, false,
               1, auth, false);
  altered_case(cipher, "the first record dropped", T_DROP, 0, false, 0, auth, false);
  altered_case(cipher, "A record from the other direction ends the connection: the srv's own record sent back to it",
               T_REFLECT, 0, false, 0, auth, false);
  altered_case(cipher,
               "A connection cut short is reported as cut short: half the second record, then the end of the stream",
               T_TRUNCATE, 1, false, 1, cut_short, false);
  altered_case(cipher, "A connection cut short is reported as cut short: the end of the stream before the end record",
               T_CUT, 1, false, 2, cut_short, false);
  altered_case(cipher, "A connection cut short is reported as cut short: a reset after the first record", T_RESET, 0,
               false, 1, cut_short, false);
  altered_case(cipher,
               "A connection cut short is reported as cut short: both records in one write, then the end of the "
               "stream",
               T_BATCH_CUT, 1, false, 2, cut_short, false);
  altered_case(cipher, "the end record, then a reset once the srv has ended its own direction", T_END_RESET, 2, true,
               2, NULL, true);
  single_reset_seen_sending(cipher);
  single_close_seen_sending_after_end(cipher);
}

// ---------------------------------------------------------------------------
// Multi mode

typedef struct {
  int service_fd;
  pair_t *pair;
  client_t client;
  unsigned char d2c[sizeof(((pair_t *)0)->d2c)];
  size_t d2c_len;
} conn_t;

static conn_t conn_state;

// Takes the srv's next connection, once a connect message has asked for it,
// and joins the client to it through the relay
static bool conn_open(conn_t *c, rig_t *r, client_t *client) {
  c->service_fd = accept_within(r->service_listener);
  if (c->service_fd < 0) {
    return false;
  }
  set_recv_timeout(c->service_fd, WAIT_MS);
  c->client = *client;
  c->pair = relay_join(r->daemon_listener, r->client_listener, client->protection == RECORDS, T_PASS, 0);
  return c->pair != NULL;
}

static void conn_close(conn_t *c) {
  close(c->service_fd);
  client_close(&c->client);
  relay_finish(c->pair, c->d2c, &c->d2c_len);
}

// "ping" one way, "pong" the other
static bool conn_round_trip(conn_t *c) {
  unsigned char got[8];
  if (!client_send(&c->client, (const unsigned char *)"ping", 4, 4) || !recv_exact(c->service_fd, got, 4) ||
      memcmp(got, "ping", 4) != 0) {
    return false;
  }
  if (!send_bytes(c->service_fd, "pong", 4)) {
    return false;
  }
  received_t rx = client_read(&c->client, got, 4);
  return rx.len == 4 && memcmp(got, "pong", 4) == 0;
}

static void connect_line(char *out, size_t out_size, const record_keys_t *k) {
  snprintf(out, out_size, "connect:%s:%s:%s:%s\n", k->b64_secret_c2d, k->b64_iv_c2d, k->b64_secret_d2c,
           k->b64_iv_d2c);
}

static client_t control_client;
static pair_t *control_pair;

static void control_join(rig_t *r, enum relay_action action, int at) {
  control_pair = relay_join(r->daemon_listener, r->client_listener, r->params.tunnel_cipher != TUNNEL_CIPHER_UNKNOWN,
                            action, at);
  if (control_pair == NULL) {
    fatal("the srv's control channel did not reach the relay");
  }
}

static void control_finish(rig_t *r, const char *what, unsigned char *d2c, size_t *d2c_len) {
  rig_wait(r, what);
  client_close(&control_client);
  relay_finish(control_pair, d2c, d2c_len);
}

// With no connections the srv ends its session after its timeout, and ends
// the control channel with its end record
static void multi_idle(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(40);
  rig_t *r = rig_new(true);
  rig_records(r, cipher, k);
  r->params.timeout = 1;
  rig_start(r);
  client_for(&control_client, r->client_port, cipher, k);
  control_join(r, T_PASS, 0);
  unsigned char got[64];
  received_t rx = client_read_to_end(&control_client, got);
  check(rx.ended && rx.len == 0, "%s multi: an idle srv ends its control channel with its end record", name);
  task_join_within(&r->srv_task, WAIT_MS + 2000, "idle multi-mode srv");
  check(r->result == 0, "%s multi: the idle srv returns 0 (%d)", name, r->result);
  static unsigned char d2c[sizeof(((pair_t *)0)->d2c)];
  size_t d2c_len = 0;
  client_close(&control_client);
  relay_finish(control_pair, d2c, &d2c_len);
  rig_close(r);
  check_d2c_direction("multi control channel", cipher, k->secret_d2c, k->iv_d2c, k->secret_c2d, k->iv_c2d, d2c,
                      d2c_len, (const unsigned char *)"", 0, true);
}

// A session: a heartbeat, a connection with fresh keys carrying bytes both
// ways, a connection sealed the wrong way, then the client's end record on
// the control channel
static void multi_session(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(50);
  record_keys_t *fresh = make_record_keys(51);
  record_keys_t *fresh2 = make_record_keys(52);
  rig_t *r = rig_new(true);
  rig_records(r, cipher, k);
  rig_start(r);
  client_for(&control_client, r->client_port, cipher, k);
  control_join(r, T_PASS, 0);

  long mark = log_mark();
  char line[256];
  connect_line(line, sizeof(line), fresh);
  client_send_text(&control_client, "heartbeat:1\n");
  client_send_text(&control_client, line);
  client_t data;
  client_for(&data, r->client_port, cipher, fresh);
  conn_t *c = &conn_state;
  check(conn_open(c, r, &data), "%s multi: a connect message with four good values opens a connection", name);
  static unsigned char up[PAYLOAD], down[PAYLOAD], got[PAYLOAD * 2];
  payload(up, sizeof(up), 4);
  payload(down, sizeof(down), 5);
  client_send(&c->client, up, sizeof(up), 700);
  check(recv_exact(c->service_fd, got, sizeof(up)) && memcmp(got, up, sizeof(up)) == 0,
        "%s multi: %d bytes from the client reach the service under the connection's own keys", name, PAYLOAD);
  send_bytes(c->service_fd, down, sizeof(down));
  received_t rx = client_read(&c->client, got, sizeof(down));
  check(rx.len == sizeof(down) && memcmp(got, down, sizeof(down)) == 0,
        "%s multi: %d bytes from the service reach the client under the connection's own keys", name, PAYLOAD);
  client_finish(&c->client);
  size_t rest = 0;
  enum ending ending = read_to_end(c->service_fd, got, sizeof(got), &rest);
  check(ending == END_CLEAN && rest == 0, "%s multi: the connection's end record ends the service's input cleanly",
        name);
  send_bytes(c->service_fd, "later", 5);
  rx = client_read(&c->client, got, 5);
  check(rx.len == 5 && memcmp(got, "later", 5) == 0, "%s multi: the service's later bytes still reach the client",
        name);
  shutdown(c->service_fd, SHUT_WR);
  rx = client_read_to_end(&c->client, got);
  check(rx.ended && rx.stream_end, "%s multi: the service's end sends the daemon-to-client end record", name);
  conn_close(c);
  static unsigned char down_later[PAYLOAD + 5];
  memcpy(down_later, down, sizeof(down));
  memcpy(down_later + sizeof(down), "later", 5);
  check_d2c_direction("multi connection", cipher, fresh->secret_d2c, fresh->iv_d2c, fresh->secret_c2d,
                      fresh->iv_c2d, c->d2c, c->d2c_len, down_later, sizeof(down_later), true);
  bool ended = false;
  size_t opened_len = 0;
  static unsigned char opened[sizeof(((pair_t *)0)->d2c)];
  int session = open_captured(cipher, k->secret_d2c, k->iv_d2c, c->d2c, c->d2c_len, opened, &opened_len, &ended);
  check(session == TUNNEL_RECORD_ERR_AUTH, "%s multi: and not with the session's daemon-to-client keys (%d)", name,
        session);
  char *logged = log_since(mark);
  check(count_of(logged, "[WARN]") == 0 && count_of(logged, "[ERROR]") == 0,
        "%s multi: a heartbeat and a clean connection log no warning and no error", name);
  free(logged);

  // A connection whose client seals with its daemon-to-client keys
  mark = log_mark();
  connect_line(line, sizeof(line), fresh2);
  client_send_text(&control_client, line);
  client_records(&data, r->client_port, cipher, fresh2->secret_d2c, fresh2->iv_d2c, fresh2->secret_c2d,
                 fresh2->iv_c2d);
  check(conn_open(c, r, &data), "%s multi: a second connect message opens a second connection", name);
  client_send_text(&c->client, "sealed the wrong way");
  size_t len = 0;
  ending = read_to_end(c->service_fd, got, sizeof(got), &len);
  check(len == 0 && ending == END_CLEAN,
        "%s multi: records sealed daemon-to-client deliver nothing, and the service socket gets a normal end, not a "
        "reset (saw %s)",
        name, ending_name(ending));
  conn_close(c);
  logged = log_since(mark);
  check(count_of(logged, "Tunnel connection ended: a record failed authentication") == 1,
        "%s multi: the failed record is logged once", name);
  free(logged);

  // The client ends the control channel
  mark = log_mark();
  client_finish(&control_client);
  control_finish(r, "multi-mode srv after the control channel's end record", NULL, NULL);
  rig_close(r);
  check(r->result == 0, "%s multi: the control channel's end record ends the srv with 0 (%d)", name, r->result);
  logged = log_since(mark);
  check(count_of(logged, "Tunnel control channel ended with its end record") == 1 &&
            count_of(logged, "cut short") == 0,
        "%s multi: the control channel's clean end is logged as such", name);
  free(logged);
}

// A control record with one bit changed: the srv does not act on it and the
// session ends
static void multi_altered_control(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(60);
  record_keys_t *fresh = make_record_keys(61);
  rig_t *r = rig_new(true);
  rig_records(r, cipher, k);
  rig_start(r);
  client_for(&control_client, r->client_port, cipher, k);
  control_join(r, T_FLIP, 0);
  long mark = log_mark();
  char line[256];
  connect_line(line, sizeof(line), fresh);
  client_send_text(&control_client, line);
  control_finish(r, "multi-mode srv after an altered control record", NULL, NULL);
  check(r->result != 0,
        "%s multi: The control channel is carried in authenticated records: an altered control record ends the "
        "session (%d)",
        name, r->result);
  check(!connection_pending(r->service_listener, ABSENCE_MS) && !connection_pending(r->daemon_listener, 0),
        "%s multi: and opens no connection", name);
  rig_close(r);
  char *logged = log_since(mark);
  check(count_of(logged, "Tunnel control channel ended: a record failed authentication") == 1,
        "%s multi: the failed control record is logged once", name);
  free(logged);
}

// Control records sealed with the session's daemon-to-client keys end the session
static void multi_control_wrong_direction(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(62);
  record_keys_t *fresh = make_record_keys(63);
  rig_t *r = rig_new(true);
  rig_records(r, cipher, k);
  rig_start(r);
  client_records(&control_client, r->client_port, cipher, k->secret_d2c, k->iv_d2c, k->secret_c2d, k->iv_c2d);
  control_join(r, T_PASS, 0);
  char line[256];
  connect_line(line, sizeof(line), fresh);
  client_send_text(&control_client, line);
  control_finish(r, "multi-mode srv after a wrong-direction control record", NULL, NULL);
  check(r->result != 0 && !connection_pending(r->service_listener, ABSENCE_MS),
        "%s multi: control records sealed daemon-to-client end the session and open no connection (%d)", name,
        r->result);
  rig_close(r);
}

// A control channel that ends without its end record
static void multi_control_cut(enum tunnel_cipher cipher) {
  const char *name = tunnel_cipher_name(cipher);
  record_keys_t *k = make_record_keys(64);
  rig_t *r = rig_new(true);
  rig_records(r, cipher, k);
  rig_start(r);
  client_for(&control_client, r->client_port, cipher, k);
  control_join(r, T_PASS, 0);
  long mark = log_mark();
  shutdown(control_client.fd, SHUT_WR);
  control_finish(r, "multi-mode srv after its control channel was cut", NULL, NULL);
  rig_close(r);
  char *logged = log_since(mark);
  check(count_of(logged, "Tunnel control channel was cut short") == 1,
        "%s multi: A connection cut short is reported as cut short: a control channel ending without its end "
        "record is logged as cut short",
        name);
  check(r->result != 0, "%s multi: and the srv returns non-zero (%d)", name, r->result);
  free(logged);
}

// ---------------------------------------------------------------------------
// Refused connect messages: each refused line is followed by a good connect
// message, whose connection must be the only one the srv starts

typedef struct {
  const char *line;
  const char *reason;   // NULL for a line that is passed over without a refusal
  const char *scenario; // the scenario the refusal proves, or NULL
} refusal_t;

// Sends line, then the good connect message whose client is good; checks the
// refusal was logged once, naming no value, and that only the good
// connection opened and works
static void refused_then_good(rig_t *r, const char *session, const char *scenario, const char *line,
                              const char *reason, const char *good_line, client_t *good) {
  long mark = log_mark();
  client_send_text(&control_client, line);
  client_send_text(&control_client, good_line);
  conn_t *c = &conn_state;
  bool opened = conn_open(c, r, good);
  bool works = opened && conn_round_trip(c);
  if (opened) {
    conn_close(c);
  }
  char *logged = log_since(mark);
  char refused[256];
  snprintf(refused, sizeof(refused), "Refused a connect control message: %s", reason != NULL ? reason : "");
  int refusals = count_of(logged, "Refused a connect control message");
  bool refusal_ok = reason != NULL ? refusals == 1 && count_of(logged, refused) == 1 : refusals == 0;
  int started = count_of(logged, "Starting socket to socket srv");
  check(works && refusal_ok && started == 1 && no_value_in(logged) && !connection_pending(r->service_listener, 0),
        "%s%s%s: \"%.*s\" %s%s; the session goes on (works %d, refusals %d, connections started %d)",
        scenario != NULL ? scenario : "", scenario != NULL ? ": " : "", session, (int)strcspn(line, "\n"), line,
        reason != NULL ? "is refused: " : "is passed over", reason != NULL ? reason : "", works, refusals, started);
  free(logged);
}

// Sends line, whose client is c; checks no refusal was logged, naming no
// value, and that its connection opened and works
static void accepted(rig_t *r, const char *session, const char *what, const char *line, client_t *c) {
  long mark = log_mark();
  client_send_text(&control_client, line);
  conn_t *conn = &conn_state;
  bool opened = conn_open(conn, r, c);
  bool works = opened && conn_round_trip(conn);
  if (opened) {
    conn_close(conn);
  }
  char *logged = log_since(mark);
  int refusals = count_of(logged, "Refused a connect control message");
  int started = count_of(logged, "Starting socket to socket srv");
  check(works && refusals == 0 && started == 1 && no_value_in(logged),
        "%s: a connect message carrying %s is accepted and its connection works (works %d, refusals %d, connections "
        "started %d)",
        session, what, works, refusals, started);
  free(logged);
}

static void record_refusals(enum tunnel_cipher cipher) {
  record_keys_t *k = make_record_keys(70);
  record_keys_t *good = make_record_keys(71);
  rig_t *r = rig_new(true);
  rig_records(r, cipher, k);
  rig_start(r);
  client_for(&control_client, r->client_port, cipher, k);
  control_join(r, T_PASS, 0);

  char good_line[256];
  connect_line(good_line, sizeof(good_line), good);
  char two[256], three[256], five[256], empty_field[256], same[256], ctr_sizes[256], junk[256];
  snprintf(two, sizeof(two), "connect:%s:%s\n", good->b64_secret_c2d, good->b64_iv_c2d);
  snprintf(three, sizeof(three), "connect:%s:%s:%s\n", good->b64_secret_c2d, good->b64_iv_c2d, good->b64_secret_d2c);
  snprintf(five, sizeof(five), "connect:%s:%s:%s:%s:%s\n", good->b64_secret_c2d, good->b64_iv_c2d,
           good->b64_secret_d2c, good->b64_iv_d2c, good->b64_iv_d2c);
  snprintf(empty_field, sizeof(empty_field), "connect:%s::%s:%s:%s\n", good->b64_secret_c2d, good->b64_iv_c2d,
           good->b64_secret_d2c, good->b64_iv_d2c);
  snprintf(same, sizeof(same), "connect:%s:%s:%s:%s\n", good->b64_secret_c2d, good->b64_iv_c2d, good->b64_secret_c2d,
           good->b64_iv_d2c);
  ctr_keys_t *ctr = make_ctr_keys(72);
  snprintf(ctr_sizes, sizeof(ctr_sizes), "connect:%s:%s:%s:%s\n", ctr->key_c2d, ctr->iv_c2d, ctr->key_d2c,
           ctr->iv_d2c);
  snprintf(junk, sizeof(junk), "connect:%s:%s:%s:%s\n", good->b64_secret_c2d, "!!!!!!!!!!!!!!!!", good->b64_secret_d2c,
           good->b64_iv_d2c);
  const char *no_keys = "A daemon refuses a connection without keys in a session with a negotiated cipher";
  refusal_t refusals[] = {
      {"connect:no:encrypt\n", "it asks for no encryption", no_keys},
      {"connect:\n", "it carries no keys", no_keys},
      {"connect::::\n", "it carries no keys", no_keys},
      {two, "it does not carry exactly four values", NULL},
      {three, "it does not carry exactly four values", NULL},
      {five, "it does not carry exactly four values", NULL},
      {empty_field, "it does not carry exactly four values", NULL},
      {same, "both directions carry the same secret", "A daemon refuses a connection whose two directions share a key"},
      {ctr_sizes, "its values are not base64 of 32-byte secrets and 12-byte IVs", NULL},
      {junk, "its values are not base64 of 32-byte secrets and 12-byte IVs", NULL},
      {"heartbeat:7\n", NULL, NULL},
  };
  const char *name = tunnel_cipher_name(cipher);
  char session[64];
  snprintf(session, sizeof(session), "%s session", name);
  for (size_t i = 0; i < sizeof(refusals) / sizeof(refusals[0]); i++) {
    client_t c;
    client_for(&c, r->client_port, cipher, good);
    refused_then_good(r, session, refusals[i].scenario, refusals[i].line, refusals[i].reason, good_line, &c);
  }
  record_keys_t *padded = make_record_keys(73);
  char padded_line[256];
  snprintf(padded_line, sizeof(padded_line), " \t\vconnect:%s:%s:%s:%s\f \r\n", padded->b64_secret_c2d,
           padded->b64_iv_c2d, padded->b64_secret_d2c, padded->b64_iv_d2c);
  client_t c;
  client_for(&c, r->client_port, cipher, padded);
  accepted(r, session, "four values between spaces, tabs, a vertical tab, a form feed and a carriage return",
           padded_line, &c);
  client_finish(&control_client);
  control_finish(r, "multi-mode srv after the refusals", NULL, NULL);
  rig_close(r);
}

// An AES-CTR session, with a key for each direction (twin) or one key
// ---------------------------------------------------------------------------
// Sessions without a negotiated cipher through the same rig

// A session without a negotiated cipher: AES-CTR with a key for each direction,
// AES-CTR with one key, or unencrypted
enum control_kind { CTR_TWIN, CTR_ONE_KEY, UNENCRYPTED };

static const char *control_kind_name(enum control_kind kind) {
  return kind == CTR_TWIN ? "AES-CTR with a key for each direction" : kind == CTR_ONE_KEY ? "AES-CTR with one key"
                                                                                           : "unencrypted";
}

// A client for a session of kind under keys k
static void client_for_kind(client_t *c, uint16_t port, enum control_kind kind, ctr_keys_t *k) {
  if (kind == CTR_TWIN) {
    client_ctr(c, port, k->key_c2d, k->iv_c2d, k->key_d2c, k->iv_d2c);
  } else if (kind == CTR_ONE_KEY) {
    client_ctr(c, port, k->key_c2d, k->iv_c2d, k->key_c2d, k->iv_c2d);
  } else {
    client_plain(c, port);
  }
}

static void control_arm_single(enum control_kind kind) {
  const char *name = control_kind_name(kind);
  bool ctr = kind != UNENCRYPTED;
  ctr_keys_t *k = make_ctr_keys(kind == CTR_ONE_KEY ? 83 : 80);
  rig_t *r = rig_new(false);
  if (ctr) {
    rig_ctr(r, k, kind == CTR_TWIN);
  }
  single_t *s = &single_state;
  single_start(s, r);
  if (ctr) {
    client_for_kind(&s->client, r->client_port, kind, k);
  } else {
    client_plain(&s->client, r->client_port);
  }
  single_join(s, T_PASS, 0);
  static unsigned char up[PAYLOAD], down[PAYLOAD], got[PAYLOAD * 2];
  payload(up, sizeof(up), 6);
  payload(down, sizeof(down), 7);
  client_send(&s->client, up, sizeof(up), 1000);
  check(recv_exact(s->service_fd, got, sizeof(up)) && memcmp(got, up, sizeof(up)) == 0,
        "%s single: %d bytes from the client reach the service", name, PAYLOAD);
  send_bytes(s->service_fd, down, sizeof(down));
  received_t rx = client_read(&s->client, got, sizeof(down));
  check(rx.len == sizeof(down) && memcmp(got, down, sizeof(down)) == 0,
        "%s single: %d bytes from the service reach the client", name, PAYLOAD);
  shutdown(s->client.fd, SHUT_WR);
  size_t rest = 0;
  enum ending ending = read_to_end(s->service_fd, got, sizeof(got), &rest);
  check(ending == END_CLEAN && rest == 0, "%s single: the client's end closes the service socket cleanly (saw %s)",
        name, ending_name(ending));
  single_finish(s, "single-mode srv without a negotiated cipher");
  check(r->result == 0, "%s single: the srv returns 0 (%d)", name, r->result);
  check(s->d2c_len >= sizeof(down) && (ctr ? memcmp(s->d2c, down, sizeof(down)) != 0
                                           : memcmp(s->d2c, down, sizeof(down)) == 0),
        "%s single: the relay carries %s bytes", name, ctr ? "encrypted" : "the service's own");
}

static void control_arm_multi(enum control_kind kind) {
  const char *name = control_kind_name(kind);
  bool ctr = kind != UNENCRYPTED;
  ctr_keys_t *k = make_ctr_keys(kind == CTR_ONE_KEY ? 84 : 81);
  ctr_keys_t *fresh = make_ctr_keys(kind == CTR_ONE_KEY ? 85 : 82);
  rig_t *r = rig_new(true);
  if (ctr) {
    rig_ctr(r, k, kind == CTR_TWIN);
  }
  rig_start(r);
  client_for_kind(&control_client, r->client_port, kind, k);
  control_join(r, T_PASS, 0);
  char line[256];
  client_t data;
  if (kind == CTR_TWIN) {
    snprintf(line, sizeof(line), "connect:%s:%s:%s:%s\n", fresh->key_c2d, fresh->iv_c2d, fresh->key_d2c,
             fresh->iv_d2c);
    client_for_kind(&data, r->client_port, kind, fresh);
  } else if (kind == CTR_ONE_KEY) {
    snprintf(line, sizeof(line), "connect:%s:%s\n", fresh->key_c2d, fresh->iv_c2d);
    client_for_kind(&data, r->client_port, kind, fresh);
  } else {
    snprintf(line, sizeof(line), "connect:no:encrypt\n");
    client_plain(&data, r->client_port);
  }
  client_send_text(&control_client, line);
  conn_t *c = &conn_state;
  bool opened = conn_open(c, r, &data);
  check(opened && conn_round_trip(c), "%s multi: \"%.*s\" opens a connection that carries bytes both ways", name,
        (int)strcspn(line, ":"), line);
  if (opened) {
    conn_close(c);
  }
  shutdown(control_client.fd, SHUT_WR);
  control_finish(r, "multi-mode srv without a negotiated cipher", NULL, NULL);
  rig_close(r);
}

// ---------------------------------------------------------------------------

static enum tunnel_cipher cipher_arg(int argc, char **argv) {
  if (argc < 3) {
    fatal("this part needs a cipher name");
  }
  enum tunnel_cipher cipher = tunnel_cipher_parse(argv[2]);
  if (cipher == TUNNEL_CIPHER_UNKNOWN) {
    fatal("unknown cipher");
  }
  if (!tunnel_cipher_is_supported(cipher)) {
    printf("%s is not supported by this build: skipped\n", argv[2]);
    exit(77);
  }
  return cipher;
}

static enum tunnel_cipher first_supported_cipher(void) {
  if (tunnel_cipher_is_supported(TUNNEL_CIPHER_AES256GCM)) {
    return TUNNEL_CIPHER_AES256GCM;
  }
  if (tunnel_cipher_is_supported(TUNNEL_CIPHER_CHACHA20POLY1305)) {
    return TUNNEL_CIPHER_CHACHA20POLY1305;
  }
  printf("no tunnel cipher is supported by this build: skipped\n");
  exit(77);
}

int main(int argc, char **argv) {
  // Sockets are torn down mid-session by design
  signal(SIGPIPE, SIG_IGN);
  // NOTE: mbedtls builds its AES tables on the first key set, unguarded; the
  // srv sets its first key before it starts a thread, and so must this
  // process, whose client and srv threads set keys at once
  mbedtls_aes_context tables;
  unsigned char key[32] = {0};
  mbedtls_aes_init(&tables);
  mbedtls_aes_setkey_enc(&tables, key, 256);
  mbedtls_aes_free(&tables);
  if (argc < 2) {
    fatal("name a part: single, half-close, half-close-traffic, altered, multi, refusals or controls");
  }
  log_open();
  const char *part = argv[1];
  if (strcmp(part, "single") == 0) {
    enum tunnel_cipher cipher = cipher_arg(argc, argv);
    single_service_ends(cipher);
    single_client_ends(cipher);
    single_half_closed_failure(cipher, "half-closed, then one bit of the client's record changed", T_FLIP, 0,
                               "Tunnel connection ended: a record failed authentication");
    single_half_closed_failure(cipher, "half-closed, then the client's stream ends without its end record", T_CUT,
                               100, "Tunnel connection was cut short");
    single_service_resets(cipher);
    single_wrong_direction(cipher);
    single_after_client_end(cipher, "bytes after the client's end record", T_AFTER_GO,
                            "Tunnel connection ended: bytes arrived after its end record");
    single_after_client_end(cipher, "a reset after the client's end record", T_RESET_GO, NULL);
  } else if (strcmp(part, "half-close") == 0) {
    enum tunnel_cipher cipher = cipher_arg(argc, argv);
    single_half_close_bound(cipher, true);
    single_half_close_bound(cipher, false);
    single_half_close_partial_frame(cipher);
    single_half_close_after_idle(cipher, true);
    single_half_close_after_idle(cipher, false);
  } else if (strcmp(part, "half-close-traffic") == 0) {
    enum tunnel_cipher cipher = cipher_arg(argc, argv);
    single_half_close_traffic(cipher, true);
    single_half_close_traffic(cipher, false);
  } else if (strcmp(part, "altered") == 0) {
    altered_cases(cipher_arg(argc, argv));
  } else if (strcmp(part, "multi") == 0) {
    enum tunnel_cipher cipher = cipher_arg(argc, argv);
    multi_idle(cipher);
    multi_session(cipher);
    multi_altered_control(cipher);
    multi_control_wrong_direction(cipher);
    multi_control_cut(cipher);
  } else if (strcmp(part, "refusals") == 0) {
    record_refusals(first_supported_cipher());
  } else if (strcmp(part, "controls") == 0) {
    enum control_kind kinds[] = {CTR_TWIN, CTR_ONE_KEY, UNENCRYPTED};
    for (size_t i = 0; i < sizeof(kinds) / sizeof(kinds[0]); i++) {
      control_arm_single(kinds[i]);
      control_arm_multi(kinds[i]);
    }
  } else {
    fatal("unknown part");
  }

  char *logged = log_since(0);
  check(given_count > 0 && no_value_in(logged), "no log line names any of the %d key values handed to the srv",
        given_count);
  free(logged);
  fclose(log_file);
  unlink(log_path);
  printf("%d failures\n", failures);
  return failures == 0 ? 0 : 1;
}
