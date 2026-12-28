// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stddef.h>

// To the console, unbuffered.
void klog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
// One whole line of the log ring, so that cores do not mix theirs.
void klog_line(const char *text, size_t n);
