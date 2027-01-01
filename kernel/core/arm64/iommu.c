// SPDX-License-Identifier: BSD-2-Clause
// The IOMMU units firmware describes (M04-2 §4.1): found in the IORT, their
// registers kept from everyone, brought up or adopted, and their interrupts
// taken by the kernel.
#include <acpi/acpi.h>
#include <handoff/warm.h>
#include <kbase/frame.h>
#include <kbase/iommu.h>
#include <kbase/machine.h>
#include <kbase/smmu3.h>
#include <kbase/window.h>
#include <kernel/cpu.h>
#include <kernel/kmap.h>
#include <kernel/log.h>
#include <kernel/machine.h>
#include <rt/panic.h>
#include <rt/string.h>

#include "its.h"
#include "platform.h"

#define POLL_NS UINT64_C(10000000)
static_assert(IORT_NAMED <= 32 && IORT_MAPS <= 32); // kbase/iommu.c's ROUTES
#define STORM_POLL_NS UINT64_C(100000000)
#define INPUT_LIMIT (UINT64_C(1) << 39) // what a unit's translations take

static struct found {
    struct smmu3 *unit; // null if it was not brought up
    volatile uint8_t *regs;
    uint32_t event, error; // wired interrupts, 0 if none
} found[IORT_SMMUS];
static uint32_t n_found;
static struct iort iort;
static int message_test = -1;
static uint64_t polling; // how often the units are polled, 0 if not
// What BootInfo named, then what this kernel made: the next one is given all of
// it, adopted or not.
static struct boot_kept kept[BOOTINFO_KEPT];
static uint32_t kepts;

static uint32_t reg_read(void *ctx, uint32_t at)
{
    return *(volatile uint32_t *)(((struct found *)ctx)->regs + at);
}

static void reg_write(void *ctx, uint32_t at, uint32_t value)
{
    *(volatile uint32_t *)(((struct found *)ctx)->regs + at) = value;
}

static void reg_write64(void *ctx, uint32_t at, uint64_t value)
{
    *(volatile uint64_t *)(((struct found *)ctx)->regs + at) = value;
}

static const struct smmu3_io io = {reg_read, reg_write, reg_write64};

// A unit nobody drives: what is behind it gets no stream.
static struct iommu_unit *down(void)
{
    struct iommu_unit *u;
    if (iommu_add_unit(nullptr, nullptr, false, false, 0, &u) != VX_OK)
        panic("iommu: more units than the tables hold");
    return u;
}

// Firmware says where the registers are; they are written only if that can be
// a device's: aligned, within 48 bits, and clear of all memory.
static bool registers_at(const struct bootinfo *info, uint64_t base, uint64_t size)
{
    // An SMMU's registers start on a page of the 64 KiB they are laid out in.
    if (base % 0x10000 || !size || base >= UINT64_C(1) << 48 || size > (UINT64_C(1) << 48) - base)
        return false;
    const struct memory_range *r = machine_phys(info->ranges);
    for (uint32_t i = 0; i < info->range_count; i++) {
        bool ram = r[i].kind == MEMORY_FREE || r[i].kind == MEMORY_KERNEL ||
                   r[i].kind == MEMORY_BOOTFS || r[i].kind == MEMORY_ACPI_RECLAIM ||
                   r[i].kind == MEMORY_ACPI_NVS || r[i].kind == MEMORY_KEPT;
        if (ram && base < r[i].base + r[i].size && r[i].base < base + size)
            return false;
    }
    return true;
}

// The shortest anyone has asked for.
static void poll_every(uint64_t ns)
{
    if (!polling || ns < polling)
        machine_poll_every(polling = ns);
}

static void serve(uint32_t i)
{
    // Left over at the bound: the tick comes back for it.
    if (smmu3_interrupt(found[i].unit))
        poll_every(POLL_NS);
}

// One of the unit's lines. A storm masks both, for good: the queue is polled.
static void serve_line(uint32_t i)
{
    struct found *f = &found[i];
    bool left;
    if (smmu3_line_interrupt(f->unit, &left)) {
        if (f->event)
            machine_line_mask(f->event, true);
        if (f->error)
            machine_line_mask(f->error, true);
        poll_every(STORM_POLL_NS);
        klog("vectra: smmu at %llx: its interrupts storm: masked, and polled instead\n",
             (unsigned long long)iort.smmu[i].base);
    }
    if (left)
        poll_every(POLL_NS);
}

static struct boot_kept *kept_for(uint64_t base)
{
    for (uint32_t i = 0; i < kepts; i++)
        if (kept[i].unit == base)
            return &kept[i];
    return nullptr;
}

#if VX_DEBUG
// Whether the command line has the word.
static bool command_word(const struct bootinfo *info, const char *word)
{
    const char *line = machine_phys(info->command_line.address);
    size_t n = info->command_line.size, length = strlen(word);
    for (size_t at = 0; at + length <= n; at++)
        if (memcmp(line + at, word, length) == 0 && (!at || line[at - 1] == ' ') &&
            (at + length == n || line[at + length] == ' ' || line[at + length] == '\n' ||
             !line[at + length]))
            return true;
    return false;
}

// Debug builds only: `test.takeover` leaves each unit as the board's firmware
// leaves its PCIe one, and lets it be taken over: enabled, every id bypassing,
// and here with a command it would not take, unacknowledged. The memory is
// never freed, as firmware's is nobody's.
#define TEST_SID_BITS 10
#define TEST_TABLE_ORDER 4 // 1024 entries of 64 bytes
static void test_left_enabled(struct found *f)
{
    uint64_t table = frame_alloc(TEST_TABLE_ORDER), cmdq = frame_alloc(0), eventq = frame_alloc(0);
    if (!table || !cmdq || !eventq || reg_read(f, 0x20) & 1)
        panic("test.takeover: the unit cannot be left enabled");
    uint64_t *e = machine_phys(table);
    for (uint32_t i = 0; i < 1u << TEST_SID_BITS; i++) {
        e[i * 8] = 1 | 4 << 1; // valid, bypass
        e[i * 8 + 1] = UINT64_C(1) << 44;
    }
    ((uint64_t *)machine_phys(cmdq))[0] = 0xff; // no such command
    machine_dma_barrier();
    reg_write64(f, 0x80, table);
    reg_write(f, 0x88, TEST_SID_BITS);
    reg_write64(f, 0x90, cmdq | 8);
    reg_write(f, 0x98, 0);
    reg_write(f, 0x9c, 0);
    reg_write64(f, 0xa0, eventq | 7);
    reg_write(f, 0x100a8, 0);
    reg_write(f, 0x100ac, 0);
    reg_write(f, 0x20, 1u << 3 | 1u << 2 | 1u); // CMDQEN, EVENTQEN, SMMUEN
    uint64_t end = machine_now() + UINT64_C(100000000);
    while (reg_read(f, 0x24) != (1u << 3 | 1u << 2 | 1u)) {
        if (machine_now() > end)
            panic("test.takeover: the unit did not enable");
        machine_spin();
    }
    reg_write(f, 0x98, 1);
    while (!((reg_read(f, 0x60) ^ reg_read(f, 0x64)) & 1)) {
        if (machine_now() > end)
            panic("test.takeover: no command error");
        machine_spin();
    }
    klog("vectra: test: the SMMU is left enabled, a command error pending\n");
}
#endif

// What firmware's memory map says of an address, for the log.
static const char *memory_at(const struct bootinfo *info, uint64_t address)
{
    const struct memory_range *r = machine_phys(info->ranges);
    for (uint32_t i = 0; i < info->range_count; i++) {
        if (address < r[i].base || address - r[i].base >= r[i].size)
            continue;
        switch (r[i].kind) {
        case MEMORY_FREE:
            return "free memory";
        case MEMORY_RESERVED:
            return "reserved memory";
        case MEMORY_FIRMWARE_RUNTIME:
            return "firmware runtime memory";
        case MEMORY_KEPT:
            return "kept memory";
        default:
            return "other memory";
        }
    }
    return "no memory";
}

// Where a unit found enabled reads and writes. Firmware's boot services data is
// free memory to the kernel, so nothing says these are still what they were.
static void report_enabled(const struct bootinfo *info, struct found *f, uint64_t base)
{
    if (!(reg_read(f, 0x20) & 1))
        return;
    static const struct {
        const char *name;
        uint32_t at;
    } bases[] = {{"stream table", 0x80}, {"command queue", 0x90}, {"event queue", 0xa0}};
    for (unsigned i = 0; i < 3; i++) {
        uint64_t value = reg_read(f, bases[i].at) | (uint64_t)reg_read(f, bases[i].at + 4) << 32;
        // The table's address is from bit 6; a queue's from bit 5, its size below.
        uint64_t address = value & UINT64_C(0x000fffffffffffe0) & ~(i ? 0 : UINT64_C(0x3f));
        klog("vectra: smmu at %llx was left enabled: %s at %llx, in %s\n", (unsigned long long)base,
             bases[i].name, (unsigned long long)address, memory_at(info, address));
    }
}

#if VX_DEBUG
// Debug builds only: `test.rmr=<sid>,<sid>...` in hexadecimal gives each id a
// reserved range, which QEMU's IORT never does. The range is where no memory
// is: a release kernel takes reserved ranges from firmware alone.
#define TEST_RMR_BASE UINT64_C(0x100000)
#define TEST_RMR_LENGTH UINT64_C(0x10000)

static void test_reserved(const struct bootinfo *info)
{
    static const char word[] = "test.rmr=";
    const char *line = machine_phys(info->command_line.address);
    size_t n = info->command_line.size, at = 0;
    while (at + sizeof word - 1 <= n &&
           (memcmp(line + at, word, sizeof word - 1) != 0 || (at && line[at - 1] != ' ')))
        at++;
    if (at + sizeof word - 1 > n)
        return;
    at += sizeof word - 1;
    while (at < n && line[at] != ' ') {
        uint32_t sid = 0;
        for (; at < n && line[at] != ',' && line[at] != ' '; at++) {
            unsigned c = (unsigned char)line[at];
            unsigned digit = c - '0' <= 9 ? c - '0' : c - 'a' <= 5 ? c - 'a' + 10 : 16;
            if (digit == 16 || sid >> 20)
                return;
            sid = sid << 4 | digit;
        }
        at += at < n && line[at] == ',';
        for (uint32_t i = 0; i < iort.maps; i++) {
            const struct iort_map *m = &iort.map[i];
            if (sid < m->sid || sid - m->sid >= m->count || iort.reserveds == IORT_RESERVED)
                continue;
            iort.reserved[iort.reserveds++] = (struct iort_reserved){
                .base = TEST_RMR_BASE, .length = TEST_RMR_LENGTH, .sid = sid, .smmu = m->smmu};
            if (sid > iort.smmu[m->smmu].max_sid)
                iort.smmu[m->smmu].max_sid = sid;
            klog("vectra: test: stream %x is given a reserved range\n", sid);
            break;
        }
    }
}
#endif

// The unit's reserved ranges into out, IORT_RESERVED of them at most, and how
// far they reach. False if one cannot be mapped.
static bool reserved_for(const struct bootinfo *info, uint32_t unit, struct smmu3_reserved *out,
                         uint32_t *n, uint64_t *top)
{
    *n = 0;
    for (uint32_t i = 0; i < iort.reserveds; i++) {
        const struct iort_reserved *r = &iort.reserved[i];
        if (r->smmu != unit)
            continue;
        uint64_t base = r->base, length = r->length;
        if (base >= INPUT_LIMIT || length > INPUT_LIMIT - base)
            return false;
        if (!reserved_sound(machine_phys(info->ranges), info->range_count, INPUT_LIMIT, &base,
                            &length)) {
            klog("vectra: smmu: the reserved range at %llx is ignored\n",
                 (unsigned long long)r->base);
            continue;
        }
        out[(*n)++] = (struct smmu3_reserved){.base = base,
                                              .length = length,
                                              .sid = r->sid,
                                              .flags = r->attributes <= 3   ? IOMMU_DEVICE
                                                       : r->attributes == 4 ? IOMMU_UNCACHED
                                                                            : 0};
        if (base + length > *top)
            *top = base + length;
    }
    return true;
}

static struct iommu_unit *start(const struct bootinfo *info, uint32_t i, uint64_t top)
{
    const struct iort_smmu *s = &iort.smmu[i];
    struct found *f = &found[i];
    const char *why = nullptr;
    bool sound = registers_at(info, s->base, s->span);
    if (sound)
        window_forbid(s->base, s->span); // whether or not it is driven
    if (!sound) {
        why = "is not where registers can be";
    } else if (s->older) {
        why = "is older than SMMUv3";
    } else if (s->reserved_unread) {
        why = "has reserved ranges that were not read: left as it is";
    } else if (!kmap_device(s->base, SMMU3_REGS_BYTES)) {
        why = "cannot be mapped";
    } else {
        f->regs = (volatile uint8_t *)machine_phys(s->base);
        static struct smmu3_reserved reserved[IORT_RESERVED];
        struct smmu3_config config = {
            .base = s->base, .max_sid = s->max_sid, .top = top, .reserved = reserved};
        config.doorbell = its_doorbell();
        config.ranged = s->reserved;
        config.take_over =
            platform_takes_over(machine_phys(info->iort.address), (size_t)info->iort.size, s->base);
#if VX_DEBUG
        if (command_word(info, "test.takeover")) {
            config.take_over = true;
            test_left_enabled(f);
        }
#endif
        report_enabled(info, f, s->base);
        const struct boot_kept *named = kept_for(s->base);
        if (named && kept_sound(machine_phys(info->ranges), info->range_count, named))
            config.kept = named;
        uint32_t status = VX_UNSUPPORTED;
        if (reserved_for(info, i, reserved, &config.reserved_count, &config.top))
            status = smmu3_start(&io, f, &config, &f->unit);
        if (status != VX_OK)
            why = status == VX_TIMED_OUT ? "did not answer" : "was refused";
    }
    if (why) {
        klog("vectra: smmu at %llx %s\n", (unsigned long long)s->base, why);
        return down();
    }
    f->event = s->event_gsiv;
    f->error = s->gerror_gsiv;
    bool wired = f->event && machine_kernel_line(f->event);
    wired = f->error && machine_kernel_line(f->error) && wired;
    if (!wired)
        poll_every(POLL_NS);
    serve(i); // what arrived before its line was taken makes no edge
    struct boot_kept made;
    if (smmu3_kept(f->unit, &made)) {
        struct boot_kept *at = kept_for(s->base);
        if (!at && kepts < BOOTINFO_KEPT)
            at = &kept[kepts++];
        // There is room: a record for each unit an IORT can name.
        if (at)
            *at = made;
    }
    klog("vectra: smmu at %llx is %s\n", (unsigned long long)s->base,
         smmu3_adopted(f->unit) ? "adopted"
         : smmu3_taken(f->unit) ? "taken over"
                                : "up");
    return smmu3_unit(f->unit);
}

const struct boot_kept *machine_iommu_kept(uint32_t *n)
{
    *n = kepts;
    return kept;
}

bool machine_iommu_stop(void)
{
    // A unit that is not driven is as firmware or its failed start left it: it
    // keeps to memory no kernel is given, but for one that would not stop.
    bool all = !smmu3_strayed();
    for (uint32_t i = 0; i < n_found; i++) {
        if (found[i].unit)
            all = smmu3_stop(found[i].unit) && all;
    }
    return all;
}

void machine_iommu_interrupt(uint32_t number)
{
    // Number 0 is the poll: every unit.
    for (uint32_t i = 0; i < n_found; i++) {
        if (!found[i].unit)
            continue;
        if (!number)
            serve(i);
        else if (found[i].event == number || found[i].error == number)
            serve_line(i);
    }
}

int machine_msi_test(void)
{
    return message_test;
}

bool machine_iommu(const struct bootinfo *info, uint64_t top)
{
    kepts = info->kepts <= BOOTINFO_KEPT ? info->kepts : 0;
    memcpy(kept, info->kept, kepts * sizeof *kept);
    if (!info->iort.address)
        return true;
    struct iommu_unit *unit[IORT_SMMUS];
    bool parsed = acpi_parse_iort(machine_phys(info->iort.address), (size_t)info->iort.size, &iort);
    n_found = parsed ? iort.smmus : 0;
    // Messages first: the test takes interrupts by hand, before any unit's.
    if (parsed && its_init(info, &iort)) {
        its_core_start(0, gic_redistributor());
        message_test = its_self_test();
        iommu_set_doorbell(its_doorbell());
    }
#if VX_DEBUG
    if (parsed)
        test_reserved(info);
#endif
    bool all = parsed && !iort.incomplete;
    for (uint32_t i = 0; i < n_found; i++) {
        unit[i] = start(info, i, top);
        all = all && found[i].unit;
    }
    for (uint32_t i = 0; parsed && i < iort.maps; i++) {
        const struct iort_map *m = &iort.map[i];
        if (iommu_route_pci(m->first, m->count, unit[m->smmu], m->sid) != VX_OK)
            panic("iommu: more routes than the tables hold");
    }
    for (uint32_t i = 0; parsed && i < iort.nameds; i++) {
        const struct iort_named *d = &iort.named[i];
        if (iommu_route_named(d->name, unit[d->smmu], d->sid, d->sids) != VX_OK)
            panic("iommu: more routes than the tables hold");
    }
    // What the table did not say may be behind a unit: nothing is unconfined.
    if (!parsed || iort.incomplete) {
        klog("vectra: the IORT was not read in full\n");
        iommu_route_rest(down());
    }
    return all;
}
