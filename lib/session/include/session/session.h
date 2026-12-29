// SPDX-License-Identifier: BSD-2-Clause
// The one carriage (system §3.3). A client attaches a session to a server's
// badge (or endpoint): a Memory of a request half, a reply half and an event
// queue, a Doorbell on the client's Signal, and a badge of the session's own,
// which every call then goes through. A small message rides in the call's
// words, a larger one in the half.
//
// Both ends are here behind the interfaces of wire/rpc.h: a client is a
// wire_client for generated stubs, a server dispatches to generated handlers.
// The peer is hostile: whatever it writes is copied once and checked.
//
// A client belongs to one thread, and so does a server with its sessions.
#pragma once
#include <queue/queue.h>
#include <wire/rpc.h>

#define SESSION_HALF_DEFAULT (64u * 1024)
#define SESSION_HALF_MAX (2u * 1024 * 1024)
#define SESSION_HALF_MIN 4096u
#define SESSION_CALLS 32u         // in flight on one session
#define SESSION_REPLY_ROOM 16384u // of a started call, unless the client says
// Set in the cookie of a session's badge, and in none the launcher mints.
#define SESSION_COOKIE (UINT64_C(1) << 63)

// A client's Signal bits for a session that has its own.
#define SESSION_RING UINT64_C(1)
#define SESSION_GONE UINT64_C(2)

// ---- what travels in the words (both ends, and tests) ----

// A call's tag: one of these, and in the top half a length in bytes.
enum session_request : uint32_t {
    SESSION_ATTACH = 1, // words: the schema hash (4), half size; handles:
                        // Memory, Doorbell
    SESSION_INLINE = 2, // words: reply room, the message; handles
    SESSION_HALF = 3,   // words: reply room, offset << 32 | length; handles
};
// The reply room is offset << 32 | size, in the reply half; size 0: none.
enum session_reply : uint32_t {
    SESSION_ATTACHED = 1,     // handle: the session badge
    SESSION_REPLY_INLINE = 2, // words: the message; handles
    SESSION_REPLY_HALF = 3,   // words: length, at the room given; handles
    SESSION_REFUSED = 4,      // words: enum session_refusal
};
enum session_refusal : uint64_t {
    SESSION_MALFORMED = 1, // VX_INVALID
    SESSION_NO_SESSION,    // VX_REVOKED
    SESSION_TOO_BIG,       // VX_LIMIT
    SESSION_HAS_SESSION,   // VX_BUSY
    SESSION_SCHEMA,        // VX_UNSUPPORTED: the two were built apart
    SESSION_NO_ROOM,       // VX_NO_MEMORY: the server takes no more sessions
    SESSION_NOT_GRANTED,   // VX_NO_RIGHTS: the badge is not one the server serves
};

static inline uint64_t session_tag(uint32_t kind, size_t length)
{
    return (uint64_t)length << 32 | kind;
}

// Not zero while this thread runs a request handler or a dispatcher callback. A
// call that waits then panics in debug builds (system §3.4): start it and
// answer later.
extern _Thread_local unsigned session_handler_depth;

// ---- client ----

struct session_client_config {
    struct handle self;    // this domain, to map the session's memory
    struct handle service; // the badge or endpoint to attach to; stays the caller's
    const struct wire_protocol *protocol;
    uint32_t half; // 0: SESSION_HALF_DEFAULT
    // The Signal the server rings. None: the session makes its own.
    struct handle signal;
    uint64_t ring_bits, gone_bits; // with a signal of the caller's
};

struct session_extent {
    uint32_t offset, size;
};

struct session_flight {
    bool used;
    struct session_extent request, reply;
};

struct session_client {
    struct wire_client wire; // what generated stubs take
    struct session_client_config config;
    // The room a started call leaves for a reply of no fixed size.
    uint32_t reply_room;
    struct handle session, memory, signal; // session: zero until attached
    bool own_signal, gone;
    uint32_t epoch; // of the attachment: a call started before a close is over
    uint8_t *base;
    uint32_t half;
    struct queue_consumer events;
    struct session_flight flight[SESSION_CALLS];
    uint8_t tx[WIRE_MAX] __attribute__((aligned(8)));
};

void session_client_init(struct session_client *c, const struct session_client_config *config);
// Attaches, if not yet; the first call does so too, waiting. VX_UNSUPPORTED: the
// server speaks another protocol.
enum vx_status session_client_attach(struct session_client *c, uint64_t deadline);
// Ends the session: the server is told. Calls in flight must be cancelled or
// finished first. The client may attach again.
void session_client_close(struct session_client *c);
// The server has ended the session, or died.
bool session_client_gone(struct session_client *c);

// The next event. False: none, or the queue is broken.
bool session_client_next(struct session_client *c, struct queue_event *out);
// Runs the handler in `ops` (generated) for an edge or state event.
enum vx_status session_client_event(struct session_client *c, const void *ops, void *ctx,
                                    struct queue_event *event);
// Before waiting on the Signal for events: false if there is one.
bool session_client_wait_begin(struct session_client *c);
void session_client_wait_end(struct session_client *c);

// ---- server ----

struct session;
struct session_server;

struct session_server_config {
    struct handle self;
    struct handle endpoint; // held with REPLY; stays the caller's
    const struct wire_protocol *protocol;
    const void *ops; // generated; a handler's ctx is its struct session
    void *ctx;       // the service's
    // A session is new: false refuses it. May be null.
    enum session_refusal (*on_attach)(void *ctx, struct session *s); // 0: taken
    // It has ended, its held calls already dropped. May be null.
    void (*on_end)(void *ctx, struct session *s);
    // The sessions one badge may hold at once; 0: one. A server whose clients
    // copy their handles to children allows more (system §7.1). The unbadged
    // endpoint has no limit.
    uint32_t per_grant;
    // What the kernel sends that is no session's: DOMAIN_GONE, BADGE_GONE of a
    // badge the service made, a fault or pager call. A call's token is then the
    // service's to reply to or drop. May be null: notices are ignored and calls
    // dropped.
    void (*on_kernel)(void *ctx, struct vx_incoming *in);
};

// One client's. The server's owner provides them.
struct session {
    struct session_server *server;
    uint64_t cookie; // of its badge; 0: free
    uint64_t grant;  // the cookie the attach came through: who this is
    void *ctx;       // the service's, per session
    struct handle badge, bell, memory;
    uint8_t *base;
    uint32_t half;
    struct queue_producer events;
};

// A call kept to be answered later. Embed one in what remembers the call.
struct session_held {
    struct session_held *next, *previous;
    struct wire_responder responder;
    uint64_t session;
    // The caller cancelled, or the session ended: the call is dropped already.
    void (*gone)(struct session_held *h);
};

struct session_server {
    struct wire_server wire;
    struct session_server_config config;
    struct session *session;
    uint32_t sessions;
    struct session_held held; // a ring
    uint64_t next;            // of the sessions' cookies, from a random start
    uint8_t rx[WIRE_MAX] __attribute__((aligned(8)));
    uint8_t tx[WIRE_MAX] __attribute__((aligned(8)));
    uint8_t event[QUEUE_EVENT_MAX] __attribute__((aligned(8)));
};

void session_server_init(struct session_server *s, const struct session_server_config *config,
                         struct session *sessions, uint32_t count);
// Takes one call or notice from the endpoint and deals with it. VX_OK if there
// was one; otherwise what the receive answered.
enum vx_status session_server_receive(struct session_server *s, uint64_t deadline);
// The server's side of the end: the client sees "gone".
void session_end(struct session *s);
void session_server_close(struct session_server *s); // ends every session

// The most bytes the reply to a call may have: the room the caller left for it,
// or what fits the words. For a handler, before it answers or keeps the call.
uint32_t session_reply_room(const struct wire_responder *r);

// From a handler: takes the call to answer later.
void session_hold(struct session *s, struct session_held *h, struct wire_responder *responder,
                  void (*gone)(struct session_held *h));
// Gives it back to be answered, now.
struct wire_responder session_unhold(struct session_held *h);

// Events of the protocol (system §3.3). *value is the generated event struct.
enum queue_status session_post(struct session *s, const struct wire_method *event,
                               const void *value, uint64_t time);
enum queue_status session_post_state(struct session *s, unsigned key,
                                     const struct wire_method *event, const void *value,
                                     uint64_t time);
// Posts what was queued before the session, from on_attach.
void session_flush(struct session *s, struct queue_backlog *backlog);
