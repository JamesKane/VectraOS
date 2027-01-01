// SPDX-License-Identifier: BSD-2-Clause
// See the module: it waits for good, and that is all. The harness ends the run
// once it has read what factotum and the launcher said.
#include <urt/runtime.h>

int vx_main(void)
{
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) != VX_OK)
        return 1;
    (void)vx_signal_wait(never, 1, 0, 0, &bits); // no deadline
    return 0;
}
