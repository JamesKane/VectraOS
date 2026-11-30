// SPDX-License-Identifier: BSD-3-Clause
// vk-cts compat (vk-cts(8)): <fcntl.h> with what the CTS asks of fcntl (descriptor flags; compat.c says ENOSYS).
#pragma once
#include_next <fcntl.h>
#define F_GETFD 1
#define F_SETFD 2
#define F_GETFL 3
#define F_SETFL 4
#define FD_CLOEXEC 1
#ifdef __cplusplus
extern "C" {
#endif
int fcntl(int fd, int cmd, ...);
#ifdef __cplusplus
}
#endif
