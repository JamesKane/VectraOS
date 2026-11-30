// SPDX-License-Identifier: BSD-3-Clause
// vk-cts compat (vk-cts(8)): <malloc.h>, which the CTS includes for malloc_usable_size (compat.c).
#pragma once
#include <stdlib.h>
#ifdef __cplusplus
extern "C" {
#endif
size_t malloc_usable_size(void *ptr);
#ifdef __cplusplus
}
#endif
