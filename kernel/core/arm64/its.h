// SPDX-License-Identifier: BSD-2-Clause
// The GIC's interrupt translation service (IHI 0069): message interrupts as
// LPIs, one device id each, so that a device raises only its own.
#pragma once
#include <acpi/acpi.h>
#include <handoff/bootinfo.h>
#include <stddef.h>

#define ITS_FIRST_LPI 8192

// On the boot core, once its interrupt controller is started. msi: requester to
// device id, from the IORT, which stays. False if there is no ITS to drive.
bool its_init(const struct bootinfo *info, const struct iort *iort);
// Each core as its redistributor is started: LPIs on, and a collection to it.
void its_core_start(unsigned core, volatile uint32_t *redist);
// For a warm boot, with every other core stopped: the ITS off and quiet, and LPIs
// off on every core. False if the hardware would not.
bool its_stop(void);
// The tables a core may go on reading, where LPIs cannot be turned off: no later
// kernel may use that memory.
size_t its_kept(struct boot_span *out, size_t max);
// The page a device writes its messages to, 0 without an ITS.
uint64_t its_doorbell(void);
// The CPU interface, from machine.c.
volatile uint32_t *gic_redistributor(void); // this core's
uint64_t gic_take(void);
void gic_end(uint64_t id);
// An LPI this core raises on itself, taken by hand: the whole path works.
bool its_self_test(void);
