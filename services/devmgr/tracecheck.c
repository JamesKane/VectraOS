// SPDX-License-Identifier: BSD-2-Clause
// A debug self-test, here because devmgr holds the lease: a program's marks and
// the kernel's samples of it are on one clock (F-system-109).
#include "devmgr.h"

#include <rt/string.h>
#include <trace/trace.h>

#if VX_DEBUG
static alignas(4096) uint8_t region_memory[4 * 4096];

// Whether a sample of this thread lies between the two marks.
static bool sampled(uint8_t *kernel, uint64_t cores, uint64_t from, uint64_t to)
{
    const struct ring_shape shape = {.flags = RING_OVERWRITE,
                                     .slot_size = 8 + sizeof(struct trace_record),
                                     .slot_count = TRACE_SLOTS,
                                     .format = TRACE_FORMAT};
    for (uint64_t i = 0; i < cores; i++) {
        struct ring_reader rd;
        if (!ring_reader_attach(&rd, kernel + i * TRACE_KERNEL_STRIDE, TRACE_KERNEL_STRIDE, &shape))
            return false;
        struct trace_record r;
        for (unsigned n = 0; n < 2 * TRACE_SLOTS && ring_read(&rd, &r); n++)
            if (r.kind == TRACE_SAMPLE && r.b == vx_thread_self() && r.time >= from && r.time <= to)
                return true;
    }
    return false;
}

bool trace_clock_check(struct handle lease)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t cores = support->cores, hz = support->counter_hz, at = 0;
    struct handle rings = {}, trap = {};
    struct trace_region region;
    struct trace_thread thread;
    bool ok =
        vx_trace_rings(lease, &rings) == VX_OK &&
        vx_map(vx_self(), rings, 0, cores * TRACE_KERNEL_STRIDE, 0, VX_MAP_READ, &at) == VX_OK &&
        vx_trap_create(lease, UINT64_C(1) << VX_TRAP_SAMPLER, &trap) == VX_OK &&
        trace_region_create(&region, region_memory, sizeof region_memory, 1, 16, 4096, hz, 0) &&
        trace_thread_begin(&thread, &region, vx_thread_self());
    if (ok) {
        trace_region_categories(&region, TRACE_MARKS);
        uint32_t rate = 10'000, stop = 0;
        trace_mark(&thread, "from");
        ok = vx_trap_call(trap, VX_TRAP_SAMPLER, &rate, sizeof rate) == VX_OK;
        // Running, not sleeping: a sample is of the thread on the core. Until
        // there is one, whatever its time: how long that takes is the machine's
        // affair, and whether its time lies between the marks is what is tested.
        for (uint64_t said = trace_ticks();
             ok && !sampled((uint8_t *)(uintptr_t)at, cores, 0, UINT64_MAX);) {
            if (trace_ticks() - said > 5 * hz) {
                vx_print("devmgr: still waiting for a sample of the tracing thread");
                said = trace_ticks();
            }
        }
        ok = vx_trap_call(trap, VX_TRAP_SAMPLER, &stop, sizeof stop) == VX_OK && ok;
        trace_mark(&thread, "to");
        struct ring_reader rd;
        struct trace_record from, to;
        ok = ok && trace_ring_read(&region, thread.index, &rd) && ring_read(&rd, &from) &&
             ring_read(&rd, &to) && sampled((uint8_t *)(uintptr_t)at, cores, from.time, to.time);
        trace_thread_end(&thread);
    }
    if (at)
        (void)vx_unmap(vx_self(), at, cores * TRACE_KERNEL_STRIDE);
    vx_close(&rings);
    vx_close(&trap);
    return ok;
}
#endif
