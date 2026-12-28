// SPDX-License-Identifier: BSD-2-Clause
// The log (kernel §3.8): a kernel-owned memory holding an OVERWRITE ring, that
// a program given its handle reads.
#pragma once
#include <kbase/memory.h>

#define LOG_FORMAT UINT64_C(0x4C4F4701)
#define LOG_SLOTS 512
#define LOG_SLOT_SIZE 192

// The payload of one slot, after the ring's sequence.
struct log_record {
    uint64_t time;
    uint16_t core;
    uint8_t severity, length;
    uint32_t domain;
    char text[160];
};
static_assert(sizeof(struct log_record) == 176);

uint32_t log_init(struct account *payer);
// The memory with a ref for a handle, or null.
struct memory *log_memory(void);
void log_write(uint8_t severity, uint32_t domain, const char *text, size_t length);
// True if o is the log's memory.
bool log_is(const struct object *o);
// Binds the signal's bits to each record published, replacing the signal's
// binding; bits 0 unbinds. VX_OK or VX_LIMIT.
uint32_t log_watch(struct weak signal, uint64_t bits);
// The last records, oldest first, at most `max`. No lock: for a panic.
size_t log_tail(struct log_record *out, size_t max);
// Where the log is also shown: the console.
extern void (*log_echo)(const char *text, size_t length);
