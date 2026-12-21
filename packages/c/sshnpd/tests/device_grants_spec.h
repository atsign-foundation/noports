// What the device grants spec, at DEVICE_GRANTS_FEATURE, says the daemons
// must hold to, read for the daemons' tests
#ifndef DEVICE_GRANTS_SPEC_H
#define DEVICE_GRANTS_SPEC_H

#include <stdbool.h>
#include <stdio.h>
#include <string.h>

// Whether the line from t to end starts with one of the n words
static bool spec_starts_with(const char *t, const char *end, const char *const *words, size_t n) {
  for (size_t i = 0; i < n; i++) {
    const size_t len = strlen(words[i]);
    if ((size_t)(end - t) >= len && strncmp(t, words[i], len) == 0) {
      return true;
    }
  }
  return false;
}

#define SPEC_WORDS(words) (sizeof(words) / sizeof((words)[0]))

static const char *const spec_section_words[] = {"@", "Scenario:", "Scenario Outline:", "Rule:", "Examples:"};
static const char *const spec_step_words[] = {"Given ", "When ", "Then ", "And ", "But "};

// The labels in the table of the first step of the scenario whose line
// starts "  Scenario: 29 ", header row skipped, each the first cell trimmed;
// writes them to names in order and returns how many, or 0 when that step
// has no table, the table has more than max rows, a row has no closing "|",
// or a label is 32 bytes or more
static size_t spec_table_labels(const char *text, char names[][32], size_t max) {
  const char *p = strstr(text, "\n  Scenario: 29 ");
  if (p == NULL) {
    printf("  the spec has no scenario 29\n");
    return 0;
  }
  p = strchr(p + 1, '\n');
  size_t count = 0;
  bool step = false;
  bool in_table = false;
  bool header = true;
  while (p != NULL) {
    const char *line = p + 1;
    const char *eol = strchr(line, '\n');
    const char *line_end = eol != NULL ? eol : line + strlen(line);
    const char *t = line;
    while (t < line_end && (*t == ' ' || *t == '\t')) {
      t++;
    }
    const bool row = t < line_end && *t == '|';
    const bool section = spec_starts_with(t, line_end, spec_section_words, SPEC_WORDS(spec_section_words));
    const bool step_line = spec_starts_with(t, line_end, spec_step_words, SPEC_WORDS(spec_step_words));
    if (!row && (in_table || section || (step && step_line))) {
      break;
    }
    step = step || step_line;
    if (row && !header) {
      const char *cell = t + 1;
      const char *close = memchr(cell, '|', (size_t)(line_end - cell));
      if (close == NULL) {
        printf("  a row of scenario 29's table has no closing \"|\"\n");
        return 0;
      }
      while (cell < close && (*cell == ' ' || *cell == '\t')) {
        cell++;
      }
      while (close > cell && (close[-1] == ' ' || close[-1] == '\t' || close[-1] == '\r')) {
        close--;
      }
      if (count == max) {
        printf("  scenario 29's table has more than %zu rows\n", max);
        return 0;
      }
      if ((size_t)(close - cell) >= 32) {
        printf("  scenario 29's table holds a label of 32 bytes or more\n");
        return 0;
      }
      snprintf(names[count++], 32, "%.*s", (int)(close - cell), cell);
    }
    in_table = in_table || row;
    header = header && !row;
    p = eol;
  }
  if (!in_table) {
    printf("  scenario 29's first step has no table of labels\n");
  }
  return count;
}

// Reads the file at path into text, of size bytes, as a string; false when
// it cannot be read or does not fit
static bool spec_read(const char *path, char *text, size_t size) {
  FILE *f = fopen(path, "r");
  if (f == NULL) {
    printf("  cannot read %s\n", path);
    return false;
  }
  const size_t n = fread(text, 1, size - 1, f);
  const bool fits = fgetc(f) == EOF && !ferror(f);
  fclose(f);
  text[n] = '\0';
  if (!fits) {
    printf("  %s does not fit in %zu bytes\n", path, size - 1);
  }
  return fits;
}

// The labels scenario 29 lists, the labels a device name may not be
static size_t spec_reserved_names(char names[][32], size_t max) {
  static char text[65536];
  if (!spec_read(DEVICE_GRANTS_FEATURE, text, sizeof(text))) {
    return 0;
  }
  return spec_table_labels(text, names, max);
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
