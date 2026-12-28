// SPDX-License-Identifier: BSD-2-Clause
// QEMU virt with a GICv3: PL011, the virtual timer on PPI 27, PSCI by hvc.
#include <rt/inttypes.h>
#include <rt/panic.h>
#include "../proof.h"

enum {
    UART = 0x09000000,
    UART_FLAGS = 0x18,
    UART_FULL = 1 << 5,
    GICD = 0x08000000,
    GICR = 0x080a0000,
    GICR_WAKER = 0x14,
    SGI = 0x10000, // the redistributor's second frame
    TIMER_PPI = 27,
};

#define SYSREG_READ(name)                                                                          \
    ({                                                                                             \
        uint64_t v_;                                                                               \
        __asm__ volatile("mrs %0, " name : "=r"(v_));                                              \
        v_;                                                                                        \
    })
#define SYSREG_WRITE(name, value)                                                                  \
    __asm__ volatile("msr " name ", %0\n\tisb" : : "r"((uint64_t)(value)) : "memory")

static volatile uint32_t *reg(uintptr_t address)
{
    return (volatile uint32_t *)address;
}

void panic_write(const char *text, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        while (*reg(UART + UART_FLAGS) & UART_FULL) {
        }
        *reg(UART) = (uint8_t)text[i];
    }
}

void panic_halt(void)
{
    register uint64_t function __asm__("x0") = 0x84000008; // PSCI SYSTEM_OFF
    __asm__ volatile("hvc #0" : "+r"(function));
    for (;;)
        __asm__ volatile("wfi");
}

[[noreturn]] void unexpected_exception(uint64_t vector, uint64_t syndrome, uint64_t address);

void unexpected_exception(uint64_t vector, uint64_t syndrome, uint64_t address)
{
    panic("exception %" VX_PRIu64 ", class %" VX_PRIx64 " at %" VX_PRIx64, vector, syndrome >> 26,
          address);
}

void irq(void);

void irq(void)
{
    uint64_t id = SYSREG_READ("icc_iar1_el1") & 0xffffff;
    if (id >= 1020)
        return;
    if (id == TIMER_PPI) {
        SYSREG_WRITE("cntv_ctl_el0", 0);
        ticked = true;
    }
    SYSREG_WRITE("icc_eoir1_el1", id);
}

void machine_setup(void)
{
    uint64_t level = SYSREG_READ("currentel") >> 2;
    if (level != 1)
        panic("entered at EL%" VX_PRIu64 ", not EL1", level);

    *reg(GICD) |= 1u << 4 | 1u << 1; // affinity routing, group 1
    *reg(GICR + GICR_WAKER) &= ~(1u << 1);
    while (*reg(GICR + GICR_WAKER) & 1u << 2) {
    }
    *reg(GICR + SGI + 0x80) |= 1u << TIMER_PPI; // group 1
    *(volatile uint8_t *)(uintptr_t)(GICR + SGI + 0x400 + TIMER_PPI) = 0x80;
    *reg(GICR + SGI + 0x100) = 1u << TIMER_PPI; // enable

    SYSREG_WRITE("icc_sre_el1", SYSREG_READ("icc_sre_el1") | 1);
    SYSREG_WRITE("icc_pmr_el1", 0xff);
    SYSREG_WRITE("icc_igrpen1_el1", 1);
}

void machine_start_timer(void)
{
    SYSREG_WRITE("cntv_tval_el0", SYSREG_READ("cntfrq_el0") / 100); // 10 ms
    SYSREG_WRITE("cntv_ctl_el0", 1);
}

void machine_wait(void)
{
    // wfi wakes for a masked interrupt, so none is missed before unmasking.
    __asm__ volatile("wfi\n\tmsr daifclr, #2\n\tisb\n\tmsr daifset, #2" : : : "memory");
}
