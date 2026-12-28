// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/slab.h>
#include <rt/string.h>

void *slab_alloc(struct slab *s)
{
    LOCKED(&s->lock);
    if (!s->free) {
        lock_release(&s->lock); // no leaf is held while another is taken
        uint64_t pa = frame_alloc(0);
        lock_acquire(&s->lock);
        if (pa) {
            uint8_t *page = machine_phys(pa);
            uint32_t stride = (s->size + 15) & ~15u;
            for (uint32_t at = 0; at + stride <= PAGE_SIZE; at += stride) {
                *(void **)(page + at) = s->free;
                s->free = page + at;
            }
        }
    }
    void *record = s->free;
    if (record) {
        s->free = *(void **)record;
        memset(record, 0, s->size);
    }
    return record;
}

void slab_free(struct slab *s, void *record)
{
    LOCKED(&s->lock);
    *(void **)record = s->free;
    s->free = record;
}

void slab_reset(struct slab *s)
{
    s->free = nullptr;
}
