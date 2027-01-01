// SPDX-License-Identifier: BSD-2-Clause
// The SMMUv3 backend (M04-2; Arm IHI 0070): stage 1, 4 KiB pages, 39-bit device
// addresses, terminate on fault. Portable: registers are reached through the
// caller's two functions and memory through machine_phys.
#pragma once
#include <handoff/bootinfo.h>
#include <kbase/iommu.h>

// The registers' two pages of 64 KiB.
#define SMMU3_REGS_BYTES 0x20000u

struct smmu3_io {
    uint32_t (*read)(void *ctx, uint32_t offset);
    void (*write)(void *ctx, uint32_t offset, uint32_t value);
    void (*write64)(void *ctx, uint32_t offset, uint64_t value);
};

struct smmu3;

// A range one stream id must stay able to reach: page aligned, below 2^39, and
// none of it memory a kernel allocates (reserved_sound). flags: IOMMU_UNCACHED
// or IOMMU_DEVICE; the device reads and writes it.
struct smmu3_reserved {
    uint64_t base, length;
    uint32_t sid, flags;
};

// What boot knows of a unit.
struct smmu3_config {
    uint64_t base;     // of its registers, which names it in a kept record
    uint32_t max_sid;  // the highest routed here, the reserved ones included
    uint64_t top;      // the end of what may be mapped for it
    uint64_t doorbell; // in every translation, reserved ones too; 0: none
    const struct smmu3_reserved *reserved;
    uint32_t reserved_count;
    // The IORT names a range behind it, whether or not one of them is mapped:
    // such a unit found enabled is never taken over or cut off.
    bool ranged;
    // The platform table lets a unit found enabled be taken over.
    bool take_over;
    // BootInfo's record for this unit, its spans found sound (kept_sound), or
    // null.
    const struct boot_kept *kept;
};

// Brings up a unit found off, adopts one a kernel before left enabled with
// reserved streams, or takes over one firmware left enabled where take_over
// says so and no range is behind it (M04-2 §4.1), and adds it. Every entry aborts but a reserved
// id's, which reaches its ranges. VX_OK with *out; VX_UNSUPPORTED (found
// enabled and neither to be adopted nor taken over, or a feature is missing),
// VX_TIMED_OUT, VX_LIMIT or VX_NO_MEMORY. A unit that fails with no range
// behind it is left off and aborting, however it was found: what firmware gave
// it to read may be memory the kernel allocates. One with a range that was
// found enabled is left translating.
uint32_t smmu3_start(const struct smmu3_io *io, void *ctx, const struct smmu3_config *config,
                     struct smmu3 **out);
struct iommu_unit *smmu3_unit(struct smmu3 *u);
// Whether it was adopted, or taken over, rather than brought up.
bool smmu3_adopted(const struct smmu3 *u);
bool smmu3_taken(const struct smmu3 *u);
// The record the next kernel is to be given: false if the unit has no reserved
// range.
bool smmu3_kept(const struct smmu3 *u, struct boot_kept *out);
// From the event or error interrupt, or a poll, with no lock held: faults go to
// iommu_fault. True if events are left: the caller comes back without waiting
// for another interrupt.
bool smmu3_interrupt(struct smmu3 *u);
// The same, for an interrupt one of the unit's lines raised, which is counted:
// *left is what smmu3_interrupt returns. True, once, if the lines storm (M04-2
// §4.7): the caller masks them and polls the unit from then on.
bool smmu3_line_interrupt(struct smmu3 *u, bool *left);
// For a warm boot, with every other core stopped (M04-2 §4.8). A unit with no
// reserved range, or wedged, is set aborting, then stops translating, queues and
// interrupts, so that it reads and writes no memory. One with reserved ranges
// goes on translating over its kept memory alone: reserved ids to their ranges,
// every other aborting, no queue and no interrupt; one that does not answer in
// time gets the former, and its kept header is destroyed. False if a unit did
// not say it had done so; then only a reset will do.
bool smmu3_stop(struct smmu3 *u);
// Whether a unit that failed to start would not be stopped either. It may still
// read or write memory no kernel is told of: only a reset will do.
bool smmu3_strayed(void);
void smmu3_reset(void); // tests
