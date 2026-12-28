// SPDX-License-Identifier: BSD-2-Clause
#include <ringbell/ringbell.h>

enum vx_status ringbell_wait(struct ringbell *b, struct ring *const *rings, unsigned count,
                             uint64_t deadline)
{
    for (;;) {
        unsigned begun = 0;
        while (begun < count && ring_wait_begin(rings[begun]))
            begun++;
        bool work = begun < count, broken = work && rings[begun]->broken;
        enum vx_status status = VX_OK;
        uint64_t bits = 0;
        // A peer that has gone rings no more, and its gone bits come only once.
        if (!work && !b->gone)
            status = vx_signal_wait(b->signal, RINGBELL_RING | RINGBELL_GONE, deadline, 0, &bits);
        for (unsigned i = 0; i < begun; i++)
            ring_wait_end(rings[i]);
        if (broken)
            return VX_INVALID;
        if (work)
            return VX_OK;
        if (b->gone)
            return VX_REVOKED;
        if (status != VX_OK)
            return status;
        // What it published before it went is looked at once more.
        b->gone = bits & RINGBELL_GONE;
    }
}
