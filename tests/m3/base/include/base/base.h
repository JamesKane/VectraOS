// SPDX-License-Identifier: BSD-2-Clause
// The library two programs share.
#pragma once
#include <rt/export.h>
#include <stdint.h>

enum { BASE_TABLE = 256 * 1024 }; // words: 1 MiB of read-only data

VX_EXPORT extern const uint32_t base_table[BASE_TABLE];
VX_EXPORT extern _Thread_local int base_local; // starts at 42
VX_EXPORT void base_mark(char c);              // records an initializer
VX_EXPORT const char *base_trace(void);
// The thread's count of calls, starting at 0, in the library's zeroed TLS.
VX_EXPORT int base_count(void);
