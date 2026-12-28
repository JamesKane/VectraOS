// SPDX-License-Identifier: BSD-2-Clause
// A TLS segment aligned and sized to less than 16 bytes' multiple (with the
// runtime's own 8 it is 24 bytes, aligned to 8): the data must lie where the
// linker put it from the thread pointer, not where 16 would put it.
#include <urt/runtime.h>

// Two scalars: an array of this size would be aligned to 16.
static _Thread_local uint64_t first = 11, second = 22;

static int other(void *arg)
{
    (void)arg;
    bool fresh = first == 11 && second == 22;
    first = second = 0;
    return fresh ? 0 : 1;
}

int vx_main(void)
{
    if (first != 11 || second != 22)
        return 1;
    first = 33;
    struct vx_thread t;
    if (vx_thread_spawn(&t, other, nullptr, nullptr) != VX_OK || vx_thread_join(&t) != 0)
        return 2;
    return first == 33 && second == 22 ? 0 : 3;
}
