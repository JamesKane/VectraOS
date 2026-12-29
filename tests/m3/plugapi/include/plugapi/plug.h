// SPDX-License-Identifier: BSD-2-Clause
// What a plugin of dl-main is built against (system §11.8): the program carries
// this header's interface hash, and so does each plugin.
#pragma once
#include <rt/export.h>

struct plug_host {
    void (*say)(const char *text);
    int number;
};

// What a plugin exports as "plug_run": checks the calling thread's instances of
// its thread-locals, which must be fresh, changes them, and returns 0 if all
// was well.
typedef int plug_run_fn(const struct plug_host *host);
