// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/lock.h>
#include <kbase/machine.h>
#include <kbase/memory.h>
#include <kbase/trace.h>

static const struct ring_shape shape = {.flags = RING_OVERWRITE,
                                        .slot_size = 8 + sizeof(struct trace_record),
                                        .slot_count = TRACE_SLOTS,
                                        .format = TRACE_FORMAT};
static struct ring rings[VX_CORES_MAX];
// A core's ring, published once whole: a core may be tracing already when
// another's is made.
static void *_Atomic at[VX_CORES_MAX];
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
    atomic_store_explicit(&at[core], memory, memory_order_release);
    return true;
}

void trace_write(uint16_t kind, uint64_t tid, uint64_t a, uint64_t b)
{
    unsigned core = machine_core();
    if (!atomic_load_explicit(&at[core], memory_order_acquire))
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

// One maker at a time; outermost, since frames are taken under it.
static struct lock making = LOCK_INIT(RANK_LINES);
// Each made ring's frame: written once, before trace_ensure returns it.
static uint64_t ring_at[VX_CORES_MAX];

static unsigned ring_order(void)
{
    unsigned order = 0;
    while ((PAGE_SIZE << order) < trace_bytes())
        order++;
    return order;
}

static_assert(TRACE_KERNEL_STRIDE == PAGE_SIZE << 4);

uint32_t trace_ensure(unsigned cores)
{
    LOCKED(&making);
    for (unsigned i = 0; i < cores; i++) {
        void *ring = atomic_load_explicit(&at[i], memory_order_acquire);
        if (ring) {
            ring_at[i] = machine_pa(ring);
            continue;
        }
        uint64_t frame = frame_alloc(ring_order());
        if (!frame || !trace_init(i, machine_phys(frame)))
            return VX_NO_MEMORY;
        ring_at[i] = frame;
    }
    return VX_OK;
}

uint32_t trace_share(struct account *payer, unsigned cores, struct memory **out)
{
    uint32_t status = trace_ensure(cores);
    if (status != VX_OK)
        return status;
    return memory_runs(payer, ring_at, cores, UINT64_C(1) << ring_order(), out);
}
