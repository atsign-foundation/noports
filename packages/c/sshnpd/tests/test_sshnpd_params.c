#include "sshnpd/params.h"
#include "sshnpd/permitopen.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// Declare the tests
int default_values_test();
int parse_params_test();
int atsign_mandatory_test();
int manager_policy_mandatory_test();
int permit_open_parse_test();
int device_lower_test();
int manager_list_test();
int manager_list_trailing_comma_test();
int manager_list_filter_device_atsign_test();
int client_key_check_params_test();
int yes_no_options_accepted_test();
int refusal_points_to_help_test();
int help_prints_usage_test();
int root_domain_accepted_test();
int ignored_option_prints_no_hint_test();
int errors_without_hint_test();
int daemon_logs_to_stderr_before_parsing_test();

int main() {
  int ret = 0;

  if (default_values_test()) {
    printf("Default values test failed\n");
    ret++;
  }
  if (parse_params_test()) {
    printf("Parse params test failed\n");
    ret++;
  }
  if (atsign_mandatory_test()) {
    printf("atSign mandatory test failed\n");
    ret++;
  }
  if (manager_policy_mandatory_test()) {
    printf("manager/policy mandatory test failed\n");
    ret++;
  }
  if (permit_open_parse_test()) {
    printf("permit open parse test failed\n");
    ret++;
  }
  if (device_lower_test()) {
    printf("device_name upper to lower case test failed\n");
    ret++;
  }
  if (manager_list_test()) {
    printf("manager_list_test failed\n");
    ret++;
  }
  if (manager_list_trailing_comma_test()) {
    printf("manager_list_trailing_comma_test failed\n");
    ret++;
  }
  if (manager_list_filter_device_atsign_test()) {
    printf("manager_list_filter_device_atsign_test failed\n");
    ret++;
  }
  if (client_key_check_params_test()) {
    printf("client_key_check_params_test failed\n");
    ret++;
  }
  if (yes_no_options_accepted_test()) {
    printf("yes_no_options_accepted_test failed\n");
    ret++;
  }

  if (refusal_points_to_help_test()) {
    printf("refusal_points_to_help_test failed\n");
    ret++;
  }
  if (help_prints_usage_test()) {
    printf("help_prints_usage_test failed\n");
    ret++;
  }
  if (root_domain_accepted_test()) {
    printf("root_domain_accepted_test failed\n");
    ret++;
  }
  if (ignored_option_prints_no_hint_test()) {
    printf("ignored_option_prints_no_hint_test failed\n");
    ret++;
  }
  if (errors_without_hint_test()) {
    printf("errors_without_hint_test failed\n");
    ret++;
  }
  if (daemon_logs_to_stderr_before_parsing_test()) {
    printf("daemon_logs_to_stderr_before_parsing_test failed\n");
    ret++;
  }

  printf("Tests failed: %d\n", ret);
  return ret;
}

// Define the tests
int default_values_test() {
  int ret = 0;
  sshnpd_params *params = malloc(sizeof(sshnpd_params));
  apply_default_values_to_sshnpd_params(params);

  if (strcmp(params->device, "default") != 0) {
    ret = 1;
  }
  if (params->sshpublickey != 0) {
    ret = 1;
  }
  if (params->hide != 0) {
    ret = 1;
  }
  if (params->verbose != 0) {
    ret = 1;
  }
  if (params->ssh_algorithm != ED25519) {
    ret = 1;
  }
  if (strcmp(params->root_host, "root.atsign.org") != 0 || params->root_port != 64 || params->via_atserver_proxy) {
    ret = 1;
  }
  if (params->local_sshd_port != 22) {
    ret = 1;
  }
  if (params->client_key_check_secs != 10 || params->require_enrollment_signature) {
    ret = 1;
  }

  free(params);
  return ret;
}

int parse_params_test() {
  int ret = 0;

  sshnpd_params *params = malloc(sizeof(sshnpd_params));

  const char *argv[] = {
      "sshnpd",
      "-a",
      "@atsign",
      "-m",
      "@manager",
      "-d",
      "my_device",
      "-s",
      "-h",
      "-v",
      "--ssh-algorithm",
      "ssh-rsa",
      "--root-domain",
      "vip.ve.atsign.zone",
      "--local-sshd-port",
      "6222",
  };

  apply_default_values_to_sshnpd_params(params);
  ret = parse_sshnpd_params(params, 16, argv);

  if (strcmp(params->atsign, "@atsign") != 0) {
    ret = 1;
  }
  if (strcmp(params->manager_list[0], "@manager") != 0) {
    ret = 1;
  }
  if (strcmp(params->device, "my_device") != 0) {
    ret = 1;
  }
  if (params->sshpublickey != 1) {
    ret = 1;
  }
  if (params->hide != 1) {
    ret = 1;
  }
  if (params->verbose != 1) {
    ret = 1;
  }
  if (params->ssh_algorithm != RSA) {
    ret = 1;
  }
  if (strcmp(params->root_host, "vip.ve.atsign.zone") != 0) {
    ret = 1;
  }
  if (params->local_sshd_port != 6222) {
    ret = 1;
  }

  free(params);
  return ret;
}

int atsign_mandatory_test() {
  int ret = 0;

  sshnpd_params *params = malloc(sizeof(sshnpd_params));

  const char *argv[] = {
      "sshnpd",
      "-m",
      "@manager",
      "-d",
      "my_device",
      "-s",
      "-h",
      "-v",
      "--ssh-algorithm",
      "ssh-rsa",
      "--root-domain",
      "vip.ve.atsign.zone",
      "--local-sshd-port",
      "6222",
  };

  apply_default_values_to_sshnpd_params(params);
  ret = parse_sshnpd_params(params, 14, argv);
  // expect this to return non-zero since atsign is missing
  if (ret == 0) {
    ret = 1;
  } else {
    ret = 0;
  }

  free(params);
  return ret;
}

int manager_policy_mandatory_test() {
  int ret = 0;

  sshnpd_params *params = malloc(sizeof(sshnpd_params));

  const char *argv[] = {
      "sshnpd", "-a", "@atsign", "-d", "my_device",
  };

  apply_default_values_to_sshnpd_params(params);
  ret = parse_sshnpd_params(params, 5, argv);
  // expect this to return non-zero since manager & policy are missing
  if (ret == 0) {
    ret = 1;
  } else {
    ret = 0;
  }

  free(params);
  return ret;
}

int manager_list_test() {
  sshnpd_params *params = malloc(sizeof(sshnpd_params));

  char *manager_str = strdup("@foo,@bar,@baz");
  if (manager_str == NULL) {
    free(params);
    return 1;
  }
  const char *argv[] = {
      "sshnpd", "-a", "@atsign", "-m", manager_str, "-d", "my_device",
  };

  apply_default_values_to_sshnpd_params(params);
  int ret = parse_sshnpd_params(params, 7, argv);
  if (ret != 0) {
    free(manager_str);
    free(params);
    return 1;
  }

  if (params->manager_list_len != 3) {
    free(manager_str);
    free(params);
    return 1;
  }
  if (strcmp(params->manager_list[0], "@foo") != 0) {
    free(manager_str);
    free(params);
    return 1;
  }
  if (strcmp(params->manager_list[1], "@bar") != 0) {
    free(manager_str);
    free(params);
    return 1;
  }
  if (strcmp(params->manager_list[2], "@baz") != 0) {
    free(manager_str);
    free(params);
    return 1;
  }

  free(manager_str);
  free(params);
  return 0;
}

int permit_open_parse_test() {
  int ret = 0;
  int failures = 0;

  char **permitopen_hosts = NULL;
  uint16_t *permitopen_ports = NULL;
  size_t permitopen_len;
  ret = parse_permitopen(strdup("*:*"), &permitopen_hosts, &permitopen_ports, &permitopen_len, false);

  if (ret != 0 || permitopen_len != 1 || strcmp(permitopen_hosts[0], "*") != 0 || permitopen_ports[0] != 0) {
    failures++;
    printf("permit_open case 1 failed\n");
  }

  char **permitopen_hosts2 = NULL;
  uint16_t *permitopen_ports2 = NULL;
  size_t permitopen_len2;
  ret = parse_permitopen(strdup("localhost:*"), &permitopen_hosts2, &permitopen_ports2, &permitopen_len2, false);

  if (ret != 0 || permitopen_len2 != 1 || strcmp(permitopen_hosts2[0], "localhost") != 0 || permitopen_ports2[0] != 0) {
    failures++;
    printf("permit_open case 2 failed\n");
  }

  char **permitopen_hosts3 = NULL;
  uint16_t *permitopen_ports3 = NULL;
  size_t permitopen_len3;
  ret = parse_permitopen(strdup("*:22"), &permitopen_hosts3, &permitopen_ports3, &permitopen_len3, false);

  if (ret != 0 || permitopen_len3 != 1 || strcmp(permitopen_hosts3[0], "*") != 0 || permitopen_ports3[0] != 22) {
    failures++;
    printf("permit_open case 3 failed\n");
  }

  char **permitopen_hosts4 = NULL;
  uint16_t *permitopen_ports4 = NULL;
  size_t permitopen_len4;
  ret = parse_permitopen(strdup("localhost:22"), &permitopen_hosts4, &permitopen_ports4, &permitopen_len4, false);

  if (ret != 0 || permitopen_len4 != 1 || strcmp(permitopen_hosts4[0], "localhost") != 0 ||
      permitopen_ports4[0] != 22) {
    failures++;
    printf("permit_open case 4 failed\n");
  }

  char **permitopen_hosts5 = NULL;
  uint16_t *permitopen_ports5 = NULL;
  size_t permitopen_len5;
  ret = parse_permitopen(strdup("localhost:22,foo.bar.com:3389"), &permitopen_hosts5, &permitopen_ports5,
                         &permitopen_len5, false);

  if (ret != 0 || permitopen_len5 != 2 || strcmp(permitopen_hosts5[0], "localhost") != 0 ||
      permitopen_ports5[0] != 22 || strcmp(permitopen_hosts5[1], "foo.bar.com") != 0 || permitopen_ports5[1] != 3389) {
    failures++;
    printf("permit_open case 5 failed\n");
  }

  char **permitopen_hosts6 = NULL;
  uint16_t *permitopen_ports6 = NULL;
  size_t permitopen_len6;
  ret = parse_permitopen(strdup("\"localhost:22,foo.bar.com:3389\""), &permitopen_hosts6, &permitopen_ports6,
                         &permitopen_len6, false);

  if (ret != 0 || permitopen_len6 != 2 || strcmp(permitopen_hosts6[0], "localhost") != 0 ||
      permitopen_ports6[0] != 22 || strcmp(permitopen_hosts6[1], "foo.bar.com") != 0 || permitopen_ports6[1] != 3389) {
    failures++;
    printf("permit_open case 6 failed\n");
  }

  char **permitopen_hosts7 = NULL;
  uint16_t *permitopen_ports7 = NULL;
  size_t permitopen_len7;
  ret = parse_permitopen(strdup("'localhost:22,foo.bar.com:3389'"), &permitopen_hosts7, &permitopen_ports7,
                         &permitopen_len7, false);

  if (ret != 0 || permitopen_len7 != 2 || strcmp(permitopen_hosts7[0], "localhost") != 0 ||
      permitopen_ports7[0] != 22 || strcmp(permitopen_hosts7[1], "foo.bar.com") != 0 || permitopen_ports7[1] != 3389) {
    failures++;
    printf("permit_open case 7 failed\n");
  }

  char **permitopen_hosts8 = NULL;
  uint16_t *permitopen_ports8 = NULL;
  size_t permitopen_len8;
  ret = parse_permitopen(strdup("\"\"localhost:22,foo.bar.com:3389\"\""), &permitopen_hosts8, &permitopen_ports8,
                         &permitopen_len8, false);

  if (ret != 0 || permitopen_len8 != 2 || strcmp(permitopen_hosts8[0], "localhost") != 0 ||
      permitopen_ports8[0] != 22 || strcmp(permitopen_hosts8[1], "foo.bar.com") != 0 || permitopen_ports8[1] != 3389) {
    failures++;
    printf("permit_open case 8 failed\n");
  }

  char **permitopen_hosts9 = NULL;
  uint16_t *permitopen_ports9 = NULL;
  size_t permitopen_len9;
  ret = parse_permitopen(strdup("\"'localhost:22,foo.bar.com:3399'\""), &permitopen_hosts9, &permitopen_ports9,
                         &permitopen_len9, false);

  if (ret != 0 || permitopen_len9 != 2 || strcmp(permitopen_hosts9[0], "localhost") != 0 ||
      permitopen_ports9[0] != 22 || strcmp(permitopen_hosts9[1], "foo.bar.com") != 0 || permitopen_ports9[1] != 3399) {
    failures++;
    printf("permit_open case 9 failed\n");
  }
  return failures;
}

int device_lower_test() {
  int ret = 0;

  sshnpd_params *params = malloc(sizeof(sshnpd_params));

  const char *device_name_literal = "MY_DEVICEA-123Z";
  size_t device_name_literal_len = strlen(device_name_literal);
  char *device_name = malloc(sizeof(char) * (device_name_literal_len + 1));
  if (device_name == NULL) {
    free(params);
    return 1;
  }
  memcpy(device_name, device_name_literal, device_name_literal_len);
  device_name[device_name_literal_len] = 0;

  char *expected_device_name = "my_devicea-123z";
  const char *argv[] = {
      "sshnpd",
      "-a",
      "@atsign",
      "-m",
      "@manager",
      "-d",
      device_name,
      "-s",
      "-h",
      "-v",
      "--ssh-algorithm",
      "ssh-rsa",
      "--root-domain",
      "vip.ve.atsign.zone",
      "--local-sshd-port",
      "6222",
  };

  apply_default_values_to_sshnpd_params(params);
  ret = parse_sshnpd_params(params, 16, argv);
  if (ret != 0) {
    free(device_name);
    free(params);
    return 1;
  }

  size_t expected_device_len = strlen(expected_device_name);
  size_t actual_device_len = strlen(params->device);

  if (expected_device_len != actual_device_len) {
    free(device_name);
    free(params);
    return 1;
  }

  size_t diff = strncmp(params->device, expected_device_name, expected_device_len);
  if (diff != 0) {
    free(device_name);
    free(params);
    return 1;
  }

  free(device_name);
  free(params);
  return 0;
}

// Pins the trailing-comma parse. The counting loop stops at manager_end - 1, so
// a trailing comma is never counted; the body must not decrement sep_count to
// "correct" an over-count that never happened, or the last manager is dropped
// and the daemon authorizes nobody.
int manager_list_trailing_comma_test() {
  struct {
    const char *input;
    size_t expected_len;
    const char *expected[2];
  } cases[] = {
      {"@foo,", 1, {"@foo", NULL}},
      {"@foo,@bar,", 2, {"@foo", "@bar"}},
  };

  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    sshnpd_params *params = malloc(sizeof(sshnpd_params));
    if (params == NULL) {
      return 1;
    }

    char *manager_str = strdup(cases[c].input);
    if (manager_str == NULL) {
      free(params);
      return 1;
    }
    const char *argv[] = {
        "sshnpd", "-a", "@atsign", "-m", manager_str, "-d", "my_device",
    };

    apply_default_values_to_sshnpd_params(params);
    if (parse_sshnpd_params(params, 7, argv) != 0) {
      free(params);
      return 1;
    }

    if (params->manager_list_len != cases[c].expected_len) {
      printf("  input \"%s\": expected len %zu, got %zu\n", cases[c].input, cases[c].expected_len,
             params->manager_list_len);
      free(params);
      return 1;
    }
    for (size_t i = 0; i < cases[c].expected_len; i++) {
      if (strcmp(params->manager_list[i], cases[c].expected[i]) != 0) {
        printf("  input \"%s\": expected [%zu] \"%s\", got \"%s\"\n", cases[c].input, i, cases[c].expected[i],
               params->manager_list[i]);
        free(params);
        return 1;
      }
    }

    free(params);
  }

  return 0;
}

int manager_list_filter_device_atsign_test() {
  struct {
    const char *device_atsign;
    const char *manager_input;
    int expected_ret;
    size_t expected_len;
    const char *expected[2];
  } cases[] = {
      {"@device", "@alice,@device,@bob", 0, 2, {"@alice", "@bob"}},
      {"@device", "@device,@alice", 0, 1, {"@alice", NULL}},
      {"@device", "@alice,@device", 0, 1, {"@alice", NULL}},
      {"@device", "@Device,@alice", 0, 1, {"@alice", NULL}},
      {"@device", "@device", 1, 0, {NULL, NULL}},
      {"@device", "@Device", 1, 0, {NULL, NULL}},
      {"@device", "@device,@Device", 1, 0, {NULL, NULL}},
  };

  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    sshnpd_params *params = malloc(sizeof(sshnpd_params));
    if (params == NULL) {
      return 1;
    }

    char *manager_str = strdup(cases[c].manager_input);
    if (manager_str == NULL) {
      free(params);
      return 1;
    }
    const char *argv[] = {
        "sshnpd", "-a", cases[c].device_atsign, "-m", manager_str, "-d", "my_device",
    };

    apply_default_values_to_sshnpd_params(params);
    int parse_ret = parse_sshnpd_params(params, 7, argv);
    if (cases[c].expected_ret != 0) {
      if (parse_ret == 0) {
        printf("  input \"%s\": expected failure, but parse succeeded\n", cases[c].manager_input);
        free(manager_str);
        free(params);
        return 1;
      }
      free(manager_str);
      free(params);
      continue;
    }

    if (parse_ret != 0) {
      printf("  input \"%s\": expected parse success, but got %d\n", cases[c].manager_input, parse_ret);
      free(manager_str);
      free(params);
      return 1;
    }

    if (params->manager_list_len != cases[c].expected_len) {
      printf("  input \"%s\": expected len %zu, got %zu\n", cases[c].manager_input, cases[c].expected_len,
             params->manager_list_len);
      free(manager_str);
      free(params);
      return 1;
    }
    for (size_t i = 0; i < cases[c].expected_len; i++) {
      if (strcmp(params->manager_list[i], cases[c].expected[i]) != 0) {
        printf("  input \"%s\": expected [%zu] \"%s\", got \"%s\"\n", cases[c].manager_input, i, cases[c].expected[i],
               params->manager_list[i]);
        free(manager_str);
        free(params);
        return 1;
      }
    }

    free(manager_str);
    free(params);
  }

  return 0;
}

// Parses --client-key-check-secs value (when not NULL) and, when require,
// --require-enrollment-signature, returning what parse_sshnpd_params does
static int parse_client_key_check(const char *value, bool require, sshnpd_params *params) {
  const char *argv[8] = {"sshnpd", "-a", "@atsign", "-m", "@manager"};
  int argc = 5;
  if (value != NULL) {
    argv[argc++] = "--client-key-check-secs";
    argv[argc++] = value;
  }
  if (require) {
    argv[argc++] = "--require-enrollment-signature";
  }
  apply_default_values_to_sshnpd_params(params);
  return parse_sshnpd_params(params, argc, argv);
}

int client_key_check_params_test() {
  int ret = 0;
  sshnpd_params params;

  if (parse_client_key_check("30", true, &params) != 0 || params.client_key_check_secs != 30 ||
      !params.require_enrollment_signature) {
    printf("--client-key-check-secs 30 --require-enrollment-signature was not read\n");
    ret = 1;
  }
  if (parse_client_key_check("0", false, &params) != 0 || params.client_key_check_secs != 0 ||
      params.require_enrollment_signature) {
    printf("--client-key-check-secs 0 was not accepted\n");
    ret = 1;
  }
  if (parse_client_key_check("-1", false, &params) == 0) {
    printf("--client-key-check-secs -1 was accepted\n");
    ret = 1;
  }
  if (parse_client_key_check("86401", false, &params) == 0) {
    printf("--client-key-check-secs 86401 was accepted\n");
    ret = 1;
  }
  return ret;
}

#define HELP_POINTER "Run sshnpd --help for usage.\n"
#define USAGE_TEXT "show this help message and exit"
#define CASE_ARGS 8
#define A10 "aaaaaaaaaa"
#define A50 A10 A10 A10 A10 A10
#define HOST_OF_253 A50 A50 A50 A50 A50 "aaa"

typedef struct {
  const char *error;
  const char *args[CASE_ARGS];
} refusal_case;

static void read_captured(FILE *file, char *buf, size_t len) {
  if (file == NULL) {
    return;
  }
  rewind(file);
  buf[fread(buf, 1, len - 1, file)] = '\0';
  fclose(file);
}

static int parse_args(const char *const *args) {
  // NOTE: the parser writes into its arguments, so they can't be literals
  const char *argv[CASE_ARGS + 1] = {"sshnpd"};
  int argc = 1;
  for (size_t i = 0; i < CASE_ARGS && args[i] != NULL; i++) {
    argv[argc++] = strdup(args[i]);
  }
  sshnpd_params params;
  memset(&params, 0xff, sizeof(params));
  apply_default_values_to_sshnpd_params(&params);
  return parse_sshnpd_params(&params, argc, argv);
}

static int run_capturing(int (*run)(const char *const *), const char *const *args, char *out, char *err, size_t len) {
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
    int ret = run(args);
    fflush(stdout);
    _exit(ret);
  }
  int status = 0;
  bool exited = pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status);
  read_captured(out_file, out, len);
  read_captured(err_file, err, len);
  return exited ? WEXITSTATUS(status) : -1;
}

static int expect_refusals(int (*run)(const char *const *), const refusal_case *cases, size_t count) {
  int ret = 0;

  for (size_t c = 0; c < count; c++) {
    char out[4096];
    char err[4096];
    char expected[256];
    snprintf(expected, sizeof(expected), "%s%s", cases[c].error, HELP_POINTER);
    int status = run_capturing(run, cases[c].args, out, err, sizeof(out));
    if (status != 1 || strstr(err, expected) == NULL || strstr(err, USAGE_TEXT) != NULL || out[0] != '\0') {
      printf("  expected status 1, \"%s\" on stderr without the usage text and an empty stdout, got status %d, "
             "stdout:\n%s\nstderr:\n%s\n",
             expected, status, out, err);
      ret = 1;
    }
  }
  return ret;
}

int refusal_points_to_help_test() {
  const refusal_case cases[] = {
      {"error: unknown option `--no-such-thing`\n", {"-a", "@a", "--no-such-thing"}},
      {"error: option `-a` requires a value\n", {"-m", "@m", "-a"}},
      {"error: option `--local-sshd-port` expects an integer value\n", {"--local-sshd-port", "abc"}},
      {"error: option `--local-sshd-port` expects an integer value\n",
       {"-a", "@a", "-m", "@m", "--local-sshd-port", "22abc"}},
      {"error: option `--local-sshd-port` expects an integer value\n", {"-a", "@a", "-m", "@m", "--local-sshd-port="}},
      {"error: option `--local-sshd-port` expects an integer value\n",
       {"-a", "@a", "-m", "@m", "--local-sshd-port", ""}},
      {"error: option `--policy-cache-size` expects an integer value\n",
       {"-a", "@a", "-m", "@m", "--policy-cache-size="}},
      {"error: option `--policy-cache-size` expects an integer value\n",
       {"-a", "@a", "-m", "@m", "--policy-cache-size", ""}},
      {"error: option `--client-key-check-secs` expects an integer value\n",
       {"-a", "@a", "-m", "@m", "--client-key-check-secs="}},
      {"error: option `--client-key-check-secs` expects an integer value\n",
       {"-a", "@a", "-m", "@m", "--client-key-check-secs", ""}},
      {"error: option `--client-key-check-secs` numerical result out of range\n",
       {"-a", "@a", "-m", "@m", "--client-key-check-secs", "4294967296"}},
      {"error: option `--client-key-check-secs` numerical result out of range\n",
       {"-a", "@a", "-m", "@m", "--client-key-check-secs", "2147483648"}},
      {"error: option `--client-key-check-secs` numerical result out of range\n",
       {"-a", "@a", "-m", "@m", "--client-key-check-secs", "-2147483649"}},
      {"client-key-check-secs must be 0-86400\n", {"-a", "@a", "-m", "@m", "--client-key-check-secs", "2147483647"}},
      {"local-sshd-port must be 1-65535\n", {"-a", "@a", "-m", "@m", "--local-sshd-port", "0"}},
      {"policy-cache-size must be 0-64\n", {"-a", "@a", "-m", "@m", "--policy-cache-size", "65"}},
      {"client-key-check-secs must be 0-86400\n", {"-a", "@a", "-m", "@m", "--client-key-check-secs", "-1"}},
      {"error: option `--hide` takes no value\n",
       {"-a", "@a", "-m", "@m", "--hide=0", "--client-key-check-secs", "30"}},
      {"error: option `--sshpublickey` takes no value\n", {"-a", "@a", "-m", "@m", "--sshpublickey=false"}},
      {"error: option `--hide` takes no value\n", {"-a", "@a", "-m", "@m", "--hide=", "--policy-cache-size", "8"}},
      {"error: option `--hide` takes no value\n", {"-a", "@a", "-m", "@m", "--no-hide=0"}},
      {"No host given in --root-domain\n", {"-a", "@a", "-m", "@m", "--root-domain", ""}},
      {"No host given in --root-domain\n", {"-a", "@a", "-m", "@m", "--root-domain", ":64"}},
      {"No host given in --root-domain\n", {"-a", "@a", "-m", "@m", "--root-domain", "proxy:"}},
      {"No host given in --root-domain\n", {"-a", "@a", "-m", "@m", "--root-domain", "proxy::443"}},
      {"Root domain port is not a valid number: abc\n", {"-a", "@a", "-m", "@m", "--root-domain", "a.b:abc"}},
      {"Root domain host name is too long (it is > 253)\n",
       {"-a", "@a", "-m", "@m", "--root-domain", HOST_OF_253 "a"}},
      {"Root domain host name is too long (it is > 253)\n",
       {"-a", "@a", "-m", "@m", "--root-domain", HOST_OF_253 "a:64"}},
      {"Root domain host name is too long (it is > 253)\n",
       {"-a", "@a", "-m", "@m", "--root-domain", "proxy:" HOST_OF_253 "a"}},
      {"Root domain host name is too long (it is > 253)\n",
       {"-a", "@a", "-m", "@m", "--root-domain", "proxy:" HOST_OF_253 "a:443"}},
      {"Option atsign is mandatory\n", {"-m", "@m"}},
      {"Invalid Argument(s): One of --manager or --policy-manager must be provided\n", {"-a", "@a"}},
      {"malforms the authorized_keys file.\n", {"-a", "@a", "-m", "@m", "-S", "a\nb"}},
      {"Failed to parse permit-open string\n", {"-a", "@a", "-m", "@m", "--permit-open", "nocolon"}},
      {"Argument error, received x for port, must be a number 1-65535 or '*'\nFailed to parse permit-open string\n",
       {"-a", "@a", "-m", "@m", "--permit-open", "a:x"}},
      {"Argument error, received *x for port, must be a number 1-65535 or '*'\nFailed to parse permit-open string\n",
       {"-a", "@a", "-m", "@m", "--permit-open", "a:*x"}},
      {"is not an allowed value for option \"ssh-algorithm\"\n", {"-a", "@a", "-m", "@m", "--ssh-algorithm", "dsa"}},
      {"\"alice\" is not a valid atSign\n", {"-a", "alice", "-m", "@m"}},
      {"Expected a list of atSigns: \"n\"\n", {"-a", "@a", "-m", "@m,n,@o"}},
      {"Invalid manager atSign: \"@m@n\"\n", {"-a", "@a", "-m", "@m@n"}},
      {"Invalid policy-manager atSign: \"@p@q\"\n", {"-a", "@a", "-p", "@p@q"}},
  };
  return expect_refusals(parse_args, cases, sizeof(cases) / sizeof(cases[0]));
}

int yes_no_options_accepted_test() {
  const struct {
    const char *flags[2];
    bool hide, verbose, sshpublickey;
  } cases[] = {
      {{"--hide"}, true, false, false},
      {{"--hide", "--no-hide"}, false, false, false},
      {{"-hvs"}, true, true, true},
  };
  int ret = 0;

  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    const char *argv[] = {"sshnpd", "-a", "@a", "-p", "@p", cases[c].flags[0], cases[c].flags[1]};
    sshnpd_params params;
    memset(&params, 0xff, sizeof(params));
    apply_default_values_to_sshnpd_params(&params);
    int status = parse_sshnpd_params(&params, cases[c].flags[1] != NULL ? 7 : 6, argv);
    if (status != 0 || params.hide != cases[c].hide || params.verbose != cases[c].verbose ||
        params.sshpublickey != cases[c].sshpublickey) {
      printf("  %s: got status %d, hide %d, verbose %d, sshpublickey %d\n", cases[c].flags[0], status, params.hide,
             params.verbose, params.sshpublickey);
      ret = 1;
    }
  }
  return ret;
}

int help_prints_usage_test() {
  const char *args[] = {"--help", NULL};
  char out[8192];
  char err[8192];
  int status = run_capturing(parse_args, args, out, err, sizeof(out));
  if (status != 0 || strstr(out, USAGE_TEXT) == NULL || strstr(out, HELP_POINTER) != NULL ||
      strstr(err, HELP_POINTER) != NULL) {
    printf("  --help: expected status 0 and the usage text, got status %d and:\n%s\n", status, out);
    return 1;
  }
  return 0;
}

int root_domain_accepted_test() {
  struct {
    const char *given;
    const char *host;
    int port;
    bool port_defaulted;
    bool via_proxy;
  } cases[] = {
      {NULL, "root.atsign.org", 64, true, false},
      {"a.b", "a.b", 64, true, false},
      {"a.b:64", "a.b", 64, false, false},
      {"a.b:65535", "a.b", 65535, false, false},
      {"proxy:a.b", "a.b", 64, true, true},
      {"proxy:a.b:443", "a.b", 443, false, true},
      {HOST_OF_253, HOST_OF_253, 64, true, false},
      {HOST_OF_253 ":64", HOST_OF_253, 64, false, false},
      {"proxy:" HOST_OF_253, HOST_OF_253, 64, true, true},
      {"proxy:" HOST_OF_253 ":443", HOST_OF_253, 443, false, true},
  };
  int ret = 0;

  for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
    const char *argv[] = {"sshnpd", "-a", "@a", "-p", "@p", "--root-domain", cases[i].given};
    sshnpd_params params;
    memset(&params, 0xff, sizeof(params));
    apply_default_values_to_sshnpd_params(&params);
    const char *given = cases[i].given != NULL ? cases[i].given : "(not given)";
    if (parse_sshnpd_params(&params, cases[i].given != NULL ? 7 : 5, argv) != 0) {
      printf("  --root-domain %s was refused\n", given);
      ret = 1;
    } else if (strcmp(params.root_host, cases[i].host) != 0 || params.root_port != cases[i].port ||
               params.root_port_defaulted != cases[i].port_defaulted ||
               params.via_atserver_proxy != cases[i].via_proxy) {
      printf("  --root-domain %s: got host \"%s\", port %d, port defaulted %d, via proxy %d\n", given,
             params.root_host, params.root_port, params.root_port_defaulted, params.via_atserver_proxy);
      ret = 1;
    }
  }
  return ret;
}

static int parse_ignoring_unknown_options(const char *const *args) {
  (void)args;
  struct argparse_option options[] = {OPT_END()};
  struct argparse argparse;
  argparse_init(&argparse, options, NULL, ARGPARSE_IGNORE_UNKNOWN_ARGS);
  argparse.error_hint = HELP_POINTER;
  const char *argv[] = {"sshnpd", "--no-such-thing", NULL};
  argparse_parse(&argparse, 2, argv);
  return 0;
}

int ignored_option_prints_no_hint_test() {
  char out[4096];
  char err[4096];
  int status = run_capturing(parse_ignoring_unknown_options, NULL, out, err, sizeof(out));
  if (status != 0 || strcmp(err, "error: unknown option `--no-such-thing`\n") != 0 || out[0] != '\0') {
    printf("  an ignored option: expected its error alone, got status %d, stdout:\n%s\nstderr:\n%s\n", status, out,
           err);
    return 1;
  }
  return 0;
}

static int parse_without_hint(const char *const *args) {
  int count = 0;
  int bits = 0;
  struct argparse_option options[] = {OPT_HELP(), OPT_INTEGER(0, "count", &count, "a count", NULL, 0, 0),
                                      OPT_BIT(0, "bit", &bits, "a bit", NULL, 1, 0), OPT_END()};
  struct argparse argparse;
  argparse_init(&argparse, options, NULL, 0);
  const char *argv[] = {"srv", args[0], args[1], NULL};
  argparse_parse(&argparse, args[1] != NULL ? 3 : 2, argv);
  return 0;
}

int errors_without_hint_test() {
  struct {
    const char *args[2];
    const char *error;
    bool usage;
  } cases[] = {
      {{"--no-such-thing"}, "error: unknown option `--no-such-thing`\n", true},
      {{"--count"}, "error: option `--count` requires a value\n", false},
      {{"--count", "abc"}, "error: option `--count` expects an integer value\n", false},
      {{"--bit=0"}, "error: option `--bit` takes no value\n", false},
  };
  int ret = 0;

  for (size_t c = 0; c < sizeof(cases) / sizeof(cases[0]); c++) {
    char out[4096];
    char err[4096];
    int status = run_capturing(parse_without_hint, cases[c].args, out, err, sizeof(out));
    bool printed_as_expected = cases[c].usage ? strstr(out, USAGE_TEXT) != NULL : out[0] == '\0';
    if (status != 1 || strcmp(err, cases[c].error) != 0 || !printed_as_expected) {
      printf("  expected status 1 and \"%s\" alone on stderr, usage text %d, got status %d, stdout:\n%s\nstderr:\n%s\n",
             cases[c].error, cases[c].usage, status, out, err);
      ret = 1;
    }
  }
  return ret;
}

// NOTE: every daemon run here must name a keys file and a root domain that can't be real ones
static int run_daemon(const char *const *args) {
  const char *argv[CASE_ARGS + 6] = {"sshnpd", "-k", "/dev/null", "--root-domain", "127.0.0.1:1"};
  for (size_t i = 0; i < CASE_ARGS && args[i] != NULL; i++) {
    argv[5 + i] = args[i];
  }
  execv(SSHNPD_BINARY, (char *const *)argv);
  return 2;
}

int daemon_logs_to_stderr_before_parsing_test() {
  const refusal_case cases[] = {
      {"Device atSign \"@a\" included in --manager list; filtering out\n"
       "Manager list is empty after filtering out device atSign\n",
       {"-a", "@a", "-m", "@a"}},
      {"sshnpd sets the from= option itself.\nInvalid Argument(s): policy-cache-size must be 0-64\n",
       {"-a", "@a", "-m", "@m", "-S", "from=x", "--policy-cache-size", "65"}},
  };
  return expect_refusals(run_daemon, cases, sizeof(cases) / sizeof(cases[0]));
}
