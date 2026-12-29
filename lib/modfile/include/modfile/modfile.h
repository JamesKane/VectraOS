// SPDX-License-Identifier: BSD-2-Clause
// The one module description (M00-1 §3.4).
#pragma once
#include <stddef.h>

enum mod_kind { MOD_LIB, MOD_STATIC, MOD_EFI, MOD_SHLIB, MOD_PROGRAM };
enum mod_env { ENV_KERNEL = 1, ENV_USER = 2, ENV_EFI = 4, ENV_HOST = 8 };
enum mod_arch { ARCH_ARM64 = 1, ARCH_AMD64 = 2 };

enum { MOD_SOURCES = 256, MOD_DEPS = 64, MOD_NAME = 64, MOD_STARTS = 4 };

enum { MOD_INTERFACES = 16 };

struct mod_source {
    const char *path;
    unsigned arches;
};

struct mod {
    const char *name;
    enum mod_kind kind;
    bool has_kind;
    unsigned envs;
    unsigned arches;
    struct mod_source sources[MOD_SOURCES];
    size_t source_count;
    const char *deps[MOD_DEPS];
    size_t dep_count;
    const char *tests[MOD_DEPS];
    size_t test_count;
    // shlib: what a program that loads it links into itself.
    const char *starts[MOD_STARTS];
    size_t start_count;
    // Interfaces among the deps that are no library (system §11.8): the ones
    // this image carries the hash of, and the ones it was built against.
    const char *provides[MOD_DEPS];
    size_t provides_count;
    const char *
        requires[
            MOD_DEPS];
    size_t requires_count;
    const char *interfaces[MOD_INTERFACES]; // files vx generates headers from
    size_t interface_count;
};

// Parses text in place: the strings in m point into it. Returns nullptr, or what
// is wrong, with the line in *line (0 for the file as a whole).
const char *mod_parse(struct mod *m, char *text, unsigned *line);
