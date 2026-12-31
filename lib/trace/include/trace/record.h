// SPDX-License-Identifier: BSD-2-Clause
// What the kernel's trace rings and a program's share (system §13): the record,
// the slot format and the clock, the raw counter.
#pragma once
#include <stdint.h>

#define TRACE_FORMAT UINT64_C(0x32435254) // "TRC2"
// A kernel ring: a core's, this many slots, one after another in the memory
// trace_rings gives, each this far from the last.
#define TRACE_SLOTS 1024
#define TRACE_KERNEL_STRIDE (64 * 1024)

enum trace_kind : uint16_t {
    // The kernel's: the mask's bits.
    TRACE_SWITCH = 1, // a: thread switched to, 0 for idle
    TRACE_CALL,
    TRACE_REPLY,
    TRACE_WAKE,
    TRACE_IRQ,   // a: interrupt number
    TRACE_FAULT, // a: address, b: instruction
    // The sampler's, whatever the mask: a: pc, b: the thread's whole id.
    TRACE_SAMPLE = 64,
    // A program's.
    TRACE_MARK = 0x4001,    // a, b: 16 bytes of label
    TRACE_ZONE = 0x4002,    // time: its start; a: its end, b: name
    TRACE_FLOW = 0x4003,    // a: id, b: name
    TRACE_COUNTER = 0x4004, // a: name, b: value
};

// The payload of a slot, after its sequence.
struct trace_record {
    uint64_t time; // raw counter ticks
    uint16_t kind, cpu;
    // The thread's slot; its whole id is in its ring's header, and in the
    // kernel's switch and sample records.
    uint32_t tid;
    uint64_t a, b;
};
static_assert(sizeof(struct trace_record) == 32);

static inline uint64_t trace_ticks(void)
{
#if defined(__aarch64__)
    uint64_t ticks;
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
    return ticks;
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    return (uint64_t)high << 32 | low;
#endif
}
