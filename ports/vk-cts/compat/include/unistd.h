// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): <unistd.h> with the sleeps the CTS's delibs and Amber call (compat.c, over nanosleep).
#pragma once

#include_next <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef unsigned int useconds_t;
int usleep(useconds_t microseconds);
unsigned int sleep(unsigned int seconds);
int dup(int fd);
int dup2(int fd, int to);

#ifdef __cplusplus
}
#endif
