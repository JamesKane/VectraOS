// SPDX-License-Identifier: BSD-2-Clause
// What a bulk ring's two ends share (system §4.5): one Memory the client makes,
// holding the submission ring, the completion ring and the data area. The client
// makes both rings (ring_create); the server attaches and trusts nothing.
#pragma once
#include <queue/queue.h>

#define NODE_SQ_FORMAT (UINT64_C(0x5153424E) | UINT64_C(1) << 32) // "NBSQ" v1
#define NODE_CQ_FORMAT (UINT64_C(0x5143424E) | UINT64_C(1) << 32) // "NBCQ" v1

enum {
    NODE_BULK_ENTRIES = 16,       // the client's default
    NODE_BULK_ENTRIES_MAX = 64,   // a power of two, as entries is
    NODE_BULK_IO = 128 * 1024,    // most bytes of one entry, and the default each
    NODE_BULK_DATA_MAX = 4 << 20, // of the data area
};

enum node_bulk_op : uint32_t { NODE_BULK_READ = 1, NODE_BULK_WRITE = 2 };

// A submission: head.op is a node_bulk_op. data is an offset in the data area;
// the whole of [data, data + length) lies in it. A completion is a queue_cqe:
// status 0 or a node_error, count the bytes moved, at most NODE_BULK_IO.
struct node_sqe {
    struct queue_sqe head;
    uint64_t offset, length, data;
};
static_assert(sizeof(struct node_sqe) == 40);

struct node_bulk_layout {
    struct ring_shape sq, cq; // the submission ring is at 0
    size_t cq_at, data_at, size;
};

// False if entries or data_size is out of bounds.
static inline bool node_bulk_layout(uint32_t entries, uint64_t data_size,
                                    struct node_bulk_layout *l)
{
    if (!entries || entries > NODE_BULK_ENTRIES_MAX || entries & (entries - 1) || !data_size ||
        data_size > NODE_BULK_DATA_MAX)
        return false;
    l->sq = (struct ring_shape){
        .slot_size = sizeof(struct node_sqe), .slot_count = entries, .format = NODE_SQ_FORMAT};
    l->cq = (struct ring_shape){
        .slot_size = sizeof(struct queue_cqe), .slot_count = entries, .format = NODE_CQ_FORMAT};
    // Each ring starts a cache line, and the data a page.
    l->cq_at = (ring_bytes(&l->sq) + 63) & ~(size_t)63;
    l->data_at = (l->cq_at + ring_bytes(&l->cq) + 4095) & ~(size_t)4095;
    l->size = l->data_at + data_size;
    return true;
}
