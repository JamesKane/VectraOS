// SPDX-License-Identifier: BSD-2-Clause
// NVM Express 1.4, as much of it as a disk needs, and the write gate (M07-1).
// Pure: registers, time and the pages the controller reaches are the caller's,
// so it runs over a model controller in host tests. One admin queue, polled,
// and one I/O queue pair on vector 0. Everything the controller says is
// untrusted.
#pragma once
#include <abi/abi.h>
#include <stddef.h>
#include <stdint.h>

#define NVME_PAGE 4096u
#define NVME_SQE 64u
#define NVME_CQE 16u
#define NVME_QUEUE 32u       // entries, fewer if the controller says
#define NVME_SLOTS 16u       // I/O commands at the controller
#define NVME_LIST_BYTES 256u // of the list page, a slot's
#define NVME_MAX_PAGES 32u   // of one request: 128 KiB
#define NVME_REGISTERS 0x1000u

enum : uint8_t {
    NVME_ADMIN_CREATE_SQ = 0x01,
    NVME_ADMIN_CREATE_CQ = 0x05,
    NVME_ADMIN_IDENTIFY = 0x06,
    NVME_ADMIN_SET_FEATURES = 0x09,
    NVME_IO_FLUSH = 0x00,
    NVME_IO_WRITE = 0x01,
    NVME_IO_READ = 0x02,
};
#define NVME_FEATURE_QUEUES 0x07u

// ---- the gate (M07-1 §3.3) ----

#define NVME_RANGES 3 // the boot partition and the record's two blocks

struct nvme_range {
    uint64_t first, last; // blocks, both in it
};

struct nvme_gate {
    uint32_t nsid;
    unsigned ranges; // 0: nothing may be written
    struct nvme_range range[NVME_RANGES];
    bool dry; // the ranges are chosen and said, and nothing is written
    // Where the boot partition is, for what is said of it, whether or not
    // anything may be written.
    bool boot;
    struct nvme_range boot_range;
};

// Judge the 64 bytes that would be copied into the queue. length: the bytes its
// data pointers were built for.
bool nvme_gate_admin(const uint8_t sqe[NVME_SQE]);
bool nvme_gate_io(const struct nvme_gate *g, const uint8_t sqe[NVME_SQE], uint32_t block_size,
                  uint32_t length);

// Reads count blocks from block. False: an I/O error.
typedef bool nvme_read_fn(void *ctx, uint64_t block, uint32_t count, void *out);

// Memory nvme_gate_choose works in: both headers and both entry arrays, twice.
#define NVME_GATE_WORK (2u * (2u * 4096u + 2u * 32u * 1024u))

// Fills g's ranges from the disk's GPT: the partition whose unique GUID is boot,
// and the slot record's two blocks. nsid and dry are the caller's. Null, or why
// nothing may be written; g->boot says whether the boot partition is there.
const char *nvme_gate_choose(struct nvme_gate *g, nvme_read_fn *read, void *ctx,
                             uint32_t block_size, uint64_t blocks, const uint8_t boot[16],
                             uint8_t work[NVME_GATE_WORK]);

// ---- the controller ----

// How the registers (from the BAR's start) and time are reached.
struct nvme_hw {
    uint32_t (*read32)(void *ctx, uint32_t offset);
    void (*write32)(void *ctx, uint32_t offset, uint32_t v);
    void (*sleep_us)(void *ctx, uint32_t us);
    uint64_t (*now_ns)(void *ctx);
    void *ctx;
    uint32_t limit; // bytes of the BAR that are reached
};

// A page the controller reaches, and where.
struct nvme_page {
    uint8_t *at;
    uint64_t address;
};

struct nvme_pages {
    struct nvme_page admin_sq, admin_cq, io_sq, io_cq, lists, identify;
};

struct nvme_identity {
    char model[41], serial[21], firmware[9];
    uint32_t nsid, block_size;
    uint64_t blocks;
    uint8_t nguid[16], eui64[8];
    bool cache; // a volatile write cache, which a flush empties
};

struct nvme_queue {
    uint32_t id, tail, head, phase;
};

struct nvme {
    struct nvme_hw hw;
    struct nvme_pages page;
    struct nvme_gate gate;
    struct nvme_identity identity;
    uint32_t entries, stride, depth;
    struct nvme_queue admin, io;
    uint32_t busy; // a bit for each slot at the controller
};

// Turns the controller off: CC.EN clear and CSTS.RDY seen clear, after which it
// reaches no memory. False: it did not say so in time.
bool nvme_disable(struct nvme *n, uint32_t timeout_ms);

// From any state to one I/O queue pair and the namespace identified (M07-1
// §4.1). vendor: the function's, which Identify must repeat. A second bring-up
// of the same struct is a reset: the namespace must be what it was. Null, or why
// not; the controller is then off, or would not turn off.
const char *nvme_bring_up(struct nvme *n, uint16_t vendor, uint32_t timeout_ms);

enum nvme_sent {
    NVME_SENT,
    NVME_DENIED,  // the gate refused it
    NVME_INVALID, // its memory cannot be described, or it is no request
};

// A command in slot (below depth, and free). opcode: NVME_IO_*. lba, segment
// and length are a read's or a write's; length is a whole number of blocks.
enum nvme_sent nvme_submit(struct nvme *n, unsigned slot, uint8_t opcode, uint64_t lba,
                           const struct vx_segment *segment, unsigned segments, uint32_t length);

enum nvme_reaped {
    NVME_NOTHING,
    NVME_DONE, // *slot has ended, with *status (0: well)
    NVME_BAD,  // what the controller posted is not of a command it was given
};

// The next completion of the I/O queue.
enum nvme_reaped nvme_reap(struct nvme *n, unsigned *slot, uint16_t *status);

// CSTS.CFS, or registers that read all ones.
bool nvme_failed(const struct nvme *n);
bool nvme_gone(const struct nvme *n);

// A normal shutdown (CC.SHN), waited for a while, then off. True: it is off.
bool nvme_shutdown(struct nvme *n);
