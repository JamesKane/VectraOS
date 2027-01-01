// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/panicrec.h>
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
    R_GERROR_IRQ_CFG0 = 0x68,
    R_STRTAB_BASE = 0x80,
    R_STRTAB_BASE_CFG = 0x88,
    R_CMDQ_BASE = 0x90,
    R_CMDQ_PROD = 0x98,
    R_CMDQ_CONS = 0x9c,
    R_EVENTQ_BASE = 0xa0,
    R_EVENTQ_IRQ_CFG0 = 0xb0,
    R_EVENTQ_PROD = 0x100a8,
    R_EVENTQ_CONS = 0x100ac,
};

#define CR0_SMMUEN 1u
#define CR0_EVENTQEN (1u << 2)
#define CR0_CMDQEN (1u << 3)
#define CR0_ATSCHK (1u << 4) // translated requests are checked too
#define IDR0_ATS (1u << 10)
#define IDR0_MSI (1u << 13)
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
#define ASID_FIRST 65                         // below are the reserved domains' (M04-2 §4.2)
#define BANK_ASIDS IOMMU_RESERVED             // bank 0 from 1, bank 1 after it
#define KEPT_SID_BITS 16                      // what a kept table's second level fits in
#define KEPT_MAGIC UINT64_C(0x315450454B5856) // "VXKEPT1"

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
    // A reserved domain's: its pages come out of a bank, from *bump to limit.
    uint64_t *bump, limit;
};

// A kept unit's header, in memory the next kernel does not trust: the CRC
// covers this and nothing it points at.
struct kept_header {
    uint64_t magic, unit, strtab_base;
    uint32_t strtab_cfg, bank;
    struct boot_span span[KEPT_PARTS];
    uint32_t crc, zero;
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
    struct lock events;                // the event queue's reader: an interrupt, or stream_faults
    uint32_t event_cons;
    struct smmu_domain domain[DOMAINS];
    bool used, adopted, taken;
    // The lines' interrupts, under events: those since window, and those in a
    // row that found nothing.
    uint64_t window;
    uint32_t in_window, empty;
    bool stormed;

    // Reserved streams, fixed at start. With any, the unit's tables are kept.
    struct smmu3_reserved range[IOMMU_RESERVED];
    uint32_t ranges, reserved_sids;
    struct reserved_entry {
        uint32_t sid;
        uint64_t cd;
    } reserved[IOMMU_RESERVED];
    uint64_t base, doorbell;
    struct boot_kept kept;
    uint32_t bank;
    // The ids a stream has, which a warm boot gives back.
    uint64_t claimed[(1u << KEPT_SID_BITS) / 64];
};

static struct smmu3 smmus[UNITS];
// A unit whose start failed and that would not be stopped: it may still use
// memory that no record names.
static bool strayed;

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

// Word 1 of every entry. Context fetches go as the unit walks: cached only if it
// is coherent.
static uint64_t second_word(const struct smmu3 *u)
{
    uint64_t second = (u->coherent ? STE1_CACHED : STE1_UNCACHED) | STE1_MEV | STE1_SHCFG_INCOMING;
    if (!u->no_stall_disable)
        second |= STE1_S1STALLD;
    if (u->override_permissions)
        second |= STE1_PRIVCFG_UNPRIVILEGED | STE1_INSTCFG_DATA;
    return second;
}

// Everything but word 0, which is the same whatever the entry does.
static void rest_of(const struct smmu3 *u, uint64_t *e)
{
    e[1] = second_word(u);
    for (unsigned w = 2; w < STE_WORDS; w++)
        e[w] = 0;
}

static void fill(struct smmu3 *u, uint64_t pa, uint32_t entries)
{
    for (uint32_t i = 0; i < entries; i++) {
        uint64_t *e = words(pa + i * STE_WORDS * 8);
        rest_of(u, e);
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

static const struct reserved_entry *reserved_of(const struct smmu3 *u, uint32_t sid)
{
    for (uint32_t i = 0; i < u->reserved_sids; i++)
        if (u->reserved[i].sid == sid)
            return &u->reserved[i];
    return nullptr;
}

// Word 0 of an id nobody has: its reserved domain, else abort.
static uint64_t unclaimed(const struct smmu3 *u, uint32_t sid)
{
    const struct reserved_entry *r = reserved_of(u, sid);
    return r ? STE_VALID | STE_S1 | r->cd : STE_VALID;
}

static void set(void *self, uint32_t sid, void *domain)
{
    struct smmu3 *u = self;
    const struct smmu_domain *d = domain;
    uint64_t at = entry_at(u, sid);
    if (!at)
        return;
    // Marked before the entry is a stream's and until it no longer is, so that
    // a stop in between gives it back.
    bool marked = u->reserved_sids && sid >> KEPT_SID_BITS == 0;
    if (marked && d)
        u->claimed[sid / 64] |= UINT64_C(1) << sid % 64;
    // One store: the rest of the entry is the same either way.
    words(at)[0] = d ? STE_VALID | STE_S1 | d->cd : unclaimed(u, sid);
    publish(u, at, 8);
    if (marked && !d)
        u->claimed[sid / 64] &= ~(UINT64_C(1) << sid % 64);
    command(u, CMD_CFGI_STE | (uint64_t)sid << 32, 1);
    command(u, CMD_CFGI_CD_ALL | (uint64_t)sid << 32, 0);
}

// ---- domains ----

static uint32_t table_page(struct smmu_domain *d, const struct smmu3 *u, uint64_t *pa)
{
    if (d->bump) { // cleared when the bank was
        if (*d->bump >= d->limit)
            return VX_NO_MEMORY;
        *pa = *d->bump;
        *d->bump += PAGE_SIZE;
        return VX_OK;
    }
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

// The context descriptor: T0SZ, 4 KiB, walks cached if the unit is coherent, no
// TTB1, valid, the output size, AArch64, faults recorded or not, abort, ASET.
static void describe(const struct smmu3 *u, const struct smmu_domain *d, bool record)
{
    uint64_t *cd = words(d->cd);
    uint64_t walks = u->coherent ? (UINT64_C(1) << 8 | UINT64_C(1) << 10 | UINT64_C(3) << 12)
                                 : (UINT64_C(2) << 12);
    cd[1] = d->root;
    cd[3] = MAIR;
    cd[0] = (64 - VA_BITS) | walks | UINT64_C(1) << 30 | UINT64_C(1) << 31 |
            (uint64_t)u->ias_code << 32 | UINT64_C(1) << 41 | (uint64_t)record << 45 |
            UINT64_C(1) << 46 | UINT64_C(1) << 47 | (uint64_t)d->asid << 48;
    publish(u, d->cd, 64);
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
    describe(u, d, true);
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
    if (iova + (uint64_t)n * PAGE_SIZE > UINT64_C(1) << VA_BITS)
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

// ---- reserved ranges ----

static uint32_t map_identity(struct smmu3 *u, struct smmu_domain *d, uint64_t base, uint64_t length,
                             uint32_t flags)
{
    uint64_t pa[STREAM_STEP];
    uint32_t status = VX_OK;
    for (uint64_t done = 0; status == VX_OK && done < length;) {
        uint32_t n = 0;
        for (; n < STREAM_STEP && done + n * (uint64_t)PAGE_SIZE < length; n++)
            pa[n] = base + done + n * (uint64_t)PAGE_SIZE;
        status = map(u, d, base + done, pa, n, flags);
        done += n * (uint64_t)PAGE_SIZE;
    }
    return status;
}

static uint32_t claim(void *self, void *domain, const uint32_t *sids, uint32_t n)
{
    struct smmu3 *u = self;
    uint32_t status = VX_OK;
    for (uint32_t i = 0; status == VX_OK && i < u->ranges; i++) {
        const struct smmu3_reserved *r = &u->range[i];
        bool ours = false;
        for (uint32_t k = 0; k < n; k++)
            ours = ours || sids[k] == r->sid;
        if (ours)
            status = map_identity(u, domain, r->base, r->length, IOMMU_WRITE | r->flags);
    }
    return status;
}

// The table pages below the root that an identity map of the range takes.
static uint64_t tables_for(uint64_t base, uint64_t length)
{
    uint64_t last = base + length - 1;
    return (last >> 30) - (base >> 30) + 1 + (last >> 21) - (base >> 21) + 1;
}

// A bank's bytes: a descriptor, a root and the tables of each reserved id.
static uint64_t bank_bytes(const struct smmu3 *u)
{
    uint64_t pages = (uint64_t)u->reserved_sids * (2 + (u->doorbell ? 2 : 0));
    for (uint32_t i = 0; i < u->ranges; i++)
        pages += tables_for(u->range[i].base, u->range[i].length);
    return pages * PAGE_SIZE;
}

// Fresh reserved domains and descriptors, from this boot's ranges, in a bank no
// entry the unit may use points into.
static uint32_t build_bank(struct smmu3 *u, uint32_t bank)
{
    uint64_t half = u->kept.span[KEPT_BANKS].size / 2;
    uint64_t at = u->kept.span[KEPT_BANKS].address + bank * half, limit = at + half;
    for (uint64_t p = at; p < limit; p += PAGE_SIZE) {
        memset(words(p), 0, PAGE_SIZE);
        publish(u, p, PAGE_SIZE);
    }
    u->bank = bank;
    for (uint32_t i = 0; i < u->reserved_sids; i++) {
        struct smmu_domain d = {
            .asid = (uint16_t)(1 + bank * BANK_ASIDS + i), .bump = &at, .limit = limit};
        uint32_t status = table_page(&d, u, &d.cd);
        if (status == VX_OK)
            status = table_page(&d, u, &d.root);
        if (status == VX_OK)
            status = claim(u, &d, &u->reserved[i].sid, 1);
        if (status == VX_OK && u->doorbell)
            status = map_identity(u, &d, u->doorbell, PAGE_SIZE, IOMMU_WRITE | IOMMU_DEVICE);
        if (status != VX_OK)
            return status;
        describe(u, &d, false); // nothing can quench it, so it records nothing
        u->reserved[i].cd = d.cd;
    }
    return VX_OK;
}

static void invalidate(void *self, void *domain)
{
    command(self, CMD_TLBI_NH_ASID | (uint64_t)((struct smmu_domain *)domain)->asid << 48, 0);
}

static void drain(void *self)
{
    // What is left past the bound is the interrupt's.
    (void)smmu3_interrupt(self);
}

static const struct iommu_ops ops = {
    .prepare = prepare,
    .domain_new = domain_new,
    .domain_free = domain_free,
    .map = map,
    .claim = claim,
    .reserve = reserve,
    .unmap = unmap,
    .set = set,
    .invalidate = invalidate,
    .flush = flush,
    .flushed = flushed,
    .drain = drain,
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

// A storm: this many interrupts in a second, or this many in a row that found
// no event and no error.
#define STORM_INTERRUPTS 1000u
#define STORM_EMPTY 100u
#define STORM_WINDOW_NS UINT64_C(1000000000)

// Under events. *any: whether there was an event or an error. True if events
// are left.
static bool events_take(struct smmu3 *u, bool *any)
{
    uint32_t mask = (2u << EVENTQ_LOG2) - 1;
    uint32_t prod = rd(u, R_EVENTQ_PROD);
    *any = (prod ^ u->event_cons) & mask;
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
    uint32_t active = rd(u, R_GERROR) ^ rd(u, R_GERRORN);
    *any = *any || active;
    uint32_t others = active & ~(GERROR_CMDQ | GERROR_SFM);
    if (others) {
        LOCKED(&u->unit->lock);
        wr(u, R_GERRORN, rd(u, R_GERRORN) ^ others);
    }
    return (prod ^ u->event_cons) & mask;
}

bool smmu3_interrupt(struct smmu3 *u)
{
    LOCKED(&u->events);
    bool any;
    return events_take(u, &any);
}

bool smmu3_line_interrupt(struct smmu3 *u, bool *left)
{
    LOCKED(&u->events);
    bool any;
    *left = events_take(u, &any);
    uint64_t now = machine_now();
    if (now - u->window >= STORM_WINDOW_NS) {
        u->window = now;
        u->in_window = 0;
    }
    u->in_window++;
    u->empty = any ? 0 : u->empty + 1;
    if (u->stormed || (u->in_window <= STORM_INTERRUPTS && u->empty < STORM_EMPTY))
        return false;
    u->stormed = true;
    return true;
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

static uint64_t rd64(struct smmu3 *u, uint32_t at)
{
    uint64_t low = rd(u, at);
    return low | (uint64_t)rd(u, at + 4) << 32;
}

static unsigned order_of(uint64_t bytes)
{
    unsigned order = 0;
    while (((uint64_t)PAGE_SIZE << order) < bytes && order <= FRAME_ORDER_MAX)
        order++;
    return order;
}

// What the unit can do, and what its table is to look like. False if it cannot
// be driven.
static bool features(struct smmu3 *u, uint32_t max_sid, uint64_t top)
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
        (idr1 >> 21 & 31) < CMDQ_LOG2 || (idr1 >> 16 & 31) < EVENTQ_LOG2 || top >> u->oas_bits)
        return false;
    uint32_t bits = 0;
    while (bits < 32 && max_sid >> bits)
        bits++;
    if (u->two_level && bits <= SPLIT)
        bits = SPLIT + 1 > u->sid_bits ? u->sid_bits : SPLIT + 1;
    if (u->two_level && u->sid_bits <= SPLIT)
        u->two_level = false;
    u->sid_bits = bits ? bits : 1;
    return true;
}

static size_t table_bytes(const struct smmu3 *u)
{
    return u->two_level ? (size_t)8 << (u->sid_bits - SPLIT)
                        : (size_t)(STE_WORDS * 8) << u->sid_bits;
}

static uint32_t table_config(const struct smmu3 *u)
{
    return u->sid_bits | (u->two_level ? (uint32_t)SPLIT << 6 | 1u << 16 : 0);
}

static uint64_t table_base(uint64_t table)
{
    return table | UINT64_C(1) << 62;
}

// The kept parts' sizes, each a power of two of pages and aligned to it; false
// if one is past what is allocated in one piece.
static bool layout(const struct smmu3 *u, uint64_t size[KEPT_PARTS])
{
    if (u->sid_bits > KEPT_SID_BITS)
        return false;
    size[KEPT_HEADER] = PAGE_SIZE;
    size[KEPT_TABLE] = (uint64_t)PAGE_SIZE << order_of(table_bytes(u));
    size[KEPT_TABLES] = u->two_level ? (uint64_t)PAGE_SIZE << L2_ORDER << (u->sid_bits - SPLIT) : 0;
    size[KEPT_BANKS] = (uint64_t)PAGE_SIZE << order_of(2 * bank_bytes(u));
    for (unsigned k = 0; k < KEPT_PARTS; k++)
        if (size[k] && order_of(size[k]) > FRAME_ORDER_MAX)
            return false;
    return true;
}

static bool laid_out(const struct boot_kept *k, const uint64_t size[KEPT_PARTS])
{
    for (unsigned i = 0; i < KEPT_PARTS; i++)
        if (k->span[i].size != size[i] || (size[i] && k->span[i].address % size[i]))
            return false;
    return true;
}

static void kept_free(struct smmu3 *u)
{
    for (unsigned k = 0; k < KEPT_PARTS; k++)
        if (u->kept.span[k].size)
            frame_free(u->kept.span[k].address, order_of(u->kept.span[k].size));
    u->kept = (struct boot_kept){};
}

// Kept memory for a unit found off: what BootInfo names, if it is the right
// shape, else new.
static uint32_t kept_take(struct smmu3 *u, const struct boot_kept *named, bool *made)
{
    uint64_t size[KEPT_PARTS];
    if (!layout(u, size))
        return VX_UNSUPPORTED;
    *made = !(named && laid_out(named, size));
    if (!*made) {
        u->kept = *named;
        return VX_OK;
    }
    u->kept = (struct boot_kept){.unit = u->base};
    for (unsigned k = 0; k < KEPT_PARTS; k++) {
        if (!size[k])
            continue;
        uint64_t pa = frame_alloc(order_of(size[k]));
        if (!pa) {
            kept_free(u);
            return VX_NO_MEMORY;
        }
        u->kept.span[k] = (struct boot_span){pa, size[k]};
    }
    return VX_OK;
}

static struct kept_header *header_of(const struct smmu3 *u)
{
    return (struct kept_header *)words(u->kept.span[KEPT_HEADER].address);
}

// Nothing will adopt the unit. By anyone, at any time.
static void header_destroy(struct smmu3 *u)
{
    header_of(u)->magic = 0;
    publish(u, u->kept.span[KEPT_HEADER].address, sizeof(struct kept_header));
}

static void header_write(struct smmu3 *u)
{
    struct kept_header h = {.magic = KEPT_MAGIC,
                            .unit = u->base,
                            .strtab_base = table_base(u->strtab),
                            .strtab_cfg = table_config(u),
                            .bank = u->bank};
    memcpy(h.span, u->kept.span, sizeof h.span);
    h.crc = kbase_crc32c(&h, offsetof(struct kept_header, crc));
    // The magic last, so that half a header is none.
    h.magic = 0;
    *header_of(u) = h;
    publish(u, u->kept.span[KEPT_HEADER].address, sizeof h);
    header_of(u)->magic = KEPT_MAGIC;
    publish(u, u->kept.span[KEPT_HEADER].address, sizeof h);
}

static bool synced(struct smmu3 *u)
{
    uint64_t end = machine_now() + POLL_NS;
    while (consumed(u) != u->prod) {
        command_error(u);
        if (machine_now() > end)
            return false;
        machine_spin();
    }
    return true;
}

static bool queues_new(struct smmu3 *u)
{
    u->cmdq = frame_alloc(0);
    u->eventq = frame_alloc(0);
    if (!u->cmdq || !u->eventq)
        return false;
    // Nothing of the queue's is left dirty in a cache to be written over an
    // event.
    publish(u, u->eventq, PAGE_SIZE);
    return true;
}

static void queues_free(struct smmu3 *u)
{
    if (u->cmdq)
        frame_free(u->cmdq, 0);
    if (u->eventq)
        frame_free(u->eventq, 0);
}

// With both queues disabled: their bases and indices.
static void queues_point(struct smmu3 *u)
{
    u->io->write64(u->ctx, R_CMDQ_BASE, u->cmdq | UINT64_C(1) << 62 | CMDQ_LOG2);
    wr(u, R_CMDQ_PROD, 0);
    wr(u, R_CMDQ_CONS, 0);
    u->io->write64(u->ctx, R_EVENTQ_BASE, u->eventq | UINT64_C(1) << 62 | EVENTQ_LOG2);
    wr(u, R_EVENTQ_PROD, 0);
    wr(u, R_EVENTQ_CONS, 0);
}

// With IRQ_CTRL clear. No message address is left from reset, firmware or a
// kernel before: the unit would write there.
static bool interrupts_on(struct smmu3 *u)
{
    if (rd(u, R_IDR0) & IDR0_MSI) {
        u->io->write64(u->ctx, R_GERROR_IRQ_CFG0, 0);
        u->io->write64(u->ctx, R_EVENTQ_IRQ_CFG0, 0);
    }
    wr(u, R_IRQ_CTRL, 1u | 1u << 2);
    return poll_for(u, R_IRQ_CTRLACK, UINT32_MAX, 1u | 1u << 2);
}

static uint32_t bring_up(struct smmu3 *u, const struct boot_kept *named, bool *made)
{
    size_t bytes = table_bytes(u);
    if (u->ranges) {
        uint32_t status = kept_take(u, named, made);
        if (status != VX_OK)
            return status;
        u->strtab = u->kept.span[KEPT_TABLE].address;
    } else {
        u->strtab_order = order_of(bytes);
        if (u->strtab_order > FRAME_ORDER_MAX)
            return VX_UNSUPPORTED;
        u->strtab = frame_alloc(u->strtab_order);
        if (!u->strtab)
            return VX_NO_MEMORY;
    }
    if (!queues_new(u))
        return VX_NO_MEMORY;
    if (!set_cr0(u, 0))
        return VX_TIMED_OUT;
    wr(u, R_IRQ_CTRL, 0);
    if (!poll_for(u, R_IRQ_CTRLACK, UINT32_MAX, 0))
        return VX_TIMED_OUT;
    // With a reserved range, what firmware left a bypassing unit doing goes on
    // until the entries say otherwise: no reserved stream ever aborts.
    if (!u->ranges && !abort_all(u))
        return VX_TIMED_OUT;
    wr(u, R_GERRORN, rd(u, R_GERROR)); // no old error stays active
    if (u->ranges) {
        header_destroy(u); // the memory may be a kernel's before
        uint32_t status = build_bank(u, 0);
        if (status != VX_OK)
            return status;
        if (u->two_level) {
            for (uint32_t i = 0; i < 1u << (u->sid_bits - SPLIT); i++) {
                uint64_t table =
                    u->kept.span[KEPT_TABLES].address + (uint64_t)i * (PAGE_SIZE << L2_ORDER);
                fill(u, table, L2_ENTRIES);
                words(u->strtab)[i] = table | (SPLIT + 1);
            }
            publish(u, u->strtab, bytes);
        } else {
            fill(u, u->strtab, 1u << u->sid_bits);
        }
        for (uint32_t i = 0; i < u->reserved_sids; i++) {
            uint64_t at = entry_at(u, u->reserved[i].sid);
            words(at)[0] = STE_VALID | STE_S1 | u->reserved[i].cd;
            publish(u, at, 8);
        }
    } else if (u->two_level) {
        memset(words(u->strtab), 0, bytes);
        publish(u, u->strtab, bytes);
    } else {
        fill(u, u->strtab, 1u << u->sid_bits);
    }
    // Tables and queues write-back inner shareable where the unit is coherent.
    uint32_t cached = u->coherent ? 1u | 1u << 2 | 3u << 4 : 2u << 4;
    wr(u, R_CR1, cached | cached << 6);
    // Private TLB maintenance. Unclaimed ids are not recorded: nothing could
    // quench one.
    wr(u, R_CR2, 1u << 2);
    u->io->write64(u->ctx, R_STRTAB_BASE, table_base(u->strtab));
    wr(u, R_STRTAB_BASE_CFG, table_config(u));
    queues_point(u);
    if (!set_cr0(u, CR0_CMDQEN))
        return VX_TIMED_OUT;
    command(u, CMD_CFGI_ALL, 31);
    command(u, CMD_TLBI_NSNH_ALL, 0);
    sync_command(u);
    if (!synced(u))
        return VX_TIMED_OUT;
    if (!set_cr0(u, CR0_CMDQEN | CR0_EVENTQEN))
        return VX_TIMED_OUT;
    uint32_t checked = rd(u, R_IDR0) & IDR0_ATS ? CR0_ATSCHK : 0;
    if (!interrupts_on(u) || !set_cr0(u, CR0_CMDQEN | CR0_EVENTQEN | CR0_SMMUEN | checked))
        return VX_TIMED_OUT;
    if (u->ranges)
        header_write(u); // last: a death before it leaves nothing to adopt
    return VX_OK;
}

// A unit firmware left enabled, with nothing behind it that must go on
// reaching memory: aborting, off, then as one found off. Its tables and queues
// are not written. GBPA first, so that there is no instant at which a disabled
// unit lets anything by.
static uint32_t take_over(struct smmu3 *u)
{
    if (!abort_all(u) || !set_cr0(u, 0))
        return VX_TIMED_OUT;
    bool made = false; // no range, so nothing kept
    uint32_t status = bring_up(u, nullptr, &made);
    u->taken = status == VX_OK;
    return status;
}

// Whether the dead kernel's header and first level are what this kernel would
// have written for this unit.
static bool adoptable(struct smmu3 *u, const struct boot_kept *k, uint32_t *bank)
{
    uint64_t size[KEPT_PARTS];
    if (!u->ranges || !k || k->unit != u->base || !layout(u, size) || !laid_out(k, size))
        return false;
    u->kept = *k;
    struct kept_header h = *header_of(u);
    if (h.magic != KEPT_MAGIC || h.crc != kbase_crc32c(&h, offsetof(struct kept_header, crc)) ||
        h.unit != u->base || h.bank > 1 || memcmp(h.span, k->span, sizeof h.span) != 0)
        return false;
    u->strtab = k->span[KEPT_TABLE].address;
    if (h.strtab_base != table_base(u->strtab) || h.strtab_cfg != table_config(u) ||
        rd64(u, R_STRTAB_BASE) != h.strtab_base || rd(u, R_STRTAB_BASE_CFG) != h.strtab_cfg)
        return false;
    for (uint32_t i = 0; u->two_level && i < 1u << (u->sid_bits - SPLIT); i++) {
        uint64_t table = k->span[KEPT_TABLES].address + (uint64_t)i * (PAGE_SIZE << L2_ORDER);
        if (words(u->strtab)[i] != (table | (SPLIT + 1)))
            return false;
    }
    *bank = h.bank;
    return true;
}

// One reserved id's entry, over whatever the dead kernel left: by one store if
// the rest of it is right, else through abort.
static bool adopt_reserved(struct smmu3 *u, uint32_t sid, uint64_t cd)
{
    uint64_t at = entry_at(u, sid);
    uint64_t *e = words(at);
    uint64_t want[STE_WORDS] = {};
    rest_of(u, want);
    bool right = (e[0] & STE_VALID) && !memcmp(e + 1, want + 1, sizeof want - sizeof want[0]);
    if (!right) {
        e[0] = STE_VALID;
        publish(u, at, 8);
        command(u, CMD_CFGI_STE | (uint64_t)sid << 32, 1);
        sync_command(u);
        if (!synced(u))
            return false;
        rest_of(u, e);
        publish(u, at, STE_WORDS * 8);
        command(u, CMD_CFGI_STE | (uint64_t)sid << 32, 1);
        sync_command(u);
        if (!synced(u))
            return false;
    }
    e[0] = STE_VALID | STE_S1 | cd;
    publish(u, at, 8);
    return true;
}

// Every other entry of [first, first + count) of one table: abort, whole.
static void adopt_aborts(struct smmu3 *u, uint64_t table, uint32_t first, uint32_t count)
{
    for (uint32_t i = 0; i < count; i++)
        if (!reserved_of(u, first + i))
            words(table + i * STE_WORDS * 8)[0] = STE_VALID;
    publish(u, table, (size_t)count * STE_WORDS * 8);
    for (uint32_t i = 0; i < count; i++)
        if (!reserved_of(u, first + i))
            rest_of(u, words(table + i * STE_WORDS * 8));
    publish(u, table, (size_t)count * STE_WORDS * 8);
}

// D3: the unit goes on translating for its reserved streams throughout.
static uint32_t adopt(struct smmu3 *u, const struct boot_kept *named)
{
    uint32_t bank;
    if (!adoptable(u, named, &bank))
        return VX_UNSUPPORTED; // left as found
    if (!queues_new(u))
        return VX_NO_MEMORY;
    uint32_t on = rd(u, R_CR0) & (CR0_SMMUEN | CR0_ATSCHK);
    if (!set_cr0(u, on))
        return VX_TIMED_OUT;
    wr(u, R_IRQ_CTRL, 0);
    if (!poll_for(u, R_IRQ_CTRLACK, UINT32_MAX, 0))
        return VX_TIMED_OUT;
    wr(u, R_GERRORN, rd(u, R_GERROR));
    queues_point(u);
    if (!set_cr0(u, on | CR0_CMDQEN))
        return VX_TIMED_OUT;
    // The live bank is not written until nothing points into it, so a death up
    // to here leaves the unit as adoptable as it was.
    uint32_t status = build_bank(u, bank ^ 1);
    if (status != VX_OK)
        return status;
    header_destroy(u);
    for (uint32_t i = 0; i < u->reserved_sids; i++)
        if (!adopt_reserved(u, u->reserved[i].sid, u->reserved[i].cd))
            return VX_TIMED_OUT;
    if (u->two_level) {
        for (uint32_t i = 0; i < 1u << (u->sid_bits - SPLIT); i++)
            adopt_aborts(u,
                         u->kept.span[KEPT_TABLES].address + (uint64_t)i * (PAGE_SIZE << L2_ORDER),
                         i << SPLIT, L2_ENTRIES);
    } else {
        adopt_aborts(u, u->strtab, 0, 1u << u->sid_bits);
    }
    command(u, CMD_CFGI_ALL, 31);
    command(u, CMD_TLBI_NSNH_ALL, 0);
    sync_command(u);
    if (!synced(u))
        return VX_TIMED_OUT;
    header_write(u);
    if (!set_cr0(u, on | CR0_CMDQEN | CR0_EVENTQEN) || !interrupts_on(u))
        return VX_TIMED_OUT;
    u->adopted = true;
    return VX_OK;
}

// The ranges and the ids they name. False past what is held.
static bool take_ranges(struct smmu3 *u, const struct smmu3_config *c)
{
    if (c->reserved_count > IOMMU_RESERVED)
        return false;
    for (uint32_t i = 0; i < c->reserved_count; i++) {
        u->range[u->ranges++] = c->reserved[i];
        if (!reserved_of(u, c->reserved[i].sid))
            u->reserved[u->reserved_sids++].sid = c->reserved[i].sid;
    }
    return true;
}

uint32_t smmu3_start(const struct smmu3_io *io, void *ctx, const struct smmu3_config *c,
                     struct smmu3 **out)
{
    struct smmu3 *u = nullptr;
    for (unsigned i = 0; !u && i < UNITS; i++)
        if (!smmus[i].used)
            u = &smmus[i];
    if (!u)
        return VX_LIMIT;
    memset(u, 0, sizeof *u);
    u->events.rank = RANK_EVENTS;
    u->io = io;
    u->ctx = ctx;
    u->used = true;
    u->base = c->base;
    u->doorbell = c->doorbell;
    bool enabled = rd(u, R_CR0) & CR0_SMMUEN;
    bool ranged = c->ranged || c->reserved_count;
    bool made = false;
    uint32_t status;
    if (!take_ranges(u, c)) {
        status = VX_LIMIT;
    } else if (!features(u, c->max_sid, c->top)) {
        status = VX_UNSUPPORTED;
        if (!enabled && !c->reserved_count)
            (void)abort_all(u);
    } else if (enabled && c->take_over && !ranged) {
        status = take_over(u);
    } else if (enabled) {
        status = adopt(u, c->kept);
    } else {
        status = bring_up(u, c->kept, &made);
    }
    if (status == VX_OK)
        status = iommu_add_unit(&ops, u, true, u->coherent, u->oas_bits, &u->unit);
    if (status != VX_OK) {
        if (!enabled || !ranged) {
            // Aborting first: a unit that cannot be made to abort is not
            // disabled if it was found enabled.
            bool aborting = u->ranges || abort_all(u);
            bool off = (aborting || !enabled) && set_cr0(u, 0);
            if (off) {
                wr(u, R_IRQ_CTRL, 0); // nor a message of its errors
                if (made)
                    kept_free(u);
                if (!u->ranges && u->strtab)
                    frame_free(u->strtab, u->strtab_order);
                queues_free(u);
            }
            strayed = strayed || !off;
        } else if (u->cmdq) {
            // Adoption gave up part way: the unit stays enabled over its kept
            // memory, and reads no queue of this kernel's.
            if (set_cr0(u, rd(u, R_CR0) & (CR0_SMMUEN | CR0_ATSCHK)))
                queues_free(u);
            else
                strayed = true;
        }
        u->used = false;
        return status;
    }
    for (uint32_t i = 0; i < u->ranges; i++)
        (void)iommu_reserve_range(u->unit, u->range[i].base, u->range[i].length);
    *out = u;
    return VX_OK;
}

struct iommu_unit *smmu3_unit(struct smmu3 *u)
{
    return u->unit;
}

bool smmu3_strayed(void)
{
    return strayed;
}

bool smmu3_adopted(const struct smmu3 *u)
{
    return u->adopted;
}

bool smmu3_taken(const struct smmu3 *u)
{
    return u->taken;
}

bool smmu3_kept(const struct smmu3 *u, struct boot_kept *out)
{
    if (!u->ranges)
        return false;
    *out = u->kept;
    return true;
}

// ---- the stop (M04-2 §4.8): no locks, no memory allocated, bounded polls ----

// What is queued has been taken. No machine_spin, as for poll_alone.
static bool drained_alone(struct smmu3 *u)
{
    uint64_t end = machine_now() + POLL_NS;
    while (consumed(u) != u->prod) {
        command_error(u);
        if (machine_now() > end)
            return false;
    }
    return true;
}

// Leaves a unit with reserved ids translating for them alone. 0 not done in
// time (the unit is to be cut off), 1 done, -1 it would not stop a queue.
static int park(struct smmu3 *u)
{
    // The indices are the registers': the core that kept them may have been
    // stopped between the two.
    u->prod = (UINT64_C(4) << CMDQ_LOG2) + rd(u, R_CMDQ_PROD);
    u->floor = 0;
    command_error(u);
    if (!drained_alone(u))
        return 0;
    for (uint32_t i = 0; i < sizeof u->claimed / sizeof *u->claimed; i++) {
        for (uint64_t bits = u->claimed[i]; bits; bits &= bits - 1) {
            uint32_t sid = i * 64 + (uint32_t)__builtin_ctzll(bits);
            uint64_t at = entry_at(u, sid);
            words(at)[0] = unclaimed(u, sid);
            publish(u, at, 8);
        }
    }
    command(u, CMD_CFGI_ALL, 31);
    command(u, CMD_TLBI_NSNH_ALL, 0);
    sync_command(u);
    if (!drained_alone(u))
        return 0;
    uint32_t on = rd(u, R_CR0) & (CR0_SMMUEN | CR0_ATSCHK);
    wr(u, R_CR0, on);
    if (!poll_alone(u, R_CR0ACK, UINT32_MAX, on))
        return -1;
    wr(u, R_IRQ_CTRL, 0);
    return poll_alone(u, R_IRQ_CTRLACK, UINT32_MAX, 0) ? 1 : -1;
}

bool smmu3_stop(struct smmu3 *u)
{
    if (u->ranges) {
        int parked = u->unit->wedged ? 0 : park(u);
        if (parked)
            return parked > 0;
        header_destroy(u);
    }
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
    strayed = false;
}
