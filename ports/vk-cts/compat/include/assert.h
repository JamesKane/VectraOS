// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): <assert.h> with the glibc function the CTS's delibs call when a check fails (compat.c).
#pragma once

#include_next <assert.h>

#ifdef __cplusplus
extern "C" {
#endif

void __assert_fail(const char *expression, const char *file, unsigned int line, const char *function)
    __attribute__((noreturn));

#ifdef __cplusplus
}
#endif
