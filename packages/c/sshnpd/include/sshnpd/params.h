#ifndef SSHNPD_PARAMS_H
#define SSHNPD_PARAMS_H

#include <argparse/argparse.h>
#include <getopt.h>
#include <stdbool.h>
#include <stddef.h>

#define SSHNPD_HOST_NAME_MAX_LENGTH 253

typedef struct argparse_option ArgparseOption;
typedef struct argparse Argparse;

enum SupportedSshAlgorithm {
  ED25519,
  RSA,
};

typedef struct {
  char *atsign;
  char *device;

  size_t manager_list_len;
  char **manager_list;
  char *normalized_manager_buf;

  char *policy;
  size_t policy_cache_size;

  size_t permitopen_len;
  char **permitopen_hosts;
  uint16_t *permitopen_ports; // 0 = '*'
  char *permitopen_str;
  bool should_free_permitopen_str;

  bool sshpublickey;
  // authorized_keys options added after from= on each line --sshpublickey
  // adds, or NULL for none
  char *sshpublickey_permissions;
  bool hide;
  bool verbose;

  enum SupportedSshAlgorithm ssh_algorithm;
  char *ephemeral_permission;

  // The atDirectory's address, or with via_atserver_proxy that of the reverse
  // proxy every atServer is reached through, with no atDirectory lookups
  char root_host[SSHNPD_HOST_NAME_MAX_LENGTH + 1];
  uint16_t root_port;
  bool root_port_defaulted;
  bool via_atserver_proxy;
  uint16_t local_sshd_port;

  char *key_file;
  char *storage_path;
  // How often (seconds) to check the enrollment each signed session's
  // client signed its request with; 0 turns the checks off
  int client_key_check_secs;
  // Refuse requests not signed with the client's enrollment key, or whose
  // signature can't be checked
  bool require_enrollment_signature;
} sshnpd_params;

void apply_default_values_to_sshnpd_params(sshnpd_params *params);

// The labels other keys use, which a device's name may not be
extern const char *const sshnpd_reserved_device_names[];
extern const size_t sshnpd_reserved_device_names_len;

/**
 * @brief Whether device's name cannot name a namespace of its own: true
 * when the name, compared lower-cased, holds a '.', starts
 * with "__", or is one of sshnpd_reserved_device_names.
 */
bool sshnpd_device_uses_shared_names(const char *device);
int parse_sshnpd_params(sshnpd_params *params, int argc, const char **argv);

#endif
