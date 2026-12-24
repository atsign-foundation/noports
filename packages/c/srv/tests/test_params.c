#include <srv/params.h>
#include <stdio.h>

int main() {
  // NOTE: a refused value exits inside the parser, so the test is named before it parses
  printf("integer_values_accepted_test\n");
  const char *argv[] = {"srv", "-h", "a.b", "--port=443", "--local-port", "2222", "--timeout", "60"};
  srv_params_t params;
  apply_default_values_to_srv_params(&params);
  int status = parse_srv_params(&params, 8, argv, NULL);
  if (status != 0 || params.port != 443 || params.local_port != 2222 || params.timeout != 60) {
    printf("  expected port 443, local port 2222 and timeout 60, got status %d, %d, %d, %d\n", status, params.port,
           params.local_port, params.timeout);
    return 1;
  }
  return 0;
}
