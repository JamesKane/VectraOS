// SPDX-License-Identifier: BSD-2-Clause
// The panic record (kernel §4.5): a header and tagged sections in a range no
// boot clears. The writer allocates nothing and takes no lock; the magic is
// stored last. Read back as untrusted bytes.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define PANIC_MAGIC 0x52505856u // "VXPR"
#define PANIC_VERSION 1

enum panic_state : uint16_t {
    PANIC_FRESH = 1,
    PANIC_SHOWN,
};

enum panic_tag : uint32_t {
    PANIC_MESSAGE = 1, // text
    PANIC_REGISTERS,   // u64: pc, sp, fp
    PANIC_BACKTRACE,   // u64 return addresses
    PANIC_LOG,         // struct vx_log_record, oldest first
    PANIC_TRACE,       // struct trace_record
};

// CRC-32C over everything from `sequence` to `length`.
struct panic_header {
    uint32_t magic;
    uint16_t version, state;
    uint32_t length, crc;
    uint64_t sequence;
    uint32_t core, arch;
    uint64_t time_ns, image, link_base;
};

struct panic_section {
    uint32_t tag, length; // then `length` bytes, padded to 8
};

// CRC-32C (Castagnoli): the record's, and a kept unit header's.
uint32_t kbase_crc32c(const void *data, size_t n);

struct panic_writer {
    uint8_t *base;
    size_t cap, used;
};

void panicrec_begin(struct panic_writer *w, void *base, size_t cap);
// What does not fit is cut off.
void panicrec_section(struct panic_writer *w, uint32_t tag, const void *data, size_t n);
// Writes the header from `h` (its magic, version, state, length and crc are
// filled here), the magic last.
void panicrec_end(struct panic_writer *w, const struct panic_header *h);

bool panicrec_valid(const void *base, size_t cap);
// The sections of a valid record, from *at = 0. Null past the last.
const void *panicrec_next(const void *base, size_t *at, struct panic_section *out);
