#include <srv/params.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define CASE_ARGS 8

typedef struct {
  const char *error;
  const char *args[CASE_ARGS];
} refusal_case;

static int parse_args(const char *const *args, srv_params_t *params) {
  const char *argv[CASE_ARGS + 2] = {"srv"};
  int argc = 1;
  for (size_t i = 0; i < CASE_ARGS && args[i] != NULL; i++) {
    argv[argc++] = args[i];
  }
  apply_default_values_to_srv_params(params);
  return parse_srv_params(params, argc, argv, NULL);
}

static void read_captured(FILE *file, char *buf, size_t len) {
  if (file == NULL) {
    return;
  }
  rewind(file);
  buf[fread(buf, 1, len - 1, file)] = '\0';
  fclose(file);
}

// Parses in a child, since the parser exits on a refusal; returns its status
static int parse_capturing(const char *const *args, char *out, char *err, size_t len) {
  out[0] = '\0';
  err[0] = '\0';
  FILE *out_file = tmpfile();
  FILE *err_file = tmpfile();
  pid_t pid = -1;
  if (out_file != NULL && err_file != NULL) {
    fflush(stdout);
    pid = fork();
  }
  if (pid == 0) {
    if (dup2(fileno(out_file), STDOUT_FILENO) < 0 || dup2(fileno(err_file), STDERR_FILENO) < 0) {
      _exit(2);
    }
    srv_params_t params;
    int ret = parse_args(args, &params);
    fflush(stdout);
    _exit(ret);
  }
  int status = 0;
  bool exited = pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status);
  read_captured(out_file, out, len);
  read_captured(err_file, err, len);
  return exited ? WEXITSTATUS(status) : -1;
}

static int empty_integer_refused_test() {
  const refusal_case cases[] = {
      {"error: option `--port` expects an integer value\n", {"-h", "a.b", "--port="}},
      {"error: option `--port` expects an integer value\n", {"-h", "a.b", "--port", ""}},
      {"error: option `-p` expects an integer value\n", {"-h", "a.b", "-p", ""}},
      {"error: option `--local-port` expects an integer value\n", {"-h", "a.b", "-p", "443", "--local-port="}},
      {"error: option `--local-port` expects an integer value\n", {"-h", "a.b", "-p", "443", "--local-port", ""}},
      {"error: option `--timeout` expects an integer value\n", {"-h", "a.b", "-p", "443", "--timeout="}},
      {"error: option `--timeout` expects an integer value\n", {"-h", "a.b", "-p", "443", "--timeout", ""}},
  };
  int ret = 0;

  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    char out[4096];
    char err[4096];
    int status = parse_capturing(cases[c].args, out, err, sizeof(out));
    if (status != 1 || strcmp(err, cases[c].error) != 0 || out[0] != '\0') {
      printf("  expected status 1, \"%s\" alone on stderr and an empty stdout, got status %d, "
             "stdout:\n%s\nstderr:\n%s\n",
             cases[c].error, status, out, err);
      ret = 1;
    }
  }
  return ret;
}

static int integer_values_accepted_test() {
  const char *args[] = {"-h", "a.b", "--port=443", "--local-port", "22", "--timeout", "0", NULL};
  srv_params_t params;
  int status = parse_args(args, &params);
  if (status != 0 || params.port != 443 || params.local_port != 22 || params.timeout != 0) {
    printf("  expected port 443, local port 22 and timeout 0, got status %d, %d, %d, %d\n", status, params.port,
           params.local_port, params.timeout);
    return 1;
  }
  return 0;
}

int main() {
  int ret = 0;

  if (empty_integer_refused_test()) {
    printf("empty_integer_refused_test failed\n");
    ret++;
  }
  if (integer_values_accepted_test()) {
    printf("integer_values_accepted_test failed\n");
    ret++;
  }

  printf("Tests failed: %d\n", ret);
  return ret;
}
