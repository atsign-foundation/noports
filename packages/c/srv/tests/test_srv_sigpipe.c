// The srv executable, writing to a local socket whose peer has closed, ends
// that connection and exits; it is not killed by SIGPIPE.
//
// The test is the relay and the client: it closes the service socket, waits
// for the srv's end record and the end of its stream, then sends records the
// srv must write to the closed service socket.
#include <srv/tunnel_records.h>

#include <arpa/inet.h>
#include <atchops/base64.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define WAIT_MS 3000

static int listener(uint16_t *port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  socklen_t len = sizeof(addr);
  if (fd < 0 || bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 4) != 0 ||
      getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
    return -1;
  }
  *port = ntohs(addr.sin_port);
  return fd;
}

static int accept_within(int fd) {
  struct pollfd p = {.fd = fd, .events = POLLIN};
  if (poll(&p, 1, WAIT_MS) <= 0) {
    return -1;
  }
  int conn = accept(fd, NULL, NULL);
  struct timeval tv = {.tv_sec = WAIT_MS / 1000, .tv_usec = 0};
  setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  return conn;
}

static void encode(const unsigned char *bytes, size_t len, char *out, size_t out_size) {
  size_t out_len = 0;
  atchops_base64_encode(bytes, len, out, out_size, &out_len);
  out[out_len] = '\0';
}

// Waits up to ms for pid to exit; returns its status, or -1 if it has not
static int wait_within(pid_t pid, int ms) {
  for (int waited = 0; waited <= ms; waited += 10) {
    int status = 0;
    if (waitpid(pid, &status, WNOHANG) == pid) {
      return status;
    }
    struct timespec step = {.tv_sec = 0, .tv_nsec = 10 * 1000000L};
    nanosleep(&step, NULL);
  }
  return -1;
}

int main(void) {
  signal(SIGPIPE, SIG_IGN);
  if (!tunnel_cipher_is_supported(TUNNEL_CIPHER_AES256GCM)) {
    printf("aes256gcm is not supported by this build: skipped\n");
    return 77;
  }
  unsigned char secret_c2d[32], iv_c2d[12], secret_d2c[32], iv_d2c[12];
  for (int i = 0; i < 32; i++) {
    secret_c2d[i] = (unsigned char)i;
    secret_d2c[i] = (unsigned char)(i + 100);
  }
  for (int i = 0; i < 12; i++) {
    iv_c2d[i] = (unsigned char)(i + 50);
    iv_d2c[i] = (unsigned char)(i + 150);
  }
  char b64[4][64];
  encode(secret_c2d, 32, b64[0], sizeof(b64[0]));
  encode(iv_c2d, 12, b64[1], sizeof(b64[1]));
  encode(secret_d2c, 32, b64[2], sizeof(b64[2]));
  encode(iv_d2c, 12, b64[3], sizeof(b64[3]));

  uint16_t service_port = 0, relay_port = 0;
  int service_listener = listener(&service_port);
  int relay_listener = listener(&relay_port);
  if (service_listener < 0 || relay_listener < 0) {
    printf("FAIL: listeners\n");
    return 1;
  }

  pid_t pid = fork();
  if (pid == 0) {
    char port[8], local_port[8], env[4][96], home[256];
    snprintf(port, sizeof(port), "%u", relay_port);
    snprintf(local_port, sizeof(local_port), "%u", service_port);
    snprintf(env[0], sizeof(env[0]), "RV_AES_C2D=%s", b64[0]);
    snprintf(env[1], sizeof(env[1]), "RV_IV_C2D=%s", b64[1]);
    snprintf(env[2], sizeof(env[2]), "RV_AES_D2C=%s", b64[2]);
    snprintf(env[3], sizeof(env[3]), "RV_IV_D2C=%s", b64[3]);
    snprintf(home, sizeof(home), "HOME=%s", getenv("HOME") != NULL ? getenv("HOME") : "/tmp");
    char *const argv[] = {SRV_BINARY, "-h", "127.0.0.1", "-p", port, "--local-host", "127.0.0.1", "--local-port",
                          local_port, "--rv-e2ee", "--rv-cipher", "aes256gcm", NULL};
    char *const envp[] = {env[0], env[1], env[2], env[3], home, NULL};
    // NOTE: the child starts with SIGPIPE at its default action, as a srv
    // started from a shell does, so it inherits no ignored disposition
    signal(SIGPIPE, SIG_DFL);
    execve(SRV_BINARY, argv, envp);
    _exit(127);
  }

  int service = accept_within(service_listener);
  int relay = accept_within(relay_listener);
  if (service < 0 || relay < 0) {
    printf("FAIL: the srv did not connect\n");
    kill(pid, SIGKILL);
    return 1;
  }

  // The service ends: the srv sends its end record, then ends its stream
  close(service);
  unsigned char frame[TUNNEL_RECORD_MAX_FRAME];
  struct tunnel_record_opener opener;
  tunnel_record_opener_init(&opener, TUNNEL_CIPHER_AES256GCM, secret_d2c, iv_d2c, frame, sizeof(frame));
  unsigned char in[256];
  ssize_t n;
  while ((n = recv(relay, in, sizeof(in), 0)) > 0) {
    size_t used = 0;
    while (used < (size_t)n) {
      size_t consumed = 0;
      const unsigned char *plaintext = NULL;
      size_t plaintext_len = 0;
      int opened = tunnel_record_open(&opener, in + used, (size_t)n - used, &consumed, &plaintext, &plaintext_len);
      used += consumed;
      if (opened != TUNNEL_RECORD_OK) {
        break;
      }
    }
  }
  bool half_closed = n == 0 && tunnel_record_opener_ended(&opener);
  printf("%s: the srv sent its end record, then ended its stream, and reads on\n", half_closed ? "ok" : "FAIL");

  // The client goes on sending: the srv writes each record's bytes to the
  // closed service socket
  struct tunnel_record_sealer sealer;
  tunnel_record_sealer_init(&sealer, TUNNEL_CIPHER_AES256GCM, secret_c2d, iv_c2d);
  int status = -1;
  for (int i = 0; i < 50 && status == -1; i++) {
    unsigned char out[64];
    int len = tunnel_record_seal(&sealer, (const unsigned char *)"after the service closed", 24, out, sizeof(out));
    if (len < 0 || send(relay, out, (size_t)len, 0) != len) {
      break;
    }
    status = wait_within(pid, 20);
  }
  if (status == -1) {
    status = wait_within(pid, WAIT_MS);
  }
  if (status == -1) {
    kill(pid, SIGKILL);
    waitpid(pid, &status, 0);
    printf("FAIL: the srv did not exit\n");
    return 1;
  }
  bool killed_by_sigpipe = WIFSIGNALED(status) && WTERMSIG(status) == SIGPIPE;
  printf("%s: the srv %s (status %d: %s %d)\n", killed_by_sigpipe ? "FAIL" : "ok",
         killed_by_sigpipe ? "was killed by SIGPIPE" : "was not killed by SIGPIPE", status,
         WIFSIGNALED(status) ? "signal" : "exit code", WIFSIGNALED(status) ? WTERMSIG(status) : WEXITSTATUS(status));
  bool exited = WIFEXITED(status);
  printf("%s: the srv exited by itself\n", exited ? "ok" : "FAIL");
  close(relay);
  close(service_listener);
  close(relay_listener);
  tunnel_record_sealer_free(&sealer);
  tunnel_record_opener_free(&opener);
  return half_closed && !killed_by_sigpipe && exited ? 0 : 1;
}
