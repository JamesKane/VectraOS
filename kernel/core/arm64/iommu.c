// SPDX-License-Identifier: BSD-2-Clause
// The IOMMU units firmware describes (M04-2 §4.1): found in the IORT, their
// registers kept from everyone, brought up, and their interrupts taken by the
// kernel.
#include <acpi/acpi.h>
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

#include "its.h"

#define POLL_NS UINT64_C(10000000)

static struct found {
    struct smmu3 *unit; // null if it was not brought up
    volatile uint8_t *regs;
    uint32_t event, error; // wired interrupts, 0 if none
} found[IORT_SMMUS];
static uint32_t n_found;
static struct iort iort;
static int message_test = -1;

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
                   r[i].kind == MEMORY_ACPI_NVS;
        if (ram && base < r[i].base + r[i].size && r[i].base < base + size)
            return false;
    }
    return true;
}

static void serve(uint32_t i)
{
    // Left over at the bound: the tick comes back for it.
    if (smmu3_interrupt(found[i].unit))
        machine_poll_every(POLL_NS);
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
    } else if (s->reserved) {
        why = "has reserved ranges: left as firmware set it"; // M6
    } else if (!kmap_device(s->base, SMMU3_REGS_BYTES)) {
        why = "cannot be mapped";
    } else {
        f->regs = (volatile uint8_t *)machine_phys(s->base);
        uint32_t status = smmu3_start(&io, f, s->max_sid, top, &f->unit);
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
        machine_poll_every(POLL_NS);
    serve(i); // what arrived before its line was taken makes no edge
    klog("vectra: smmu at %llx is up\n", (unsigned long long)s->base);
    return smmu3_unit(f->unit);
}

bool machine_iommu_stop(void)
{
    // A unit that is not driven is as firmware or its failed start left it: it
    // keeps to memory no kernel is given.
    bool all = true;
    for (uint32_t i = 0; i < n_found; i++) {
        if (found[i].unit)
            all = smmu3_stop(found[i].unit) && all;
    }
    return all;
}

void machine_iommu_interrupt(uint32_t number)
{
    // Number 0 is the poll: every unit.
    for (uint32_t i = 0; i < n_found; i++)
        if (found[i].unit && (!number || found[i].event == number || found[i].error == number))
            serve(i);
}

int machine_msi_test(void)
{
    return message_test;
}

bool machine_iommu(const struct bootinfo *info, uint64_t top)
{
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
