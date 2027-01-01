// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/gic.h>
#include <rt/test.h>

int main(void)
{
    CHECK(gicr_stride(0) == 0x20000);
    CHECK(gicr_stride(1u << 4 | 1) == 0x20000); // Last, PLPIS
    CHECK(gicr_stride(3) == 0x40000);
    // The Sky1's GIC-700 r2p1.
    CHECK(gic700_spi_stays_active(0x0402143b));
    CHECK(gic700_spi_stays_active(0x0400043b));
    CHECK(!gic700_spi_stays_active(0x0403043b)); // r3
    CHECK(!gic700_spi_stays_active(0x0202143b)); // another product
    CHECK(!gic700_spi_stays_active(0x04021000)); // another implementer
    return TEST_RESULT();
}
