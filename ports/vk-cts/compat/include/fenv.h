// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): <fenv.h>, which the libc doesn't have: the rounding mode the CTS asks for and sets,
// kept in a variable (compat.c), as the libc's arithmetic rounds to nearest and has no other mode. A test that
// needs another mode finds it didn't take.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#define FE_TONEAREST 0
#define FE_DOWNWARD 1
#define FE_UPWARD 2
#define FE_TOWARDZERO 3

int fegetround(void);
int fesetround(int mode);

#ifdef __cplusplus
}
#endif
