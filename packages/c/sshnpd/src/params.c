#include <atlogger/atlogger.h>
#include <ctype.h>
#include <errno.h>
#include <sshnpd/authorization.h>
#include <sshnpd/file_utils.h>
#include <sshnpd/params.h>
#include <sshnpd/permitopen.h>
#include <sshnpd/policy_limits.h>
#include <sshnpd/sshnpd.h>
#include <sshnpd/version.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define LOGGER_TAG "sshnpd - params"
#define default_permitopen "localhost:22,localhost:3389"
#define help_hint "Run sshnpd --help for usage."
#define default_client_key_check_secs 10
#define max_client_key_check_secs 86400
#define sshpublickey_permissions_newline_msg                                                                           \
  "Detected newline characters in the ssh public key permissions which malforms the authorized_keys file."
#define sshpublickey_permissions_from_left_out_msg                                                                     \
  "Leaving the from= option out of the ssh public key permissions: sshnpd sets the from= option itself."

typedef struct {
  sshnpd_params *params;
  bool failed;
} sshpublickey_permissions_appender;

// Appends each comma-separated part of an --sshpublickey-permissions value,
// trimmed, to params->sshpublickey_permissions, joining the parts of every
// value given with commas
static int append_sshpublickey_permissions(struct argparse *self, const struct argparse_option *option) {
  (void)self;
  sshpublickey_permissions_appender *appender = (sshpublickey_permissions_appender *)option->data;
  sshnpd_params *params = appender->params;
  const char *part = *(const char **)option->value;
  while (part != NULL && !appender->failed) {
    const char *comma = strchr(part, ',');
    const char *end = comma != NULL ? comma : part + strlen(part);
    const char *start = part;
    while (start < end && isspace((unsigned char)*start)) {
      start++;
    }
    while (end > start && isspace((unsigned char)end[-1])) {
      end--;
    }
    size_t old_len = params->sshpublickey_permissions == NULL ? 0 : strlen(params->sshpublickey_permissions);
    size_t separator = params->sshpublickey_permissions == NULL ? 0 : 1;
    char *joined = realloc(params->sshpublickey_permissions, old_len + separator + (size_t)(end - start) + 1);
    if (joined == NULL) {
      appender->failed = true;
      break;
    }
    if (separator) {
      joined[old_len] = ',';
    }
    memcpy(joined + old_len + separator, start, (size_t)(end - start));
    joined[old_len + separator + (size_t)(end - start)] = '\0';
    params->sshpublickey_permissions = joined;
    part = comma != NULL ? comma + 1 : NULL;
  }
  return 0;
}

const char *const sshnpd_reserved_device_names[] = {
    "policy", "__rpcs", "logging", "relays", "session_mutexes", "profiles", "cached_pks", "policy_v2", "heartbeat",
};
const size_t sshnpd_reserved_device_names_len =
    sizeof(sshnpd_reserved_device_names) / sizeof(sshnpd_reserved_device_names[0]);

bool sshnpd_device_uses_shared_names(const char *device) {
  if (strchr(device, '.') != NULL || strncmp(device, "__", 2) == 0) {
    return true;
  }
  for (size_t i = 0; i < sshnpd_reserved_device_names_len; i++) {
    if (strcasecmp(device, sshnpd_reserved_device_names[i]) == 0) {
      return true;
    }
  }
  return false;
}

void apply_default_values_to_sshnpd_params(sshnpd_params *params) {
  params->key_file = NULL;
  params->atsign = NULL;
  params->manager_list = NULL;
  params->manager_list_len = 0;
  params->normalized_manager_buf = NULL;
  params->policy = NULL;
  params->policy_cache_size = POLICY_CACHE_DEFAULT_SIZE;
  params->permitopen_hosts = NULL;
  params->permitopen_ports = NULL;
  params->permitopen_str = NULL;
  params->device = "default";
  params->sshpublickey = 0;
  params->sshpublickey_permissions = NULL;
  params->hide = 0;
  params->verbose = 0;
  params->ssh_algorithm = ED25519;
  snprintf(params->root_host, sizeof(params->root_host), "%s", DEFAULT_ROOT_HOST);
  params->root_port = DEFAULT_ROOT_PORT;
  params->root_port_defaulted = true;
  params->via_atserver_proxy = false;
  params->local_sshd_port = 22;
  params->storage_path = NULL;
  params->client_key_check_secs = default_client_key_check_secs;
  params->require_enrollment_signature = false;
}

static int refuse(void) {
  fprintf(stderr, help_hint "\n");
  return 1;
}

static int split_root_domain(sshnpd_params *params, const char *root_domain) {
  params->via_atserver_proxy = strncmp(root_domain, "proxy:", strlen("proxy:")) == 0;
  if (params->via_atserver_proxy) {
    root_domain += strlen("proxy:");
  }
  const char *colon_pos = strchr(root_domain, ':');
  size_t host_len = colon_pos != NULL ? (size_t)(colon_pos - root_domain) : strlen(root_domain);
  if (host_len == 0) {
    fprintf(stderr, "No host given in --root-domain\n");
    return 1;
  }
  if (host_len > SSHNPD_HOST_NAME_MAX_LENGTH) {
    fprintf(stderr, "Root domain host name is too long (it is > %d)\n", SSHNPD_HOST_NAME_MAX_LENGTH);
    return 1;
  }
  snprintf(params->root_host, sizeof(params->root_host), "%.*s", (int)host_len, root_domain);
  if (colon_pos == NULL) {
    return 0;
  }
  const char *port_str = colon_pos + 1;
  char *port_end = NULL;
  long port = strtol(port_str, &port_end, 10);
  if (port_end == port_str || *port_end != '\0' || port < 1 || port > UINT16_MAX) {
    fprintf(stderr, "Root domain port is not a valid number: %s\n", port_str);
    return 1;
  }
  params->root_port = (uint16_t)port;
  params->root_port_defaulted = false;
  return 0;
}

int parse_sshnpd_params(sshnpd_params *params, int argc, const char **argv) {
  char *ssh_algorithm_input = "";
  char *manager = NULL;
  char *permitopen = NULL;
  char *ephemeral_permissions = NULL;
  const char *root_domain = NULL;
  // OPT_INTEGER writes a full int through the pointer, so it must not point at
  // the uint16_t params->local_sshd_port directly
  int local_sshd_port = params->local_sshd_port;
  int policy_cache_size = (int)params->policy_cache_size;
  const char *sshpublickey_permissions = NULL;
  sshpublickey_permissions_appender appender = {.params = params, .failed = false};

// pragma GCC works for both gcc and clang
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wmissing-field-initializers"
  ArgparseOption options[] = {
      OPT_HELP(),
      OPT_STRING('k', "key-file", &params->key_file, "Path to the key file"),
      OPT_STRING('a', "atsign", &params->atsign, "Atsign to use (mandatory)"),
      OPT_STRING('m', "manager", &manager,
                 "atSign or list of atSigns (comma separated) that this device will accept requests from. At least one "
                 "of --manager and --policy-manager must be supplied."),
      OPT_STRING('p', "policy-manager", &params->policy,
                 "The atSign which this device will use to decide whether or not to accept requests from some client "
                 "atSign. At least one of --manager and --policy-manager must be supplied."),
      OPT_STRING('d', "device", &params->device, "Device to use"),
      OPT_BOOLEAN('s', "sshpublickey", &params->sshpublickey,
                  "When set, adds the ssh public key an authorized Atsign sends to authorized_keys, on a line allowing "
                  "logins only from loopback"),
      OPT_STRING('S', "sshpublickey-permissions", &sshpublickey_permissions,
                 "When --sshpublickey is enabled, adds these authorized_keys options after the from=\"127.0.0.1,::1\" "
                 "option on each key's line; a from option is left out, with a warning",
                 append_sshpublickey_permissions, (intptr_t)&appender),
      OPT_BOOLEAN('h', "hide", &params->hide, "Hide device from device entry (still responds to pings)"),
      OPT_BOOLEAN('v', "verbose", &params->verbose, "Verbose output"),
      OPT_STRING(0, "permit-open", &permitopen,
                 "Comma separated-list of host:port to which the daemon will permit a connection from an authorized "
                 "client. (defaults to \"localhost:22,localhost:3389\")"),
      OPT_STRING(0, "ssh-algorithm", &ssh_algorithm_input, "SSH algorithm to use"),
      OPT_STRING(0, "ephemeral-permission", &ephemeral_permissions, "(Kept for compatibility)"),
      OPT_STRING(0, "root-domain", &root_domain,
                 "Root domain to use. If a host but no port is specified (e.g. 'root.atsign.org'), the default port 64 "
                 "will be appended (defaults to \"root.atsign.org:64\"). A 'proxy:' prefix (e.g. "
                 "\"proxy:proxy0001.atsign.org:443\") skips the atDirectory and connects to every atServer via that "
                 "reverse proxy instead"),
      OPT_INTEGER(0, "local-sshd-port", &local_sshd_port, "Local sshd port to use"),
      OPT_INTEGER(0, "policy-cache-size", &policy_cache_size,
                  "How many clients' policy decisions to reuse for 15 seconds (0 to 64, default 8; 0 checks every "
                  "request)"),
      OPT_STRING(0, "storage-path", &params->storage_path, NULL),
      OPT_INTEGER(0, "client-key-check-secs", &params->client_key_check_secs,
                  "How often (seconds) to check that the enrollment each client signed its session request with is "
                  "still valid. A session is ended once that enrollment is revoked, superseded, deleted or expires. "
                  "Only requests with an rsa2048 signature are checked (see --require-enrollment-signature), and only "
                  "while this daemon runs. 0 turns the check off. (defaults to 10)"),
      OPT_BOOLEAN(0, "require-enrollment-signature", &params->require_enrollment_signature,
                  "Refuse session requests that aren't signed with the client's enrollment key, or whose signature "
                  "can't be checked: the client's atServer can't be reached, or the signature isn't rsa2048, the only "
                  "kind this daemon verifies. NoPorts v6 clients sign with ML-DSA-65, so this refuses them. Older "
                  "clients, and clients whose enrollment holds no signing key, don't sign them."),

      // Doesn't do anything more, added in case old config would cause a parsing issue
      OPT_BOOLEAN('u', "un-hide", NULL, NULL),
      OPT_END(),
  };
#pragma GCC diagnostic pop

  Argparse argparse;
  argparse_init(&argparse, options, NULL, 0);
  argparse.error_hint = help_hint;

  char description[24];
  snprintf(description, sizeof(description), "Version : %s\n", SSHNPD_VERSION);
  argparse_describe(&argparse, description, "");
  argc = argparse_parse(&argparse, argc, argv);

  if (appender.failed) {
    fprintf(stderr, "Failed to allocate memory for sshpublickey-permissions\n");
    free(params->sshpublickey_permissions);
    params->sshpublickey_permissions = NULL;
    return 1;
  }
  if (params->sshpublickey_permissions != NULL && strpbrk(params->sshpublickey_permissions, "\r\n") != NULL) {
    fprintf(stderr, "Invalid Argument(s): %s\n", sshpublickey_permissions_newline_msg);
    free(params->sshpublickey_permissions);
    params->sshpublickey_permissions = NULL;
    return refuse();
  }
  if (sshnpd_permissions_leave_out_from(params->sshpublickey_permissions)) {
    atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN, "%s\n", sshpublickey_permissions_from_left_out_msg);
  }

  if (local_sshd_port < 1 || local_sshd_port > 65535) {
    fprintf(stderr, "Invalid Argument(s): local-sshd-port must be 1-65535\n");
    return refuse();
  }
  params->local_sshd_port = (uint16_t)local_sshd_port;

  if (policy_cache_size < 0 || policy_cache_size > POLICY_CACHE_MAX_SIZE) {
    fprintf(stderr, "Invalid Argument(s): policy-cache-size must be 0-%d\n", POLICY_CACHE_MAX_SIZE);
    return refuse();
  }
  params->policy_cache_size = (size_t)policy_cache_size;

  if (params->client_key_check_secs < 0 || params->client_key_check_secs > max_client_key_check_secs) {
    fprintf(stderr, "Invalid Argument(s): client-key-check-secs must be 0-%d\n", max_client_key_check_secs);
    return refuse();
  }

  if (root_domain != NULL && split_root_domain(params, root_domain) != 0) {
    return refuse();
  }

  // Mandatory options
  if (params->atsign == NULL) {
    fprintf(stderr, "Invalid Argument(s): Option atsign is mandatory\n");
    return refuse();
  } else if (manager == NULL && params->policy == NULL) {
    fprintf(stderr, "Invalid Argument(s): One of --manager or --policy-manager must be provided\n");
    return refuse();
  }

  if (permitopen == NULL) {
    // With a policy manager and no explicit --permit-open, the policy
    // service's permitOpen list is the effective ACL, so the daemon's own
    // list defaults to allow-all rather than localhost only
    const char *effective_default = params->policy != NULL ? "*:*" : default_permitopen;
    params->permitopen_str = malloc(sizeof(char) * (strlen(effective_default) + 1));
    if (params->permitopen_str == NULL) {
      fprintf(stderr, "Failed to allocate memory for default permitopen string\n");
      return 1;
    }
    strcpy(params->permitopen_str, effective_default);
    permitopen = params->permitopen_str;
  }
  if ((parse_permitopen(permitopen, &params->permitopen_hosts, &params->permitopen_ports, &params->permitopen_len,
                        false) != 0)) {
    fprintf(stderr, "Failed to parse permit-open string\n");
    free(params->permitopen_str);
    return refuse();
  }

  if (strlen(ssh_algorithm_input) != 0) {
    // Parse ssh_algorithm_input to its enum value
    if (strcmp(ssh_algorithm_input, "ssh-rsa") == 0) {
      params->ssh_algorithm = RSA;
    } else if (strcmp(ssh_algorithm_input, "ssh-ed25519") == 0) {
      params->ssh_algorithm = ED25519;
    } else {
      fprintf(stderr, "Invalid Argument(s): \"%s\" is not an allowed value for option "
                      "\"ssh-algorithm\"\n",
                      ssh_algorithm_input);
      free(params->permitopen_str);
      return refuse();
    }
  }

  if (params->atsign[0] != '@') {
    fprintf(stderr, "Invalid Argument(s): \"%s\" is not a valid atSign\n", params->atsign);
    free(params->permitopen_str);
    return refuse();
  }

  int manager_end = 0;
  if (manager != NULL) {
    manager_end = strlen(manager);
  }

  // Validation and type inference for manager list
  int sep_count = 0;
  // first counter the number of seperators
  for (int i = 0; i < manager_end - 1; i++) {
    if (manager[i] == ',') {
      sep_count++;
    }
  }

  int pos; // position counter
  if (manager != NULL) {
    // malloc pointers to each string, but don't malloc any more memory for individual char storage
    params->manager_list = malloc((sep_count + 1) * sizeof(char *)); // FIXME: leak
    if (params->manager_list == NULL) {
      fprintf(stderr, "Failed to allocate memory for manager list\n");
      free(params->permitopen_str);
      return 1;
    }
    params->manager_list[0] = manager;
    pos = 1; // Starts at 1 since we already added the first item to the list
    for (int i = 0; i < manager_end; i++) {
      if (manager[i] == ',') {
        // Set this comma to a null terminator
        manager[i] = '\0';
        if (manager[i + 1] == '\0') {
          break;
        }
        if (manager[i + 1] != '@') {
          const char *refused = manager + i + 1;
          fprintf(stderr, "Invalid Argument(s): Expected a list of atSigns: \"%.*s\"\n", (int)strcspn(refused, ","),
                  refused);
          free(params->manager_list);
          free(params->permitopen_str);
          return refuse();
        }
        // Keep track of the start of the next item
        params->manager_list[pos++] = manager + i + 1;
      }
    }
    params->manager_list_len = sep_count + 1;

    char *norm_buf = malloc(params->manager_list_len * SSHNPD_ATSIGN_BUFFER_LEN);
    if (norm_buf == NULL) {
      fprintf(stderr, "Failed to allocate memory for normalized manager list\n");
      free(params->manager_list);
      free(params->permitopen_str);
      return 1;
    }
    char normalized_device_atsign[SSHNPD_ATSIGN_BUFFER_LEN];
    bool has_normalized_device_atsign =
        (sshnpd_normalize_atsign(params->atsign, normalized_device_atsign, sizeof(normalized_device_atsign)) == 0);

    size_t filtered_count = 0;
    for (size_t i = 0; i < params->manager_list_len; i++) {
      char *slot = norm_buf + filtered_count * SSHNPD_ATSIGN_BUFFER_LEN;
      if (sshnpd_normalize_atsign(params->manager_list[i], slot, SSHNPD_ATSIGN_BUFFER_LEN) != 0) {
        fprintf(stderr, "Invalid manager atSign: \"%s\"\n", params->manager_list[i]);
        free(norm_buf);
        free(params->manager_list);
        free(params->permitopen_str);
        return refuse();
      }
      if (has_normalized_device_atsign && strcmp(slot, normalized_device_atsign) == 0) {
        atlogger_log(LOGGER_TAG, ATLOGGER_LOGGING_LEVEL_WARN,
                     "Device atSign \"%s\" included in --manager list; filtering out\n", slot);
        continue;
      }
      params->manager_list[filtered_count++] = slot;
    }
    if (filtered_count == 0) {
      fprintf(stderr, "Manager list is empty after filtering out device atSign\n");
      free(norm_buf);
      free(params->manager_list);
      params->manager_list = NULL;
      params->manager_list_len = 0;
      free(params->permitopen_str);
      params->permitopen_str = NULL;
      return refuse();
    }
    params->manager_list_len = filtered_count;
    params->normalized_manager_buf = norm_buf;
  } else {
    params->manager_list_len = 0;
  }

  // Normalize the policy atSign the same way as managers. policy.c compares it
  // case- and dot-sensitively against the canonical `from` the atServer
  // delivers, so a non-canonical operator value (e.g. "@Policy", "@pol.icy")
  // would make every policy response fail to match and silently deny all
  // non-manager clients. That fails safe, but normalize it for parity so the
  // configured policy service actually works.
  if (params->policy != NULL) {
    char *normalized_policy = malloc(SSHNPD_ATSIGN_BUFFER_LEN);
    if (normalized_policy == NULL) {
      fprintf(stderr, "Failed to allocate memory for normalized policy atSign\n");
      free(params->normalized_manager_buf);
      free(params->manager_list);
      free(params->permitopen_str);
      return 1;
    }
    if (sshnpd_normalize_atsign(params->policy, normalized_policy, SSHNPD_ATSIGN_BUFFER_LEN) != 0) {
      fprintf(stderr, "Invalid policy-manager atSign: \"%s\"\n", params->policy);
      free(normalized_policy);
      free(params->normalized_manager_buf);
      free(params->manager_list);
      free(params->permitopen_str);
      return refuse();
    }
    params->policy = normalized_policy;
  }

  // Repeat for permit-open
  // Convert devicename to lower case
  for (char *c = params->device; c[0] != '\0'; c++) {
    if (*c >= 'A' && *c <= 'Z') {
      *c += ('a' - 'A');
    }
  }

  printf("permitting open:\n");
  for (size_t i = 0; i < params->permitopen_len; i++) {
    if (params->permitopen_ports[i] == 0) {
      printf("%s:*\n", params->permitopen_hosts[i]);
    } else {
      printf("%s:%d\n", params->permitopen_hosts[i], params->permitopen_ports[i]);
    }
  }
  return 0;
}
