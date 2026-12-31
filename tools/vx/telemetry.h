// SPDX-License-Identifier: BSD-2-Clause
// Delivered line counts: which group a file is in, and the website's numbers.
// No I/O here, so that the host test covers all of it.
#pragma once
#include <stddef.h>

enum tm_group {
    TM_KERNEL, // these three are what is "delivered"
    TM_DRIVERS,
    TM_USERLAND,
    TM_SHARED, // boot and the libraries it shares with others
    TM_TESTS,
    TM_VX,
    TM_GROUPS,
    TM_NOT_SOURCE, // documents, module files, linker scripts
    TM_UNKNOWN,    // source that no rule names
};

struct tm_counts {
    size_t lines[TM_GROUPS], files[TM_GROUPS];
};

enum tm_group tm_classify(const char *path); // relative to the root
size_t tm_delivered(const struct tm_counts *c);
size_t tm_total(const struct tm_counts *c);
// n with thousands separators, "15,442".
const char *tm_number(char (*out)[32], size_t n);

// The page with the numbers between its vxc: markers (the vx: ones are the Vestra tree's) replaced,
// and nothing else changed. Returns nullptr and sets *out, which the caller frees, or says what is
// wrong with the page.
const char *tm_rewrite(const char *page, const struct tm_counts *c, const char *commit, char **out);
