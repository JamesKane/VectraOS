// SPDX-License-Identifier: BSD-2-Clause
// The dispatcher (system §3.4): the one server model. One thread waits on one
// wait set for endpoints (and so every badged connection to them), Signals,
// calls in flight, sessions' events, timers and wakes from other threads, and
// runs a callback for each. A callback must not wait for another service: it
// starts a call and is called again when the reply is there. In debug builds a
// waiting session call from a callback or a request handler panics.
//
// Everything here but dispatch_wake belongs to the dispatcher's thread.
#pragma once
#include <session/session.h>

#define DISPATCH_SOURCES 62u // one of the set's 63 is the wake Signal

struct dispatcher;

struct dispatch_config {
    // Nanoseconds on the counter clock, for timers. Null on a machine: the
    // support page's counter.
    uint64_t (*now)(void *ctx);
    void (*woken)(void *ctx); // after dispatch_wake; may be null
    void *ctx;                // of both
};

// A timer. The owner holds it; it fires once for each arm.
struct dispatch_timer {
    struct dispatch_timer *next;
    uint64_t deadline, leeway;
    void (*fire)(struct dispatch_timer *t);
    bool armed;
};

struct dispatch_source {
    uint8_t kind; // 0: free
    uint32_t generation;
    struct handle handle;
    uint64_t mask;
    union {
        void (*ready)(void *ctx, uint64_t bits);
        void (*event)(void *ctx, struct queue_event *event);
    } run;
    void (*gone)(void *ctx); // of a session's events
    void *ctx;
    struct session_server *server;
    struct session_client *client;
};

struct dispatcher {
    struct dispatch_config config;
    struct handle set, wake;
    struct dispatch_timer *timers; // soonest first
    bool stop;
    struct dispatch_source source[DISPATCH_SOURCES];
    struct queue_event event;
};

enum vx_status dispatch_init(struct dispatcher *d, const struct dispatch_config *config);
void dispatch_close(struct dispatcher *d);

// Each of these gives an id (0 or more) for dispatch_remove, or a status
// negated: VX_LIMIT when the set is full.

// Calls ready while any of the mask's bits of the source are there; the
// callback must take them away. The handle stays the caller's.
int dispatch_add(struct dispatcher *d, struct handle source, uint64_t mask,
                 void (*ready)(void *ctx, uint64_t bits), void *ctx);
// A Signal: the bits are taken before the call.
int dispatch_signal(struct dispatcher *d, struct handle signal, uint64_t mask,
                    void (*ready)(void *ctx, uint64_t bits), void *ctx);
// A call in flight (wire_call.pending): once, when the reply is there or the
// call has ended. The source is removed first. Remove it if cancelling.
int dispatch_call(struct dispatcher *d, struct handle pending,
                  void (*ready)(void *ctx, uint64_t bits), void *ctx);
// A server's endpoint: its calls and notices are dealt with as they come.
int dispatch_server(struct dispatcher *d, struct session_server *server);
// An attached client's events, each given to `event`; gone when the server
// ends the session, after which the source is removed.
int dispatch_events(struct dispatcher *d, struct session_client *client,
                    void (*event)(void *ctx, struct queue_event *event), void (*gone)(void *ctx),
                    void *ctx);
void dispatch_remove(struct dispatcher *d, int id);

void dispatch_timer_arm(struct dispatcher *d, struct dispatch_timer *t, uint64_t deadline,
                        uint64_t leeway, void (*fire)(struct dispatch_timer *t));
void dispatch_timer_cancel(struct dispatcher *d, struct dispatch_timer *t);

// From any thread of the program: `woken` runs on the dispatcher's.
enum vx_status dispatch_wake(struct dispatcher *d);

// One wait, and everything it found. VX_TIMED_OUT (or VX_WOULD_BLOCK on a poll)
// if the deadline came with nothing to do.
enum vx_status dispatch_step(struct dispatcher *d, uint64_t deadline);
// Steps until dispatch_stop, or a wait fails.
enum vx_status dispatch_run(struct dispatcher *d);
void dispatch_stop(struct dispatcher *d);
