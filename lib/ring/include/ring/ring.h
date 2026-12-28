// SPDX-License-Identifier: BSD-2-Clause
// The shared ring (kernel §3.11): every byte and record channel. One
// implementation for kernel and user space. It makes no system calls; it says
// when to ring and whether sleeping is safe. The peer is hostile: what it can
// write is read once and checked, and a ring it has damaged stays broken.
#pragma once
#include <check/mc.h>
#include <stddef.h>
#include <stdint.h>

#define RING_MAGIC 0x474E5256 // "VRNG"
#define RING_VERSION 1
#define RING_SLOTS_AT 384

enum ring_flags : uint16_t {
    RING_OVERWRITE = 1,
    RING_BYTE_STREAM = 2,
};

#define RING_STREAM_END 1u

struct ring_header {
    uint32_t magic;
    uint16_t version, flags;
    uint32_t slot_size, slot_count;
    uint64_t format;
    uint64_t zero[13];
};
static_assert(sizeof(struct ring_header) == 128);

// What both sides agree on before attaching.
struct ring_shape {
    uint16_t flags;
    uint32_t slot_size, slot_count;
    uint64_t format;
};

enum ring_role {
    RING_PRODUCER,
    RING_CONSUMER,
};

// One side's private view. Nothing in it is shared.
struct ring {
    uint8_t *base;
    uint32_t slot_size, slot_count;
    uint16_t flags;
    enum ring_role role;
    uint64_t mine; // this side's cursor, never read back from shared memory
    bool broken;
    // Byte stream consumer: the head slot, copied once.
    bool head_taken;
    uint32_t head_length, head_flags, head_used;
};

struct ring_reader {
    struct ring ring;
    uint64_t next, dropped;
};

bool ring_shape_valid(const struct ring_shape *s);
size_t ring_bytes(const struct ring_shape *s);

// Writes the header into zeroed memory. Once, by the creator.
void ring_create(void *base, const struct ring_shape *s);
bool ring_attach(struct ring *r, void *base, size_t length, const struct ring_shape *expect,
                 enum ring_role role);

// Fixed-size slots, one producer and one consumer. A null slot means full or
// empty, or broken. *ring_peer: the other side is waiting and must be woken.
void *ring_produce(struct ring *r);
void ring_publish(struct ring *r, bool *ring_peer);
const void *ring_consume(struct ring *r);
void ring_release(struct ring *r, bool *ring_peer);

// Call before sleeping. False: there is work (or room), do not sleep. Call
// ring_wait_end after waking, or when the sleep was not taken.
bool ring_wait_begin(struct ring *r);
void ring_wait_end(struct ring *r);
// The word to sleep on: the peer's cursor, and the value it holds while there
// is still nothing to do.
const void *ring_wait_word(const struct ring *r, uint32_t *expected);

// OVERWRITE: any number of readers, the writer never waits. The first eight
// bytes of a slot are its sequence; the payload follows.
void ring_write(struct ring *r, const void *payload, size_t n);
bool ring_reader_attach(struct ring_reader *rd, void *base, size_t length,
                        const struct ring_shape *expect);
// Copies the next record's slot_size - 8 bytes to out. False: nothing new.
bool ring_read(struct ring_reader *rd, void *out);

// BYTE_STREAM. Each returns the bytes moved.
size_t ring_stream_write(struct ring *r, const void *data, size_t n, bool *ring_peer);
bool ring_stream_end(struct ring *r, bool *ring_peer);
size_t ring_stream_read(struct ring *r, void *out, size_t n, bool *end, bool *ring_peer);
