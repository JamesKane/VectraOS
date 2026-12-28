// SPDX-License-Identifier: BSD-2-Clause
// QEMU q35: COM1, the local APIC timer on vector 32, on the firmware's page
// tables.
#include <rt/inttypes.h>
#include <rt/panic.h>
#include "../proof.h"

enum {
    COM1 = 0x3f8,
    LAPIC = 0xfee00000,
    LAPIC_EOI = 0xb0,
    LAPIC_SPURIOUS = 0xf0,
    LAPIC_TIMER = 0x320,
    LAPIC_COUNT = 0x380,
    LAPIC_DIVIDE = 0x3e0,
    TIMER_VECTOR = 32,
};

static void out8(uint16_t port, uint8_t value)
{
    __asm__ volatile("outb %0, %1" : : "a"(value), "Nd"(port));
}

static uint8_t in8(uint16_t port)
{
    uint8_t value;
    __asm__ volatile("inb %1, %0" : "=a"(value) : "Nd"(port));
    return value;
}

static void lapic_write(uint32_t offset, uint32_t value)
{
    *(volatile uint32_t *)(uintptr_t)(LAPIC + offset) = value;
}

void panic_write(const char *text, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        while (!(in8(COM1 + 5) & 0x20)) {
        }
        out8(COM1, (uint8_t)text[i]);
    }
}

void panic_halt(void)
{
    out8(0xf4, 0); // QEMU's isa-debug-exit
    for (;;)
        __asm__ volatile("cli\n\thlt");
}

struct gate {
    uint16_t offset_low, selector;
    uint8_t stack, type;
    uint16_t offset_middle;
    uint32_t offset_high, reserved;
};

struct [[gnu::packed]] descriptor {
    uint16_t limit;
    uint64_t base;
};

static const uint64_t gdt[] = {0, 0x00af9a000000ffff, 0x00cf92000000ffff};
static struct gate idt[256];

extern const char interrupt_stubs[];
void load_tables(const struct descriptor *gdt_at, const struct descriptor *idt_at);
void interrupt(uint64_t vector, uint64_t error, uint64_t address);

void interrupt(uint64_t vector, uint64_t error, uint64_t address)
{
    if (vector == TIMER_VECTOR) {
        ticked = true;
        lapic_write(LAPIC_EOI, 0);
    } else if (vector != 0xff) { // spurious needs no end
        panic("exception %" VX_PRIu64 ", error %" VX_PRIx64 " at %" VX_PRIx64, vector, error,
              address);
    }
}

void machine_setup(void)
{
    for (unsigned i = 0; i < 256; i++) {
        uint64_t at = (uintptr_t)interrupt_stubs + 16u * i;
        idt[i] = (struct gate){.offset_low = (uint16_t)at,
                               .selector = 0x08,
                               .type = 0x8e,
                               .offset_middle = (uint16_t)(at >> 16),
                               .offset_high = (uint32_t)(at >> 32)};
    }
    const struct descriptor gdt_at = {sizeof gdt - 1, (uintptr_t)gdt};
    const struct descriptor idt_at = {sizeof idt - 1, (uintptr_t)idt};
    load_tables(&gdt_at, &idt_at);

    out8(0x21, 0xff); // the 8259s are not used
    out8(0xa1, 0xff);
    lapic_write(LAPIC_SPURIOUS, 0x1ff);
}

void machine_start_timer(void)
{
    lapic_write(LAPIC_DIVIDE, 3); // by 16
    lapic_write(LAPIC_TIMER, TIMER_VECTOR);
    lapic_write(LAPIC_COUNT, 1000000);
}

void machine_wait(void)
{
    // sti holds interrupts off until after the next instruction.
    __asm__ volatile("sti\n\thlt\n\tcli" : : : "memory");
}
