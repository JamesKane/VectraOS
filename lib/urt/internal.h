// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <ldabi/ldabi.h>
#include <urt/runtime.h>

#define PAGE 4096u
#define THREAD_PRIORITY 5 // the first thread's, set by the launcher

// The first thread's thread pointer and the TLS the others copy.
bool urt_threads_init(const struct vx_startup *start);

// The loader of a dynamic program, which also keeps the TLS; null in a static one.
extern const struct vx_ld *urt_ld;

// The program's status page, or null if it was given none.
struct vx_status_page *urt_status_page(void);
