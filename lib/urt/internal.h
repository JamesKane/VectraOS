// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <urt/runtime.h>

#define PAGE 4096u
#define THREAD_PRIORITY 5 // the first thread's, set by the launcher

// The first thread's thread pointer and the TLS the others copy.
bool urt_threads_init(const struct vx_startup *start);
