// SPDX-License-Identifier: BSD-2-Clause
#pragma once
// Host tests only.
#include <stdio.h>

static int vx_test_failures;

#define CHECK(cond)                                                                                \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond);               \
            vx_test_failures++;                                                                    \
        }                                                                                          \
    } while (0)

#define TEST_RESULT() (vx_test_failures ? 1 : 0)
