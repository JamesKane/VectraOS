// SPDX-License-Identifier: BSD-2-Clause
// The SMMUv3 backend (M04-2; Arm IHI 0070): stage 1, 4 KiB pages, 39-bit device
// addresses, terminate on fault. Portable: registers are reached through the
// caller's two functions and memory through machine_phys.
#pragma once
#include <kbase/iommu.h>

// The registers' two pages of 64 KiB.
#define SMMU3_REGS_BYTES 0x20000u

struct smmu3_io {
    uint32_t (*read)(void *ctx, uint32_t offset);
    void (*write)(void *ctx, uint32_t offset, uint32_t value);
    void (*write64)(void *ctx, uint32_t offset, uint64_t value);
};

struct smmu3;

// Brings up a unit found off, and adds it: stream ids up to max_sid, output
// addresses up to top, the end of what may be mapped for it. Every
// entry aborts. VX_OK with *out, or VX_UNSUPPORTED (found enabled, or a
// feature is missing: a unit found off is left aborting), VX_TIMED_OUT or
// VX_NO_MEMORY.
uint32_t smmu3_start(const struct smmu3_io *io, void *ctx, uint32_t max_sid, uint64_t top,
                     struct smmu3 **out);
struct iommu_unit *smmu3_unit(struct smmu3 *u);
// From the event or error interrupt, or a poll, with no lock held: faults go to
// iommu_fault. True if events are left: the caller comes back without waiting
// for another interrupt.
bool smmu3_interrupt(struct smmu3 *u);
// For a warm boot, with every other core stopped (M04-2 §4.8): aborts whatever
// comes, then stops translating, queues and interrupts, so that the unit reads
// and writes no memory. False if it did not say it had; then only a reset will do.
bool smmu3_stop(struct smmu3 *u);
void smmu3_reset(void); // tests
