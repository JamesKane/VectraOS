// SPDX-License-Identifier: BSD-2-Clause
// A program's first instruction. In a static program it is linked with the
// runtime; in a dynamic one it is the program's own, and the runtime is a
// library.
#include <urt/runtime.h>

// The kernel leaves the stack 16-byte aligned, where a C function on amd64
// expects it as after a call.
#if defined(__x86_64__)
[[gnu::force_align_arg_pointer]]
#endif
[[noreturn, gnu::section(".text.entry")]] void _start(const struct vx_startup *start);

void _start(const struct vx_startup *start)
{
    urt_start(start, vx_main);
}
