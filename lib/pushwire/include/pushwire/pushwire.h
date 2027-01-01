// SPDX-License-Identifier: BSD-2-Clause
// What `push` carries (M05-2): the names it may, one argument a file, and the
// build stamp a linked image was made with (system §11.4, remote loop R10).
// Shared by vx, gate and the launcher. No I/O.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define PUSH_NAME_MAX 40 // "manifests/<program>"
#define PUSH_PROGRAM_MAX 24
#define PUSH_ITEMS_MAX 12                   // of one push
#define PUSH_TOTAL_MAX (UINT64_C(64) << 20) // of programs, libraries and manifests
#define PUSH_ITEM_MAX (UINT64_C(128) << 20) // of any one file

struct push_item {
    char name[PUSH_NAME_MAX];
    uint64_t size;
    uint8_t sha256[32];
};

enum push_kind {
    PUSH_BIN,
    PUSH_LIB,
    PUSH_MANIFEST,
    PUSH_KERNEL,
    PUSH_BOOTFS,
    PUSH_CMDLINE,
    PUSH_BAD
};

// A program's name: 1 to PUSH_PROGRAM_MAX of a-z, 0-9, '-', '_' and '.', not
// starting with '.'.
bool push_program_valid(const char *s, size_t n);
// "bin/<program>", "lib/<file>", "manifests/<program>", "warm/kernel",
// "warm/bootfs" or "warm/cmdline"; anything else is PUSH_BAD.
enum push_kind push_kind_of(const char *name);
// "name:size:sha256", size decimal and not 0, the hash 64 hex digits.
[[nodiscard]] bool push_item_parse(const char *word, struct push_item *out);
// The word of an item; 0 when it does not fit.
size_t push_item_format(const struct push_item *it, char *out, size_t capacity);

// The build stamp in an image's "VectraOS" stamp note (M00-1 §3.7), 16 hex
// digits and a NUL. False when the bytes hold none.
[[nodiscard]] bool push_stamp_find(const uint8_t *image, size_t n, char out[17]);
