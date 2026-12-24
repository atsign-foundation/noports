#include <limits.h>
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

static int parse_capturing(const char *const *args, char *out, char *err, size_t len) {
  FILE *files[] = {tmpfile(), tmpfile()};
  char *captured[] = {out, err};
  out[0] = '\0';
  err[0] = '\0';
  if (files[0] == NULL || files[1] == NULL) {
    return -1;
  }
  fflush(stdout);
  pid_t pid = fork();
  if (pid == 0) {
    dup2(fileno(files[0]), STDOUT_FILENO);
    dup2(fileno(files[1]), STDERR_FILENO);
    srv_params_t params;
    int ret = parse_args(args, &params);
    fflush(stdout);
    _exit(ret);
  }
  int status = 0;
  bool exited = pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status);
  for (int i = 0; i < 2; i++) {
    rewind(files[i]);
    captured[i][fread(captured[i], 1, len - 1, files[i])] = '\0';
    fclose(files[i]);
  }
  return exited ? WEXITSTATUS(status) : -1;
}

static int integer_values_refused_test() {
  const refusal_case cases[] = {
      {"error: option `--port` expects an integer value\n", {"-h", "a.b", "--port="}},
      {"error: option `--port` expects an integer value\n", {"-h", "a.b", "--port", ""}},
      {"error: option `-p` expects an integer value\n", {"-h", "a.b", "-p", ""}},
      {"error: option `--local-port` expects an integer value\n", {"-h", "a.b", "-p", "443", "--local-port="}},
      {"error: option `--local-port` expects an integer value\n", {"-h", "a.b", "-p", "443", "--local-port", ""}},
      {"error: option `--local-port` expects an integer value\n", {"-h", "a.b", "-p", "443", "--local-port", "22abc"}},
      {"error: option `--timeout` expects an integer value\n", {"-h", "a.b", "-p", "443", "--timeout="}},
      {"error: option `--timeout` expects an integer value\n", {"-h", "a.b", "-p", "443", "--timeout", ""}},
      {"error: option `--timeout` numerical result out of range\n",
       {"-h", "a.b", "-p", "443", "--timeout", "4294967296"}},
      {"error: option `--timeout` numerical result out of range\n",
       {"-h", "a.b", "-p", "443", "--timeout", "2147483648"}},
      {"error: option `--timeout` numerical result out of range\n",
       {"-h", "a.b", "-p", "443", "--timeout", "-2147483649"}},
      {"error: option `--multi` takes no value\n", {"-h", "a.b", "-p", "443", "--multi=0"}},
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
  const struct {
    const char *timeout;
    int expected;
  } cases[] = {{"0", 0}, {"2147483647", INT_MAX}};
  int ret = 0;

  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    const char *args[] = {"-h", "a.b", "--port=443", "--local-port", "2222", "--timeout", cases[c].timeout, NULL};
    srv_params_t params;
    int status = parse_args(args, &params);
    if (status != 0 || params.port != 443 || params.local_port != 2222 || params.timeout != cases[c].expected) {
      printf("  expected port 443, local port 2222 and timeout %d, got status %d, %d, %d, %d\n", cases[c].expected,
             status, params.port, params.local_port, params.timeout);
      ret = 1;
    }
  }
  return ret;
}

int main() {
  int ret = 0;

  if (integer_values_refused_test()) {
    printf("integer_values_refused_test failed\n");
    ret++;
  }
  if (integer_values_accepted_test()) {
    printf("integer_values_accepted_test failed\n");
    ret++;
  }

  printf("Tests failed: %d\n", ret);
  return ret;
}
