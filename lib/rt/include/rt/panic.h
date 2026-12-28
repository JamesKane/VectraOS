// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stddef.h>

[[noreturn]] void panic(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

// Defined by each image.
void panic_write(const char *text, size_t n);
[[noreturn]] void panic_halt(void);
