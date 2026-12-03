#ifndef SSHNPD_PARAMS_H
#define SSHNPD_PARAMS_H

#include <argparse/argparse.h>
#include <getopt.h>
#include <stdbool.h>
#include <stddef.h>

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

  char *root_domain;
  uint16_t local_sshd_port;

  char *key_file;
  char *storage_path;
  // How often (seconds) to check the enrollment each signed session's
  // client signed its request with; 0 turns the checks off
  int client_key_check_secs;
  // Refuse requests not signed with the client's enrollment key, or whose
  // signature can't be checked
  bool require_enrollment_signature;
  // The device's enrollment holds only the device's own namespaces
  bool narrow_enrollment;
} sshnpd_params;

void apply_default_values_to_sshnpd_params(sshnpd_params *params);

// The labels other keys use, which a device's name may not be
extern const char *const sshnpd_reserved_device_names[];
extern const size_t sshnpd_reserved_device_names_len;

/**
 * @brief Whether a daemon for device leaves the device's name out of its key
 * names and uses the names every device shares: true when the name, compared
 * lower-cased, holds a '.', starts with "__", or is one of
 * sshnpd_reserved_device_names.
 */
bool sshnpd_device_uses_shared_names(const char *device);

/**
 * @brief Whether the daemon's policy ask and report carry its device's name:
 * only when it was started with --narrow-enrollment and its device's name is
 * not one sshnpd_device_uses_shared_names holds to the shared names.
 */
bool sshnpd_names_keys_for_device(const sshnpd_params *params);
int parse_sshnpd_params(sshnpd_params *params, int argc, const char **argv);

#endif
