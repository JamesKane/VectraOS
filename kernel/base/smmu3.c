// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/smmu3.h>
#include <rt/string.h>

enum : uint32_t {
    R_IDR0 = 0x0,
    R_IDR1 = 0x4,
    R_IDR5 = 0x14,
    R_CR0 = 0x20,
    R_CR0ACK = 0x24,
    R_CR1 = 0x28,
    R_CR2 = 0x2c,
    R_GBPA = 0x44,
    R_IRQ_CTRL = 0x50,
    R_IRQ_CTRLACK = 0x54,
    R_GERROR = 0x60,
    R_GERRORN = 0x64,
    R_STRTAB_BASE = 0x80,
    R_STRTAB_BASE_CFG = 0x88,
    R_CMDQ_BASE = 0x90,
    R_CMDQ_PROD = 0x98,
    R_CMDQ_CONS = 0x9c,
    R_EVENTQ_BASE = 0xa0,
    R_EVENTQ_PROD = 0x100a8,
    R_EVENTQ_CONS = 0x100ac,
};

#define CR0_SMMUEN 1u
#define CR0_EVENTQEN (1u << 2)
#define CR0_CMDQEN (1u << 3)
#define CR0_ATSCHK (1u << 4) // translated requests are checked too
#define IDR0_ATS (1u << 10)
#define GBPA_ABORT (1u << 20)
#define GBPA_UPDATE (1u << 31)
#define GERROR_CMDQ (1u << 0)
#define GERROR_SFM (1u << 8)

// Commands, by their first byte.
#define CMD_CFGI_STE 0x03
#define CMD_CFGI_ALL 0x04
#define CMD_CFGI_CD_ALL 0x06
#define CMD_TLBI_NH_ASID 0x11
#define CMD_TLBI_NH_VA 0x12
#define CMD_TLBI_NSNH_ALL 0x30
#define CMD_SYNC 0x46

#define CMDQ_LOG2 8
#define EVENTQ_LOG2 7
#define STE_WORDS 8
#define SPLIT 8 // stream ids a second-level table
#define L2_ENTRIES (1u << SPLIT)
#define L2_ORDER 2 // 256 entries of 64 bytes
#define VA_BITS 39
#define UNITS IOMMU_UNITS
#define DOMAINS 128
#define ASID_FIRST 65 // below are the reserved domains' (M04-2 §4.2)

// Stream table entry, word 0: valid, and abort or stage 1 alone.
#define STE_VALID UINT64_C(1)
#define STE_S1 (UINT64_C(5) << 1)
// Word 1, the same in every entry: context fetches write-back inner shareable,
// one event a kind (MEV), no stalls, shareability as it comes.
#define STE1_CACHED (UINT64_C(1) << 2 | UINT64_C(1) << 4 | UINT64_C(3) << 6)
#define STE1_UNCACHED (UINT64_C(2) << 6) // outer shareable
#define STE1_MEV (UINT64_C(1) << 19)
#define STE1_S1STALLD (UINT64_C(1) << 27)
#define STE1_SHCFG_INCOMING (UINT64_C(1) << 44)
#define STE1_PRIVCFG_UNPRIVILEGED (UINT64_C(2) << 48)
#define STE1_INSTCFG_DATA (UINT64_C(2) << 50)

#define PTE_PAGE UINT64_C(3) // a table above level 3, a page at it
#define PTE_ADDRESS UINT64_C(0x0000fffffffff000)
#define PTE_ATTR(i) ((uint64_t)(i) << 2)
#define PTE_UNPRIVILEGED (UINT64_C(1) << 6)
#define PTE_READ_ONLY (UINT64_C(1) << 7)
#define PTE_SHARED (UINT64_C(3) << 8)
#define PTE_AF (UINT64_C(1) << 10)
#define PTE_NG (UINT64_C(1) << 11)
#define PTE_NEVER_EXEC (UINT64_C(3) << 53)
#define MAIR (UINT64_C(0xff) | UINT64_C(0x44) << 8 | UINT64_C(0x04) << 16)

struct smmu_domain {
    bool used;
    uint16_t asid;
    uint64_t root; // the level-1 table
    uint64_t cd;   // the context descriptor's frame
    struct account *payer;
    uint64_t charged;
};

struct smmu3 {
    const struct smmu3_io *io;
    void *ctx;
    struct iommu_unit *unit;
    bool coherent, two_level, no_stall_disable, override_permissions;
    uint32_t sid_bits, ias_code, oas_bits;
    uint64_t strtab; // the table, or the first level
    unsigned strtab_order;
    uint64_t cmdq, eventq;
    uint64_t prod, floor, seen, stamp; // commands ever queued, under the unit's lock
    uint32_t event_cons;
    struct smmu_domain domain[DOMAINS];
    bool used;
};

static struct smmu3 smmus[UNITS];

static uint32_t rd(struct smmu3 *u, uint32_t at)
{
    return u->io->read(u->ctx, at);
}

static void wr(struct smmu3 *u, uint32_t at, uint32_t value)
{
    u->io->write(u->ctx, at, value);
}

// What the unit is about to read from memory is where it looks.
static void publish(const struct smmu3 *u, uint64_t pa, size_t bytes)
{
    if (!u->coherent)
        for (uint64_t p = pa & ~(uint64_t)(PAGE_SIZE - 1); p < pa + bytes; p += PAGE_SIZE)
            machine_cache_flush(p);
    machine_dma_barrier();
}

static uint64_t *words(uint64_t pa)
{
    return machine_phys(pa);
}

// ---- the command queue: under the unit's lock ----

static uint64_t consumed(struct smmu3 *u)
{
    uint32_t mask = (2u << CMDQ_LOG2) - 1;
    uint32_t cons = rd(u, R_CMDQ_CONS);
    machine_dma_barrier();
    return u->prod - (((uint32_t)u->prod - cons) & mask);
}

static uint32_t room(struct smmu3 *u)
{
    return (1u << CMDQ_LOG2) - (uint32_t)(u->prod - consumed(u));
}

static void command(struct smmu3 *u, uint64_t first, uint64_t second)
{
    uint64_t at = u->cmdq + (u->prod % (1u << CMDQ_LOG2)) * 16;
    words(at)[0] = first;
    words(at)[1] = second;
    publish(u, at, 16);
    u->prod++;
    wr(u, R_CMDQ_PROD, (uint32_t)u->prod & ((2u << CMDQ_LOG2) - 1));
}

static void sync_command(struct smmu3 *u)
{
    command(u, CMD_SYNC, 0);
}

// A command the unit would not take: it becomes a sync, and everything it might
// have kept is dropped. No sync queued before counts until the new one has.
static void command_error(struct smmu3 *u)
{
    uint32_t error = rd(u, R_GERROR), active = error ^ rd(u, R_GERRORN);
    if (!(active & GERROR_CMDQ))
        return;
    uint64_t at = u->cmdq + (consumed(u) % (1u << CMDQ_LOG2)) * 16;
    words(at)[0] = CMD_SYNC;
    words(at)[1] = 0;
    publish(u, at, 16);
    wr(u, R_GERRORN, rd(u, R_GERRORN) ^ GERROR_CMDQ);
    // Room for three: the queue holds no more than what reserve let in.
    command(u, CMD_CFGI_ALL, 31);
    command(u, CMD_TLBI_NSNH_ALL, 0);
    sync_command(u);
    u->floor = u->prod;
}

static bool reserve(void *self, uint32_t n)
{
    // A change of entry is two commands; three are kept for an error's.
    return room(self) >= 2 * n + 4;
}

static uint64_t flush(void *self)
{
    struct smmu3 *u = self;
    if (consumed(u) == u->prod)
        u->stamp = machine_now();
    sync_command(u);
    return u->prod;
}

static enum iommu_sync flushed(void *self, uint64_t seq)
{
    struct smmu3 *u = self;
    if ((rd(u, R_GERROR) ^ rd(u, R_GERRORN)) & GERROR_SFM) {
        wr(u, R_GBPA, GBPA_ABORT | GBPA_UPDATE);
        wr(u, R_CR0, 0);
        return IOMMU_WEDGED;
    }
    command_error(u);
    uint64_t done = consumed(u);
    if (done >= seq && done >= u->floor)
        return IOMMU_DONE;
    uint64_t now = machine_now();
    if (done != u->seen) {
        u->seen = done;
        u->stamp = now;
    } else if (now - u->stamp > UINT64_C(1000000000)) {
        // Nothing more for a second: stop it, if it will be stopped.
        wr(u, R_GBPA, GBPA_ABORT | GBPA_UPDATE);
        wr(u, R_CR0, 0);
        return IOMMU_WEDGED;
    }
    return IOMMU_PENDING;
}

// ---- stream table ----

static void fill(struct smmu3 *u, uint64_t pa, uint32_t entries)
{
    // Context fetches go as the unit walks: cached only if it is coherent.
    uint64_t second = (u->coherent ? STE1_CACHED : STE1_UNCACHED) | STE1_MEV | STE1_SHCFG_INCOMING;
    if (!u->no_stall_disable)
        second |= STE1_S1STALLD;
    if (u->override_permissions)
        second |= STE1_PRIVCFG_UNPRIVILEGED | STE1_INSTCFG_DATA;
    for (uint32_t i = 0; i < entries; i++) {
        uint64_t *e = words(pa + i * STE_WORDS * 8);
        e[1] = second;
        e[0] = STE_VALID; // abort
    }
    publish(u, pa, (size_t)entries * STE_WORDS * 8);
}

// The entry of sid, or 0 while it has no table.
static uint64_t entry_at(struct smmu3 *u, uint32_t sid)
{
    if ((uint64_t)sid >> u->sid_bits)
        return 0;
    if (!u->two_level)
        return u->strtab + (uint64_t)sid * STE_WORDS * 8;
    uint64_t first = words(u->strtab)[sid >> SPLIT];
    return first ? (first & PTE_ADDRESS) + (uint64_t)(sid % L2_ENTRIES) * STE_WORDS * 8 : 0;
}

static uint32_t prepare(void *self, uint32_t sid)
{
    struct smmu3 *u = self;
    if ((uint64_t)sid >> u->sid_bits)
        return VX_UNSUPPORTED;
    if (!u->two_level || words(u->strtab)[sid >> SPLIT])
        return VX_OK;
    uint64_t table = frame_alloc(L2_ORDER);
    if (!table)
        return VX_NO_MEMORY;
    fill(u, table, L2_ENTRIES);
    uint32_t status = VX_OK;
    {
        LOCKED(&u->unit->lock);
        uint64_t *first = &words(u->strtab)[sid >> SPLIT];
        if (!*first && reserve(u, 1)) {
            *first = table | (SPLIT + 1);
            publish(u, u->strtab + (uint64_t)(sid >> SPLIT) * 8, 8);
            // The unit may have kept the invalid descriptor.
            command(u, CMD_CFGI_ALL, 31);
            sync_command(u);
            table = 0;
        } else if (!*first) {
            status = VX_LIMIT; // the queue is full: the unit is in trouble
        }
    }
    if (table)
        frame_free(table, L2_ORDER);
    return status;
}

static void set(void *self, uint32_t sid, void *domain)
{
    struct smmu3 *u = self;
    const struct smmu_domain *d = domain;
    uint64_t at = entry_at(u, sid);
    if (!at)
        return;
    // One store: the rest of the entry is the same either way.
    words(at)[0] = d ? STE_VALID | STE_S1 | d->cd : STE_VALID;
    publish(u, at, 8);
    command(u, CMD_CFGI_STE | (uint64_t)sid << 32, 1);
    command(u, CMD_CFGI_CD_ALL | (uint64_t)sid << 32, 0);
}

// ---- domains ----

static uint32_t table_page(struct smmu_domain *d, const struct smmu3 *u, uint64_t *pa)
{
    uint32_t status = account_charge(d->payer, PAGE_SIZE);
    if (status != VX_OK)
        return status;
    if (!(*pa = frame_alloc(0))) {
        account_uncharge(d->payer, PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    d->charged += PAGE_SIZE;
    publish(u, *pa, PAGE_SIZE); // zeroed: nothing mapped
    return VX_OK;
}

static uint32_t domain_new(void *self, struct account *payer, void **out)
{
    struct smmu3 *u = self;
    struct smmu_domain *d = nullptr;
    {
        LOCKED(&u->unit->lock);
        for (unsigned i = 0; !d && i < DOMAINS; i++) {
            if (!u->domain[i].used) {
                d = &u->domain[i];
                *d = (struct smmu_domain){.used = true, .asid = (uint16_t)(ASID_FIRST + i)};
            }
        }
    }
    if (!d)
        return VX_LIMIT;
    d->payer = payer;
    uint32_t status = table_page(d, u, &d->cd);
    if (status == VX_OK)
        status = table_page(d, u, &d->root);
    if (status != VX_OK) {
        if (d->cd)
            frame_free(d->cd, 0);
        account_uncharge(payer, d->charged);
        LOCKED(&u->unit->lock);
        d->used = false;
        return status;
    }
    uint64_t *cd = words(d->cd);
    // T0SZ, 4 KiB, walks cached if the unit is coherent, no TTB1, valid, the
    // output size, AArch64, record faults, abort, ASET.
    uint64_t walks = u->coherent ? (UINT64_C(1) << 8 | UINT64_C(1) << 10 | UINT64_C(3) << 12)
                                 : (UINT64_C(2) << 12);
    cd[1] = d->root;
    cd[3] = MAIR;
    cd[0] = (64 - VA_BITS) | walks | UINT64_C(1) << 30 | UINT64_C(1) << 31 |
            (uint64_t)u->ias_code << 32 | UINT64_C(1) << 41 | UINT64_C(1) << 45 |
            UINT64_C(1) << 46 | UINT64_C(1) << 47 | (uint64_t)d->asid << 48;
    publish(u, d->cd, 64);
    *out = d;
    return VX_OK;
}

static void free_tables(uint64_t table, unsigned level)
{
    const uint64_t *t = words(table);
    for (unsigned i = 0; level < 3 && i < 512; i++)
        if (t[i])
            free_tables(t[i] & PTE_ADDRESS, level + 1);
    frame_free(table, 0);
}

static void domain_free(void *self, void *domain)
{
    struct smmu3 *u = self;
    struct smmu_domain *d = domain;
    free_tables(d->root, 1);
    frame_free(d->cd, 0);
    account_uncharge(d->payer, d->charged);
    LOCKED(&u->unit->lock);
    d->used = false;
}

// The level-3 table of iova, made if absent. 0 with *status if it cannot be.
static uint64_t leaf_table(struct smmu3 *u, struct smmu_domain *d, uint64_t iova, bool make,
                           uint32_t *status)
{
    uint64_t table = d->root;
    for (unsigned level = 1; level < 3; level++) {
        uint64_t at = table + (iova >> (VA_BITS - 9 * level) & 511) * 8;
        uint64_t next = *words(at);
        if (!next) {
            if (!make)
                return 0;
            if ((*status = table_page(d, u, &next)) != VX_OK)
                return 0;
            *words(at) = next | PTE_PAGE;
            publish(u, at, 8);
        }
        table = next & PTE_ADDRESS;
    }
    return table;
}

static uint32_t map(void *self, void *domain, uint64_t iova, const uint64_t *pa, uint32_t n,
                    uint32_t flags)
{
    struct smmu3 *u = self;
    struct smmu_domain *d = domain;
    if ((iova + (uint64_t)n * PAGE_SIZE) >> VA_BITS)
        return VX_NO_MEMORY;
    // Every table first: a failure leaves no page the device could have seen.
    uint32_t status = VX_OK;
    for (uint32_t i = 0; i < n; i++)
        if (!leaf_table(u, d, iova + (uint64_t)i * PAGE_SIZE, true, &status))
            return status;
    uint64_t attributes = PTE_PAGE | PTE_UNPRIVILEGED | PTE_AF | PTE_NG | PTE_NEVER_EXEC |
                          (flags & IOMMU_WRITE ? 0 : PTE_READ_ONLY) |
                          (flags & IOMMU_DEVICE     ? PTE_ATTR(2)
                           : flags & IOMMU_UNCACHED ? PTE_ATTR(1)
                                                    : PTE_ATTR(0) | PTE_SHARED);
    for (uint32_t i = 0; i < n; i++) {
        uint64_t va = iova + (uint64_t)i * PAGE_SIZE;
        uint64_t at = leaf_table(u, d, va, false, &status) + (va >> 12 & 511) * 8;
        *words(at) = pa[i] | attributes;
        publish(u, at, 8);
    }
    return VX_OK;
}

static void unmap(void *self, void *domain, uint64_t iova, uint32_t n)
{
    struct smmu3 *u = self;
    struct smmu_domain *d = domain;
    for (uint32_t i = 0; i < n; i++) {
        uint64_t va = iova + (uint64_t)i * PAGE_SIZE;
        uint32_t status;
        uint64_t table = leaf_table(u, d, va, false, &status);
        if (!table)
            continue;
        uint64_t at = table + (va >> 12 & 511) * 8;
        *words(at) = 0;
        publish(u, at, 8);
    }
    if (n > 32) {
        command(u, CMD_TLBI_NH_ASID | (uint64_t)d->asid << 48, 0);
        return;
    }
    for (uint32_t i = 0; i < n; i++)
        command(u, CMD_TLBI_NH_VA | (uint64_t)d->asid << 48,
                (iova + (uint64_t)i * PAGE_SIZE) | 1); // the leaf only
}

static void invalidate(void *self, void *domain)
{
    command(self, CMD_TLBI_NH_ASID | (uint64_t)((struct smmu_domain *)domain)->asid << 48, 0);
}

static const struct iommu_ops ops = {
    .prepare = prepare,
    .domain_new = domain_new,
    .domain_free = domain_free,
    .map = map,
    .reserve = reserve,
    .unmap = unmap,
    .set = set,
    .invalidate = invalidate,
    .flush = flush,
    .flushed = flushed,
};

// ---- events ----

// Event record type to vx_stream_fault's kind.
static uint32_t kind_of(uint32_t type)
{
    switch (type) {
    case 0x10:
        return 1; // translation
    case 0x13:
        return 2; // permission
    case 0x11:
        return 3; // address size
    case 0x12:
        return 4; // access flag
    default:
        return 5; // a bad entry or descriptor, or a fetch that failed
    }
}

// The queue was not empty after `more` were taken.
bool smmu3_interrupt(struct smmu3 *u)
{
    uint32_t mask = (2u << EVENTQ_LOG2) - 1;
    uint32_t prod = rd(u, R_EVENTQ_PROD);
    // The interrupt is an edge on empty to not empty: the queue is read until
    // it is seen empty, and what is left at the bound the caller comes back for.
    for (unsigned found = 0; found < 64 && ((prod ^ u->event_cons) & mask); found++) {
        machine_dma_barrier();
        uint64_t at = u->eventq + (u->event_cons % (1u << EVENTQ_LOG2)) * 32;
        if (!u->coherent)
            machine_cache_flush(at & ~(uint64_t)(PAGE_SIZE - 1));
        const uint64_t *e = words(at);
        uint64_t first = e[0], second = e[1], address = e[2];
        uint32_t type = first & 0xff, direction = second >> 35 & 1 ? 1 : 2;
        if (type < 0x10) // a configuration error has neither
            address = 0, direction = 0;
        u->event_cons = (u->event_cons + 1) & mask;
        iommu_fault(u->unit, (uint32_t)(first >> 32), address, direction, kind_of(type),
                    machine_now());
        machine_dma_barrier();
        // With the overflow flag the unit's, acknowledged.
        wr(u, R_EVENTQ_CONS, u->event_cons | (prod & 1u << 31));
        prod = rd(u, R_EVENTQ_PROD);
    }
    // The command queue's error is the waiter's, and a service failure stays.
    uint32_t others = (rd(u, R_GERROR) ^ rd(u, R_GERRORN)) & ~(GERROR_CMDQ | GERROR_SFM);
    if (others) {
        LOCKED(&u->unit->lock);
        wr(u, R_GERRORN, rd(u, R_GERRORN) ^ others);
    }
    return (prod ^ u->event_cons) & mask;
}

// ---- bring-up (M04-2 §4.1) ----

#define POLL_NS UINT64_C(100000000)

static bool poll_for(struct smmu3 *u, uint32_t at, uint32_t mask, uint32_t want)
{
    uint64_t end = machine_now() + POLL_NS;
    while ((rd(u, at) & mask) != want) {
        if (machine_now() > end)
            return false;
        machine_spin();
    }
    return true;
}

// For the stop: every other core is stopped, and machine_spin would park this
// one with them.
static bool poll_alone(struct smmu3 *u, uint32_t at, uint32_t mask, uint32_t want)
{
    uint64_t end = machine_now() + POLL_NS;
    while ((rd(u, at) & mask) != want) {
        if (machine_now() > end)
            return false;
    }
    return true;
}

static bool set_cr0(struct smmu3 *u, uint32_t value)
{
    wr(u, R_CR0, value);
    return poll_for(u, R_CR0ACK, UINT32_MAX, value);
}

static bool abort_all(struct smmu3 *u)
{
    wr(u, R_GBPA, GBPA_ABORT | GBPA_UPDATE);
    return poll_for(u, R_GBPA, GBPA_UPDATE, 0);
}

static uint32_t bring_up(struct smmu3 *u, uint32_t max_sid, uint64_t top)
{
    uint32_t idr0 = rd(u, R_IDR0), idr1 = rd(u, R_IDR1), idr5 = rd(u, R_IDR5);
    u->coherent = idr0 & 1u << 4;
    u->two_level = (idr0 >> 27 & 3) == 1;
    u->no_stall_disable = (idr0 >> 24 & 3) != 0; // S1STALLD is for units that can stall
    u->override_permissions = idr1 & 1u << 26;
    u->sid_bits = idr1 & 63;
    static const uint8_t output_bits[] = {32, 36, 40, 42, 44, 48, 48, 48};
    u->ias_code = idr5 & 7;
    if (u->ias_code > 5)
        u->ias_code = 5;
    u->oas_bits = output_bits[idr5 & 7];
    // Stage 1, AArch64 tables, 4 KiB pages, little-endian, no forced stall,
    // nothing preset, and room for the ids routed here.
    uint32_t endian = idr0 >> 21 & 3;
    if (!(idr0 & 2) || !(idr0 & 8) || !(idr5 & 1u << 4) || (endian != 0 && endian != 2) ||
        (idr0 >> 24 & 3) == 2 || idr1 & (3u << 29) || (uint64_t)max_sid >> u->sid_bits ||
        (idr1 >> 21 & 31) < CMDQ_LOG2 || (idr1 >> 16 & 31) < EVENTQ_LOG2 || top >> u->oas_bits) {
        (void)abort_all(u);
        return VX_UNSUPPORTED;
    }
    uint32_t bits = 0;
    while (bits < 32 && max_sid >> bits)
        bits++;
    if (u->two_level && bits <= SPLIT)
        bits = SPLIT + 1 > u->sid_bits ? u->sid_bits : SPLIT + 1;
    if (u->two_level && u->sid_bits <= SPLIT)
        u->two_level = false;
    u->sid_bits = bits ? bits : 1;
    size_t table_bytes =
        u->two_level ? (size_t)8 << (u->sid_bits - SPLIT) : (size_t)(STE_WORDS * 8) << u->sid_bits;
    while (((size_t)PAGE_SIZE << u->strtab_order) < table_bytes)
        u->strtab_order++;
    if (u->strtab_order > FRAME_ORDER_MAX)
        return VX_UNSUPPORTED;
    u->strtab = frame_alloc(u->strtab_order);
    u->cmdq = frame_alloc(0);
    u->eventq = frame_alloc(0);
    if (!u->strtab || !u->cmdq || !u->eventq) {
        if (u->strtab)
            frame_free(u->strtab, u->strtab_order);
        if (u->cmdq)
            frame_free(u->cmdq, 0);
        if (u->eventq)
            frame_free(u->eventq, 0);
        return VX_NO_MEMORY;
    }
    // Nothing of the queue's is left dirty in a cache to be written over an
    // event.
    publish(u, u->eventq, PAGE_SIZE);
    if (!set_cr0(u, 0))
        return VX_TIMED_OUT;
    wr(u, R_IRQ_CTRL, 0);
    if (!poll_for(u, R_IRQ_CTRLACK, UINT32_MAX, 0) || !abort_all(u))
        return VX_TIMED_OUT;
    wr(u, R_GERRORN, rd(u, R_GERROR)); // no old error stays active
    if (u->two_level)
        publish(u, u->strtab, table_bytes);
    else
        fill(u, u->strtab, 1u << u->sid_bits);
    // Tables and queues write-back inner shareable where the unit is coherent.
    uint32_t cached = u->coherent ? 1u | 1u << 2 | 3u << 4 : 2u << 4;
    wr(u, R_CR1, cached | cached << 6);
    // Private TLB maintenance. Unclaimed ids are not recorded: nothing could
    // quench one.
    wr(u, R_CR2, 1u << 2);
    u->io->write64(u->ctx, R_STRTAB_BASE, u->strtab | UINT64_C(1) << 62);
    wr(u, R_STRTAB_BASE_CFG, u->sid_bits | (u->two_level ? (uint32_t)SPLIT << 6 | 1u << 16 : 0));
    u->io->write64(u->ctx, R_CMDQ_BASE, u->cmdq | UINT64_C(1) << 62 | CMDQ_LOG2);
    wr(u, R_CMDQ_PROD, 0);
    wr(u, R_CMDQ_CONS, 0);
    u->io->write64(u->ctx, R_EVENTQ_BASE, u->eventq | UINT64_C(1) << 62 | EVENTQ_LOG2);
    wr(u, R_EVENTQ_PROD, 0);
    wr(u, R_EVENTQ_CONS, 0);
    if (!set_cr0(u, CR0_CMDQEN))
        return VX_TIMED_OUT;
    command(u, CMD_CFGI_ALL, 31);
    command(u, CMD_TLBI_NSNH_ALL, 0);
    sync_command(u);
    uint64_t end = machine_now() + POLL_NS;
    while (consumed(u) != u->prod) {
        if (machine_now() > end)
            return VX_TIMED_OUT;
        machine_spin();
    }
    if (!set_cr0(u, CR0_CMDQEN | CR0_EVENTQEN))
        return VX_TIMED_OUT;
    wr(u, R_IRQ_CTRL, 1u | 1u << 2);
    uint32_t checked = idr0 & IDR0_ATS ? CR0_ATSCHK : 0;
    if (!poll_for(u, R_IRQ_CTRLACK, UINT32_MAX, 1u | 1u << 2) ||
        !set_cr0(u, CR0_CMDQEN | CR0_EVENTQEN | CR0_SMMUEN | checked))
        return VX_TIMED_OUT;
    return VX_OK;
}

uint32_t smmu3_start(const struct smmu3_io *io, void *ctx, uint32_t max_sid, uint64_t top,
                     struct smmu3 **out)
{
    struct smmu3 *u = nullptr;
    for (unsigned i = 0; !u && i < UNITS; i++)
        if (!smmus[i].used)
            u = &smmus[i];
    if (!u)
        return VX_LIMIT;
    *u = (struct smmu3){.io = io, .ctx = ctx, .used = true};
    if (rd(u, R_CR0) & CR0_SMMUEN) {
        u->used = false;
        return VX_UNSUPPORTED; // left as found: take-over is the board's (M6)
    }
    uint32_t status = bring_up(u, max_sid, top);
    if (status != VX_OK) {
        (void)set_cr0(u, 0);
        (void)abort_all(u);
        u->used = false;
        return status;
    }
    status = iommu_add_unit(&ops, u, true, u->coherent, u->oas_bits, &u->unit);
    if (status != VX_OK) {
        (void)set_cr0(u, 0);
        u->used = false;
        return status;
    }
    *out = u;
    return VX_OK;
}

struct iommu_unit *smmu3_unit(struct smmu3 *u)
{
    return u->unit;
}

bool smmu3_stop(struct smmu3 *u)
{
    wr(u, R_GBPA, GBPA_ABORT | GBPA_UPDATE);
    if (!poll_alone(u, R_GBPA, GBPA_UPDATE, 0))
        return false;
    wr(u, R_CR0, 0);
    if (!poll_alone(u, R_CR0ACK, UINT32_MAX, 0))
        return false;
    wr(u, R_IRQ_CTRL, 0);
    return poll_alone(u, R_IRQ_CTRLACK, UINT32_MAX, 0);
}

void smmu3_reset(void)
{
    memset(smmus, 0, sizeof smmus);
}
