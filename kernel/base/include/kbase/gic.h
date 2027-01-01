// SPDX-License-Identifier: BSD-2-Clause
// What the GICv3 driver decides from the ID registers, apart so that it can be
// tested on the host.
#pragma once
#include <stdint.h>

// From one redistributor's frames to the next: RD and SGI, and with virtual
// LPIs (GICR_TYPER.VLPIS, GICv4) the VLPI and reserved frames too.
static inline uint64_t gicr_stride(uint64_t typer)
{
    return typer & 2 ? 0x40000 : 0x20000;
}

// Arm erratum 2941627, GIC-700 variants 0 to 2 (GICD_IIDR: ProductID 0x04,
// implementer Arm): an SPI ended on a core other than its route stays active,
// so after its EOI it is also made inactive at the distributor.
static inline bool gic700_spi_stays_active(uint32_t gicd_iidr)
{
    return (gicd_iidr & 0xfff) == 0x43b && gicd_iidr >> 24 == 0x04 && (gicd_iidr >> 16 & 0xf) <= 2;
}
