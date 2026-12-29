// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/binding.h>
#include <kbase/frame.h>
#include <kbase/klogring.h>
#include <kbase/machine.h>
#include <ring/ring.h>
#include <rt/string.h>

void (*log_echo)(const char *text, size_t length);

static struct lock lock = LOCK_INIT(RANK_LEAF);
static struct memory *memory;
static struct ring ring;
static struct bindings watches; // under the lock

static const struct ring_shape shape = {.flags = RING_OVERWRITE,
                                        .slot_size = VX_LOG_SLOT_SIZE,
                                        .slot_count = VX_LOG_SLOTS,
                                        .format = VX_LOG_FORMAT};

uint32_t log_init(struct account *payer)
{
    memory = nullptr;
    bindings_init(&watches, &lock, nullptr);
    uint64_t pages = (ring_bytes(&shape) + PAGE_SIZE - 1) / PAGE_SIZE;
    struct memory *m;
    uint32_t status = memory_new(payer, pages, VX_MEM_CONTIGUOUS, 0, &m);
    if (status != VX_OK)
        return status;
    uint64_t pa;
    {
        LOCKED(&m->lock);
        status = memory_page(m, 0, false, &pa);
    }
    // One physical run: the direct map shows it whole.
    void *base = machine_phys(pa);
    ring_create(base, &shape);
    if (status != VX_OK || !ring_attach(&ring, base, ring_bytes(&shape), &shape, RING_PRODUCER)) {
        object_drop(&m->object);
        return VX_INVALID;
    }
    memory = m;
    return VX_OK;
}

struct memory *log_memory(void)
{
    return memory && object_hold(&memory->object) ? memory : nullptr;
}

void log_write(uint8_t severity, uint32_t domain, const char *text, size_t length)
{
    struct vx_log_record r = {.time = machine_now(),
                              .core = (uint16_t)machine_core(),
                              .severity = severity,
                              .length = (uint8_t)(length < sizeof r.text ? length : sizeof r.text),
                              .domain = domain};
    memcpy(r.text, text, r.length);
    LOCKED(&lock);
    if (memory) {
        ring_write(&ring, &r, sizeof r);
        for (unsigned i = 0; i < VX_BINDINGS_MAX; i++) {
            if (watches.slot[i].bits)
                binding_fire(&watches.slot[i]);
        }
    }
    if (log_echo)
        log_echo(r.text, r.length);
}

bool log_is(const struct object *o)
{
    return memory && o == &memory->object;
}

uint32_t log_watch(struct weak signal, uint64_t bits)
{
    LOCKED(&lock);
    struct binding *b;
    return bindings_set(&watches, signal, bits, &b);
}

size_t log_tail(struct vx_log_record *out, size_t max)
{
    struct ring_reader rd;
    if (!memory || !ring_reader_attach(&rd, ring.base, ring_bytes(&shape), &shape))
        return 0;
    size_t n = 0;
    struct vx_log_record r;
    while (ring_read(&rd, &r)) {
        if (n == max) {
            memmove(out, out + 1, (max - 1) * sizeof *out);
            n--;
        }
        out[n++] = r;
    }
    return n;
}
