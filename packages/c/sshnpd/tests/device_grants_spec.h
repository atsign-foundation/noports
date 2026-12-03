// What the device grants spec, at DEVICE_GRANTS_FEATURE, says the daemons
// must hold to, read for the daemons' tests
#ifndef DEVICE_GRANTS_SPEC_H
#define DEVICE_GRANTS_SPEC_H

#include <stdbool.h>
#include <stdio.h>
#include <string.h>

// The names scenario 29 lists after "one of", the labels a device name may
// not be; returns how many it wrote to names
static size_t spec_reserved_names(char names[][32], size_t max) {
  static char text[65536];
  FILE *f = fopen(DEVICE_GRANTS_FEATURE, "r");
  if (f == NULL) {
    printf("  cannot read %s\n", DEVICE_GRANTS_FEATURE);
    return 0;
  }
  size_t n = fread(text, 1, sizeof(text) - 1, f);
  fclose(f);
  text[n] = '\0';
  const char *p = strstr(text, "\n  Scenario: 29 ");
  const char *end = p != NULL ? strstr(p, "\n    And ") : NULL;
  p = p != NULL ? strstr(p, "one of") : NULL;
  if (end == NULL || p == NULL || p > end) {
    printf("  scenario 29 has no \"one of\" list\n");
    return 0;
  }
  size_t count = 0;
  while (count < max) {
    const char *open = strchr(p, '"');
    const char *close = open != NULL ? strchr(open + 1, '"') : NULL;
    if (close == NULL || close > end) {
      break;
    }
    snprintf(names[count++], 32, "%.*s", (int)(close - open - 1), open + 1);
    p = close + 1;
  }
  return count;
}

// Whether labels are exactly the names scenario 29 lists
static bool spec_reserved_names_are(const char *const *labels, size_t labels_len) {
  char names[32][32];
  const size_t count = spec_reserved_names(names, 32);
  bool same = count > 0 && count == labels_len;
  for (size_t i = 0; i < labels_len; i++) {
    bool listed = false;
    for (size_t j = 0; j < count && !listed; j++) {
      listed = strcmp(labels[i], names[j]) == 0;
    }
    if (!listed) {
      printf("  %s, in the daemon's list, is not in scenario 29\n", labels[i]);
      same = false;
    }
  }
  for (size_t i = 0; i < count; i++) {
    bool listed = false;
    for (size_t j = 0; j < labels_len && !listed; j++) {
      listed = strcmp(names[i], labels[j]) == 0;
    }
    if (!listed) {
      printf("  %s, in scenario 29, is not in the daemon's list\n", names[i]);
      same = false;
    }
  }
  if (count != labels_len) {
    printf("  scenario 29 lists %zu names, the daemon %zu\n", count, labels_len);
  }
  return same;
}

#endif
