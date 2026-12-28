// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/frame.h>
#include <kbase/handle.h>
#include <kbase/machine.h>
#include <rt/panic.h>
#include <rt/string.h>

#define PER_PAGE 128
#define NONE UINT32_MAX
#define CLOSE_SCAN 2048 // slots one step of closing all looks at
#define GENERATION_MAX ((UINT64_C(1) << 40) - 1)

enum { EMPTY, RESERVED, OCCUPIED };

struct handle_entry {
    uint64_t slot_generation;
    uint32_t object_generation;
    uint32_t index; // of the object; of the next free slot when empty
    uint32_t rights;
    uint16_t kind, entry_kind; // the object's pool kind, and the entry's
    uint8_t state, pad[7];
};
static_assert(sizeof(struct handle_entry) == PAGE_SIZE / PER_PAGE);

static struct handle_entry *at(struct handle_table *t, uint32_t slot)
{
    return &t->page[slot / PER_PAGE][slot % PER_PAGE];
}

static uint64_t value_of(uint32_t slot, uint64_t generation)
{
    return generation << HANDLE_SLOT_BITS | slot;
}

uint32_t handle_init(struct handle_table *t, struct object *owner, struct account *payer)
{
    uint32_t status = account_charge(payer, PAGE_SIZE);
    if (status != VX_OK)
        return status;
    uint64_t pa = frame_alloc(0);
    if (!pa) {
        account_uncharge(payer, PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    *t = (struct handle_table){.lock = LOCK_INIT(RANK_LEAF),
                               .page = machine_phys(pa),
                               .free = NONE,
                               .owner = owner,
                               .payer = payer};
    return VX_OK;
}

// One more frame of entries, taken with the lock not held.
static uint32_t grow(struct handle_table *t)
{
    uint32_t status = account_charge(t->payer, PAGE_SIZE);
    if (status != VX_OK)
        return status;
    uint64_t pa = frame_alloc(0);
    if (!pa) {
        account_uncharge(t->payer, PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    lock_acquire(&t->lock);
    status = t->closed ? VX_REVOKED : t->capacity >= HANDLE_PAGES * PER_PAGE ? VX_LIMIT : VX_OK;
    if (status == VX_OK) {
        struct handle_entry *page = machine_phys(pa);
        t->page[t->capacity / PER_PAGE] = page;
        for (uint32_t i = PER_PAGE; i > 0; i--) {
            page[i - 1].slot_generation = 1;
            page[i - 1].index = t->free;
            t->free = t->capacity + i - 1;
        }
        t->capacity += PER_PAGE;
        t->free_slots += PER_PAGE;
    }
    lock_release(&t->lock);
    if (status != VX_OK) {
        frame_free(pa, 0);
        account_uncharge(t->payer, PAGE_SIZE);
    }
    return status;
}

uint32_t handle_reserve(struct handle_table *t, unsigned n, uint32_t slots[])
{
    for (;;) {
        lock_acquire(&t->lock);
        if (t->closed) {
            lock_release(&t->lock);
            return VX_REVOKED;
        }
        if (t->used + n > VX_HANDLES_MAX) {
            lock_release(&t->lock);
            return VX_LIMIT;
        }
        if (t->free_slots >= n) {
            for (unsigned i = 0; i < n; i++) {
                slots[i] = t->free;
                struct handle_entry *e = at(t, t->free);
                t->free = e->index;
                e->state = RESERVED;
            }
            t->free_slots -= n;
            t->used += n;
            lock_release(&t->lock);
            return VX_OK;
        }
        lock_release(&t->lock);
        uint32_t status = grow(t);
        if (status != VX_OK)
            return status;
    }
}

// Under the lock.
static void vacate(struct handle_table *t, uint32_t slot)
{
    struct handle_entry *e = at(t, slot);
    e->state = EMPTY;
    t->used--;
    // A slot whose generation is used up is retired.
    if (e->slot_generation == GENERATION_MAX)
        return;
    e->slot_generation++;
    e->index = t->free;
    t->free = slot;
    t->free_slots++;
}

void handle_unreserve(struct handle_table *t, unsigned n, const uint32_t slots[])
{
    LOCKED(&t->lock);
    for (unsigned i = 0; i < n; i++)
        vacate(t, slots[i]);
}

static void counted(struct object *o, struct object *owner, uint16_t entry_kind, uint32_t rights,
                    int delta)
{
    if (object_ops(o->kind)->entry)
        object_ops(o->kind)->entry(o, owner, entry_kind, rights, delta);
}

uint32_t handle_fill_quiet(struct handle_table *t, uint32_t slot, struct object *o,
                           uint16_t entry_kind, uint32_t rights, uint64_t *value)
{
    LOCKED(&t->lock);
    if (t->closed) {
        vacate(t, slot);
        return VX_REVOKED;
    }
    struct handle_entry *e = at(t, slot);
    e->object_generation = life_generation(&o->life);
    e->index = o->index;
    e->rights = rights;
    e->kind = o->kind;
    e->entry_kind = entry_kind;
    e->state = OCCUPIED;
    *value = value_of(slot, e->slot_generation);
    return VX_OK;
}

uint32_t handle_fill(struct handle_table *t, uint32_t slot, struct object *o, uint16_t entry_kind,
                     uint32_t rights, uint64_t *value)
{
    counted(o, t->owner, entry_kind, rights, 1);
    if (handle_fill_quiet(t, slot, o, entry_kind, rights, value) == VX_OK)
        return VX_OK;
    counted(o, t->owner, entry_kind, rights, -1);
    object_drop(o);
    return VX_REVOKED;
}

uint32_t handle_install(struct handle_table *t, struct object *o, uint32_t rights, uint64_t *value)
{
    uint32_t slot, status = handle_reserve(t, 1, &slot);
    if (status != VX_OK) {
        object_drop(o);
        return status;
    }
    return handle_fill(t, slot, o, o->kind, rights, value);
}

// Under the lock: the entry a value names, or null if it is not current.
static struct handle_entry *current(struct handle_table *t, uint64_t value)
{
    uint32_t slot = value & ((1u << HANDLE_SLOT_BITS) - 1);
    if (slot >= t->capacity)
        return nullptr;
    struct handle_entry *e = at(t, slot);
    return e->state == OCCUPIED && e->slot_generation == value >> HANDLE_SLOT_BITS ? e : nullptr;
}

uint32_t handle_get(struct handle_table *t, uint64_t value, uint32_t kinds, struct pinned *out)
{
    LOCKED(&t->lock);
    struct handle_entry *e = current(t, value);
    if (!e)
        return VX_BAD_HANDLE;
    // Live before kind (M01-1 §3.3).
    struct object *o = object_pin((struct weak){e->index, e->object_generation, e->kind});
    if (!o)
        return VX_REVOKED;
    if (!(kinds & 1u << e->entry_kind)) {
        object_unpin(o);
        return VX_BAD_HANDLE;
    }
    out->object = o;
    out->rights = e->rights;
    out->kind = e->entry_kind;
    return VX_OK;
}

// The entry is already out of the table: its ref goes.
static void forget(struct handle_table *t, struct handle_entry e)
{
    // The ref keeps the slot, ended or not.
    struct object *o = object_at((struct weak){e.index, e.object_generation, e.kind});
    counted(o, t->owner, e.entry_kind, e.rights, -1);
    object_drop(o);
}

uint32_t handle_close(struct handle_table *t, uint64_t value)
{
    struct handle_entry copy;
    {
        LOCKED(&t->lock);
        struct handle_entry *e = current(t, value);
        if (!e)
            return VX_BAD_HANDLE;
        copy = *e;
        vacate(t, value & ((1u << HANDLE_SLOT_BITS) - 1));
    }
    forget(t, copy);
    return VX_OK;
}

void handle_close_kind(struct handle_table *t, uint64_t value, uint16_t entry_kind)
{
    struct handle_entry copy;
    {
        LOCKED(&t->lock);
        struct handle_entry *e = current(t, value);
        if (!e || e->entry_kind != entry_kind)
            return;
        copy = *e;
        vacate(t, value & ((1u << HANDLE_SLOT_BITS) - 1));
    }
    forget(t, copy);
}

uint32_t handle_attenuate(struct handle_table *t, uint64_t value, uint32_t rights)
{
    struct handle_entry before;
    struct object *o;
    {
        LOCKED(&t->lock);
        struct handle_entry *e = current(t, value);
        if (!e)
            return VX_BAD_HANDLE;
        if (rights & ~e->rights)
            return VX_INVALID;
        before = *e;
        e->rights = rights;
        // A call's entry hook counts entries, not rights: nothing to move.
        if (e->kind == VX_KIND_PENDING)
            return VX_OK;
        o = object_at((struct weak){e->index, e->object_generation, e->kind});
        if (!object_hold(o))
            return VX_REVOKED;
    }
    // The new rights are counted before the old ones are given up.
    counted(o, t->owner, before.entry_kind, rights, 1);
    counted(o, t->owner, before.entry_kind, before.rights, -1);
    object_drop(o);
    return VX_OK;
}

bool handle_close_all(struct handle_table *t, unsigned step)
{
    lock_acquire(&t->lock);
    t->closed = true;
    lock_release(&t->lock);
    // Empty slots cost little, but a table has thousands: they are bounded too.
    for (unsigned looked = 0; step && looked < CLOSE_SCAN; looked++) {
        struct handle_entry copy = {0};
        bool end;
        lock_acquire(&t->lock);
        end = t->scan >= t->capacity;
        if (!end) {
            struct handle_entry *e = at(t, t->scan++);
            if (e->state == OCCUPIED) {
                copy = *e;
                e->state = EMPTY;
                t->used--;
            }
        }
        lock_release(&t->lock);
        if (end)
            break;
        if (copy.state == OCCUPIED) {
            forget(t, copy);
            step--;
        }
    }
    // Slots still reserved are vacated by their fill.
    LOCKED(&t->lock);
    return t->scan >= t->capacity && !t->used;
}

bool handle_destroy(struct handle_table *t, unsigned step)
{
    if (!t->page)
        return true;
    for (; t->capacity; step--) {
        if (!step)
            return false;
        struct handle_entry *page;
        {
            // The capacity first: no value names a slot of a freed frame.
            LOCKED(&t->lock);
            t->capacity -= PER_PAGE;
            page = t->page[t->capacity / PER_PAGE];
        }
        frame_free(machine_pa(page), 0);
        account_uncharge(t->payer, PAGE_SIZE);
    }
    frame_free(machine_pa(t->page), 0);
    account_uncharge(t->payer, PAGE_SIZE);
    t->page = nullptr;
    return true;
}
