// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/machine.h>
#include <kbase/trace.h>

static const struct ring_shape shape = {.flags = RING_OVERWRITE,
                                        .slot_size = 8 + sizeof(struct trace_record),
                                        .slot_count = TRACE_SLOTS,
                                        .format = TRACE_FORMAT};
static struct ring rings[VX_CORES_MAX];
static void *at[VX_CORES_MAX];
_Atomic uint32_t trace_mask;

size_t trace_bytes(void)
{
    return ring_bytes(&shape);
}

bool trace_init(unsigned core, void *memory)
{
    ring_create(memory, &shape);
    if (!ring_attach(&rings[core], memory, ring_bytes(&shape), &shape, RING_PRODUCER))
        return false;
    at[core] = memory;
    return true;
}

void trace_write(uint16_t kind, uint64_t tid, uint64_t a, uint64_t b)
{
    unsigned core = machine_core();
    if (!at[core])
        return;
    struct trace_record r = {.time = machine_ticks(),
                             .kind = kind,
                             .cpu = (uint16_t)core,
                             .tid = (uint32_t)tid,
                             .a = a,
                             .b = b};
    ring_write(&rings[core], &r, sizeof r);
}

size_t trace_read(unsigned core, struct trace_record *out, size_t max)
{
    struct ring_reader rd;
    if (!at[core] || !ring_reader_attach(&rd, at[core], ring_bytes(&shape), &shape))
        return 0;
    size_t n = 0;
    struct trace_record r;
    while (ring_read(&rd, &r)) {
        if (n == max) {
            // Keep the newest.
            for (size_t i = 1; i < max; i++)
                out[i - 1] = out[i];
            n--;
        }
        out[n++] = r;
    }
    return n;
}
