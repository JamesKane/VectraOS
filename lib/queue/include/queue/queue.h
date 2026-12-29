// SPDX-License-Identifier: BSD-2-Clause
// The queue library (system §3.3, §4.5; desktop §3.2): what every event queue
// and bulk ring in the system is made of. No system calls: the producer says
// when to ring, the consumer when it may sleep (kernel §3.11).
//
// An event queue has one producer and one consumer and carries two classes of
// event in one order. State events are latest-wins: a new value of a key
// replaces the one not yet read. Edge events are counted: when the reader is
// too far behind they are dropped and one QUEUE_LOST record stands for all of
// them. The producer never waits, and the consumer need not tell it anything.
//
// The area is QUEUE_AREA bytes: a ring of QUEUE_SLOTS entries, a slot for each
// state key, and blobs for events too long for an entry. Whoever makes the
// memory calls queue_create; each side then attaches.
#pragma once
#include <ring/ring.h>
#include <stddef.h>
#include <stdint.h>

#define QUEUE_AREA 16384u
#define QUEUE_SLOTS 64u
#define QUEUE_STATES 8u // state keys are 0 to 7
#define QUEUE_BLOBS 11u
#define QUEUE_STATE_MAX 240u // of a state event
#define QUEUE_EVENT_MAX 512u // of an edge event
#define QUEUE_BACKLOG 64u    // events held for a session not yet attached

enum queue_kind : uint16_t {
    QUEUE_EDGE = 1,
    QUEUE_STATE = 2,
    QUEUE_LOST = 3, // edges were dropped here: hold every key and button released
};

enum queue_status {
    QUEUE_OK,
    QUEUE_DROPPED, // the reader is behind; it will see (or has yet to see) LOST
    QUEUE_TOO_BIG,
    QUEUE_BROKEN, // the peer damaged the queue
};

// An event as the consumer takes it: a private copy.
struct queue_event {
    enum queue_kind kind;
    uint16_t key;  // of a state event
    uint32_t size; // 0 for QUEUE_LOST
    uint64_t time; // the producer's source time
    uint8_t data[QUEUE_EVENT_MAX] __attribute__((aligned(8)));
};

struct queue_producer {
    struct ring ring;
    uint8_t *area;
    // Ring positions, plus one, of entries the consumer may not have taken.
    uint64_t state_at[QUEUE_STATES], blob_at[QUEUE_BLOBS], lost_at;
    uint8_t kinds[QUEUE_SLOTS];
};

struct queue_consumer {
    struct ring ring;
    uint8_t *area;
};

// Writes the ring's header into a zeroed area of QUEUE_AREA bytes, 8-aligned.
void queue_create(void *area);
bool queue_producer_attach(struct queue_producer *p, void *area, size_t length);
bool queue_consumer_attach(struct queue_consumer *c, void *area, size_t length);

// *ring_peer is set if the consumer sleeps and must be woken.
enum queue_status queue_post_edge(struct queue_producer *p, const void *data, size_t size,
                                  uint64_t time, bool *ring_peer);
enum queue_status queue_post_state(struct queue_producer *p, unsigned key, const void *data,
                                   size_t size, uint64_t time, bool *ring_peer);

// False: nothing to take, the queue is broken (c->ring.broken), or a ring's
// worth of entries gave nothing: a caller that loops has a bound of its own.
bool queue_next(struct queue_consumer *c, struct queue_event *out);
// Before sleeping: false if there is something to take. queue_wait_end after
// waking, or when the sleep was not taken.
bool queue_wait_begin(struct queue_consumer *c);
void queue_wait_end(struct queue_consumer *c);

// What is posted before there is a queue (a session not yet attached), kept in
// order and posted by queue_backlog_flush.
struct queue_backlog {
    unsigned count;
    bool lost;
    struct {
        uint16_t kind, key;
        uint32_t size;
        uint64_t time;
        uint8_t data[QUEUE_EVENT_MAX];
    } entry[QUEUE_BACKLOG];
};

enum queue_status queue_backlog_post_edge(struct queue_backlog *b, const void *data, size_t size,
                                          uint64_t time);
enum queue_status queue_backlog_post_state(struct queue_backlog *b, unsigned key, const void *data,
                                           size_t size, uint64_t time);
// Empties the backlog into p.
void queue_backlog_flush(struct queue_backlog *b, struct queue_producer *p, bool *ring_peer);

// ---- bulk rings (system §4.5) ----

// Every submission and completion slot starts with one of these; a protocol's
// payload follows.
struct queue_sqe {
    uint32_t op, zero;
    uint64_t tag;
};
static_assert(sizeof(struct queue_sqe) == 16);

struct queue_cqe {
    uint64_t tag;
    int32_t status; // 0 or the protocol's error
    uint32_t count;
};
static_assert(sizeof(struct queue_cqe) == 16);
