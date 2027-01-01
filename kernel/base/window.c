// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/lease.h>
#include <kbase/space.h>
#include <kbase/quiesce.h>
#include <kbase/window.h>
#include <rt/panic.h>
#include <rt/string.h>

// Controllers, console and watchdog, and two a PCI segment.
#define FORBIDDEN_MAX (16 + 2 * BOOTINFO_ECAMS)
#define ADDRESS_END (UINT64_C(1) << 48)

static const struct memory_range *map;
static uint32_t map_count;
static struct vx_range framebuffer_at, forbidden[FORBIDDEN_MAX];
static uint32_t forbidden_count;
static struct vx_range decoded[BOOTINFO_ECAMS];
static uint32_t decoded_count;

// The live ranges, under their own lock, a leaf.
static struct lock table_lock = LOCK_INIT(RANK_LEAF);
static struct {
    uint64_t base, end; // end 0: free
    uint32_t type;
} table[WINDOWS_MAX];

void window_platform(const struct memory_range *ranges, uint32_t count, uint64_t framebuffer,
                     uint64_t framebuffer_size)
{
    map = ranges;
    map_count = count;
    framebuffer_at = (struct vx_range){framebuffer, framebuffer_size};
}

void window_forbid(uint64_t base, uint64_t length)
{
    if (!base || !length)
        return;
    if (forbidden_count == FORBIDDEN_MAX)
        panic("window: too many forbidden ranges");
    forbidden[forbidden_count++] = (struct vx_range){base, length};
}

void window_decoded(uint64_t base, uint64_t length)
{
    if (!base || !length)
        return;
    if (decoded_count == BOOTINFO_ECAMS)
        panic("window: too many config spaces");
    decoded[decoded_count++] = (struct vx_range){base, length};
}

uint32_t window_undecoded(const struct window_config *e, uint32_t count, struct vx_range *out)
{
    uint32_t n = 0;
    for (uint32_t i = 0; i < count; i++) {
        bool seen = false;
        for (uint32_t j = 0; j < i; j++)
            seen = seen || e[j].base == e[i].base;
        if (seen)
            continue;
        uint64_t decodes[4] = {};
        for (uint32_t j = i; j < count; j++) {
            for (unsigned bus = e[j].first_bus; e[j].base == e[i].base && bus <= e[j].last_bus;
                 bus++)
                decodes[bus / 64] |= UINT64_C(1) << bus % 64;
        }
        for (unsigned bus = 0, from = 0; bus <= 256; bus++) {
            if (bus < 256 && !(decodes[bus / 64] >> bus % 64 & 1))
                continue;
            if (bus > from)
                out[n++] = (struct vx_range){e[i].base + ((uint64_t)from << 20),
                                             (uint64_t)(bus - from) << 20};
            from = bus + 1;
        }
    }
    return n;
}

// Config space the MCFG decodes, which firmware may list as reserved.
static bool config_space(uint64_t base, uint64_t end)
{
    for (uint32_t i = 0; i < decoded_count; i++)
        if (base >= decoded[i].base && end <= decoded[i].base + decoded[i].length)
            return true;
    return false;
}

static bool overlaps(uint64_t base, uint64_t end, uint64_t at, uint64_t length)
{
    return base < at + length && at < end;
}

static bool acpi(uint32_t kind)
{
    return kind == MEMORY_ACPI_RECLAIM || kind == MEMORY_ACPI_NVS;
}

static bool firmware_tables(uint64_t base, uint64_t end)
{
    for (uint32_t i = 0; i < map_count; i++)
        if (acpi(map[i].kind) && overlaps(base, end, map[i].base, map[i].size))
            return true;
    return false;
}

static bool allowed(uint64_t base, uint64_t end)
{
    for (uint32_t i = 0; i < forbidden_count; i++)
        if (overlaps(base, end, forbidden[i].base, forbidden[i].length))
            return false;
    // The framebuffer's pages, whatever the map calls them.
    if (framebuffer_at.length && base >= framebuffer_at.base / PAGE_SIZE * PAGE_SIZE &&
        end <=
            (framebuffer_at.base + framebuffer_at.length + PAGE_SIZE - 1) / PAGE_SIZE * PAGE_SIZE)
        return true;
    for (uint32_t i = 0; i < map_count; i++)
        if (map[i].kind != MEMORY_MMIO && !acpi(map[i].kind) &&
            overlaps(base, end, map[i].base, map[i].size) &&
            !(map[i].kind == MEMORY_RESERVED && config_space(base, end)))
            return false;
    return true;
}

static uint32_t take(uint64_t base, uint64_t end, uint32_t type, uint32_t *slot)
{
    LOCKED(&table_lock);
    uint32_t free = WINDOWS_MAX;
    for (uint32_t i = 0; i < WINDOWS_MAX; i++) {
        if (!table[i].end)
            free = free < i ? free : i;
        else if (table[i].type != type && base < table[i].end && table[i].base < end)
            return VX_BUSY;
    }
    if (free == WINDOWS_MAX)
        return VX_LIMIT;
    table[free].base = base;
    table[free].end = end;
    table[free].type = type;
    *slot = free;
    return VX_OK;
}

static void give_back(uint32_t slot)
{
    LOCKED(&table_lock);
    table[slot].end = 0;
}

static uint32_t checked(uint64_t base, uint64_t length, uint32_t type)
{
    if (type < 1 || type > 3 || base % PAGE_SIZE || length % PAGE_SIZE || !length ||
        base >= ADDRESS_END || length > ADDRESS_END - base || !allowed(base, base + length) ||
        (type != 3 && firmware_tables(base, base + length)))
        return VX_INVALID;
    return VX_OK;
}

// Made whole, then linked under the lease: an unlinked one is dropped.
static uint32_t make(struct account *payer, struct lease *l, uint64_t base, uint64_t length,
                     uint32_t type, struct window **out)
{
    uint32_t slot;
    uint32_t status = take(base, base + length, type, &slot);
    if (status != VX_OK)
        return status;
    struct object *o;
    status = object_new(VX_KIND_WINDOW, payer, &o);
    if (status != VX_OK) {
        give_back(slot);
        return status;
    }
    struct window *w = (struct window *)o;
    w->type = type;
    w->slot = slot;
    w->base = base;
    w->end = base + length;
    w->read_only = firmware_tables(base, base + length);
    uint32_t flags = type == 1 ? MEMORY_DEVICE : type == 2 ? MEMORY_COMBINE : 0;
    status = memory_window(payer, base, length / PAGE_SIZE, flags, &w->memory);
    if (status == VX_OK)
        status = lease_attach(l, &w->held, o);
    if (status != VX_OK) {
        object_drop(o); // its destructor gives back the rest
        return status;
    }
    *out = w;
    return VX_OK;
}

uint32_t window_new(struct account *payer, struct lease *l, uint64_t base, uint64_t length,
                    uint32_t type, struct window **out)
{
    uint32_t status = checked(base, length, type);
    if (status != VX_OK)
        return status;
    if (!lease_holds_range(l, base, length))
        return VX_NO_RIGHTS;
    return make(payer, l, base, length, type, out);
}

uint32_t window_divide(struct account *payer, struct window *parent, uint64_t base, uint64_t length,
                       uint32_t type, struct window **out)
{
    uint32_t status = checked(base, length, type);
    if (status != VX_OK)
        return status;
    if (type != parent->type)
        return VX_INVALID;
    if (base < parent->base || base + length > parent->end)
        return VX_NO_RIGHTS;
    struct lease *l = lease_of_holding(&parent->held);
    if (!l)
        return VX_REVOKED;
    status = make(payer, l, base, length, type, out);
    object_drop(&l->object);
    return status;
}

struct memory *window_memory(struct window *w)
{
    LOCKED(&table_lock);
    struct memory *m = w->memory;
    return m && object_hold(&m->object) ? m : nullptr;
}

// Its pages end, then every entry of them goes, then the lease hears.
static enum job_result destroy_window(struct object *o)
{
    struct window *w = (struct window *)o;
    // Destroyed or revoked, its set goes; only let go of, as by a holder that
    // died, it stays (kernel §3.7). A destroy has removed it already.
    struct lease *l = lease_of_holding(&w->held);
    if (l && lease_live(l))
        quiesce_orphan(w);
    else
        quiesce_remove(w);
    if (l)
        object_drop(&l->object);
    if (w->memory) {
        if (!w->shut) {
            LOCKED(&w->memory->lock);
            w->memory->pages = 0;
            w->shut = true;
        }
        if (!space_walk(w->memory, &w->walk, 0, w->memory->max_pages, true))
            return JOB_AGAIN;
        struct memory *m = w->memory;
        lock_acquire(&table_lock);
        w->memory = nullptr;
        lock_release(&table_lock);
        object_drop(&m->object);
    }
    give_back(w->slot);
    atomic_store(&w->unmapped, true);
    lease_detach(&w->held);
    return JOB_DESTROYED;
}

// Ahead of the lease's destructor, which waits for it: on the other queue.
static const struct kind_ops windows = {
    .size = sizeof(struct window), .queue = QUEUE_NOTIFY, .step = destroy_window};

void window_register(void)
{
    object_register(VX_KIND_WINDOW, &windows);
}

void window_reset(void)
{
    memset(table, 0, sizeof table);
    forbidden_count = decoded_count = map_count = 0;
    framebuffer_at = (struct vx_range){};
}
