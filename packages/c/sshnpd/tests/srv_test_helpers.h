#ifndef SSHNPD_SRV_TEST_HELPERS_H
#define SSHNPD_SRV_TEST_HELPERS_H

#include "sshnpd/run_srv_process.h"
#include <srv/params.h>
#include <stdlib.h>

// Unsets the variables sshnpd_srv_prepare sets for a session
static void clear_session_environment(void) {
  const char *names[] = {"RV_AES_C2D",
                         "RV_IV_C2D",
                         "RV_AES_D2C",
                         "RV_IV_D2C",
                         "RV_AUTH",
                         "REMOTE_AUTH_ESCR_SESSION_ID",
                         "REMOTE_AUTH_ESCR_AES_KEY",
                         "REMOTE_AUTH_ESCR_PUB_KEY_URI",
                         "REMOTE_AUTH_ESCR_SIGNING_PRIVKEY",
                         "REMOTE_AUTH_ESCR_IS_SIDE_A"};
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
    unsetenv(names[i]);
  }
}

// Parses args as the srv worker does, after the worker flag
static int parse_as_srv(const sshnpd_srv_args *args, srv_params_t *params) {
  const char *argv[SSHNPD_SRV_MAX_ARGS + 1];
  argv[0] = "srv";
  for (int i = 0; i < args->argc; i++) {
    argv[i + 1] = args->argv[i];
  }
  apply_default_values_to_srv_params(params);
  return parse_srv_params(params, args->argc + 1, argv, NULL);
}

#endif
