// SPDX-License-Identifier: BSD-2-Clause
// Virtio 1.2 over PCI, the modern interface only. Everything the device says,
// registers and used ring alike, is untrusted: the driver keeps its own record
// of every chain (drivers I10, §6.2).
#pragma once
#include <stddef.h>
#include <stdint.h>

#define VIRTIO_F_VERSION_1 (UINT64_C(1) << 32)
#define VIRTIO_F_ACCESS_PLATFORM (UINT64_C(1) << 33) // DMA goes through the platform's unit
#define VIRTIO_NO_VECTOR 0xffffu

enum virtio_region {
    VIRTIO_COMMON,
    VIRTIO_NOTIFY,
    VIRTIO_ISR,
    VIRTIO_DEVICE,
    VIRTIO_REGIONS,
};

struct virtio_place {
    uint8_t bar;
    uint32_t offset, length; // length 0: the device has none
};

struct virtio_layout {
    struct virtio_place region[VIRTIO_REGIONS];
    uint32_t notify_multiplier;
};

// Reads the vendor capabilities of a function's config space. False: not a
// modern virtio device (no common, notify or device registers).
bool virtio_layout(uint32_t (*config_read)(void *ctx, uint32_t offset, unsigned width), void *ctx,
                   struct virtio_layout *out);

// How the registers and time are reached. offset is within the region and
// aligned to width.
struct virtio_hw {
    uint32_t (*read)(void *ctx, enum virtio_region r, uint32_t offset, unsigned width);
    void (*write)(void *ctx, enum virtio_region r, uint32_t offset, unsigned width, uint32_t v);
    void (*sleep_us)(void *ctx, uint32_t us);
    void *ctx;
    uint32_t notify_multiplier; // the layout's
};

enum virtio_error {
    VIRTIO_OK,
    VIRTIO_STUCK,    // it did not reset, or asks to be reset
    VIRTIO_FEATURES, // what is required is not offered, or was not accepted
    VIRTIO_QUEUE,    // no such queue, or none of a usable size
};

// Stops the device: it reads back reset, so it holds no queue address (§2.4.2).
enum virtio_error virtio_reset(const struct virtio_hw *hw);
// Reset, acknowledge, and settle the features: required ones and those of
// wanted that are offered.
enum virtio_error virtio_negotiate(const struct virtio_hw *hw, uint64_t required, uint64_t wanted,
                                   uint64_t *accepted);
void virtio_ready(const struct virtio_hw *hw); // DRIVER_OK
bool virtio_needs_reset(const struct virtio_hw *hw);
// The device's own registers, read so that a change between halves is not seen.
uint64_t virtio_config64(const struct virtio_hw *hw, uint32_t offset);
uint32_t virtio_config32(const struct virtio_hw *hw, uint32_t offset);

// ---- split virtqueues (§2.7) ----

#define VIRTQ_MAX 64 // entries: a power of two
// Bytes of a queue of VIRTQ_MAX, 16-aligned: table, available ring, used ring.
#define VIRTQ_BYTES 4096u

struct virtq_segment {
    uint64_t address; // as the device sees it
    uint32_t length;
    bool device_writes; // those come after the others
};

struct virtq_desc {
    uint64_t address;
    uint32_t length;
    uint16_t flags, next;
};

struct virtq {
    volatile struct virtq_desc *desc;
    volatile uint16_t *avail; // flags, index, ring
    volatile uint16_t *used;  // flags, index, then {id, length} pairs
    uint16_t index, size, notify_at;
    // The driver's own, never read back.
    uint16_t free_head, free_count, available, seen;
    uint16_t next[VIRTQ_MAX];
    uint16_t count[VIRTQ_MAX]; // of the chain headed here; 0: not in flight
    uint32_t takes[VIRTQ_MAX]; // bytes the device may write of it
    void *cookie[VIRTQ_MAX];
    bool broken; // the device gave back what was not in flight
};

// Sets up queue index at memory (VIRTQ_BYTES, zeroed), which the device reaches
// at address, interrupting by vector. The queue is as large as the device and
// VIRTQ_MAX allow.
enum virtio_error virtq_setup(const struct virtio_hw *hw, struct virtq *q, uint16_t index,
                              void *memory, uint64_t address, uint16_t vector);
// False: no room for n more descriptors. cookie is not null.
bool virtq_add(struct virtq *q, const struct virtq_segment *segment, unsigned n, void *cookie);
// Tells the device there is something, if it wants to be told.
void virtq_kick(const struct virtio_hw *hw, struct virtq *q);
// The next chain the device has finished, or null. written is what it says it
// wrote, no more than the chain takes.
void *virtq_done(struct virtq *q, uint32_t *written);
// After a reset: each chain still in flight, or null when there are no more.
void *virtq_reclaim(struct virtq *q);
