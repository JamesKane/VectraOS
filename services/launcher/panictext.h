// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stddef.h>
#include <stdint.h>

// A panic record (kernel §4.5) as text. The bytes are untrusted. Returns the
// length, cut to cap; 0 if it is no record.
size_t panic_text(const uint8_t *record, size_t n, char *out, size_t cap);
