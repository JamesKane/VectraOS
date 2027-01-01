// SPDX-License-Identifier: BSD-2-Clause
// One connection of the remote loop (M05-1 §4.1). The caller moves the bytes
// and tells the time in nanoseconds; on the node it also asks factotum for the
// handshake, which is why the node's side stops at message 1.
#pragma once
#include <gatewire/gatewire.h>

#define GC_SECOND UINT64_C(1000000000)
#define GC_OPEN_DEADLINE (10 * GC_SECOND) // accept to request (§6)
#define GC_PING_AFTER (30 * GC_SECOND)    // with nothing sent
#define GC_PINGS 3                        // unanswered, then closed
// The node's buffer until the request is open: the largest request record.
#define GC_REQUEST_BUFFER (1 + GW_REQUEST_MAX + CRYPTO_TAG)
#define GC_NEVER UINT64_MAX

enum gc_event : uint8_t {
    GC_MORE,     // all of the input is used
    GC_MESSAGE1, // node: item.data is it; answer with gc_accept or close
    GC_MESSAGE2, // gc_dial: item.data is it; answer with gc_keys or close
    GC_OPEN,     // host: the handshake is done; send the request
    GC_REQUEST,  // node
    GC_REPLY,    // host: item.status and item.data, the text
    GC_DATA,
    GC_END,
    GC_EXIT,  // host: item.status
    GC_CLOSE, // close with no reply; item.why says what happened
};

struct gc_item {
    const uint8_t *data; // in the connection's buffer, until the next call
    size_t length;
    uint32_t status;
    const char *why;
};

enum gc_state : uint8_t {
    GC_WANT_MESSAGE1,
    GC_WANT_ACCEPT, // factotum has message 1
    GC_WANT_MESSAGE2,
    GC_WANT_KEYS, // factotum has message 2
    GC_WANT_REQUEST,
    GC_WANT_REPLY,
    GC_RUNNING,
    GC_CLOSED,
};

struct gc {
    enum gw_side side;
    enum gc_state state;
    struct gw_reader reader;
    struct noise handshake; // the host's; the node's is factotum's
    struct noise_transport keys;
    uint64_t deadline; // of the opening
    uint64_t sent;     // when anything was last sent
    unsigned pings;    // since anything was last received
    bool pong_due;
    bool dialled; // a host whose key is elsewhere
    bool their_end, our_end;
};

// A node's side of an accepted connection. The buffer holds one message; it may
// be small until the request (GC_REQUEST_BUFFER) and changed by gc_buffer.
void gc_node(struct gc *c, uint8_t *buffer, size_t capacity, uint64_t now);
// A host's side. Writes message 1, framed, to `out`, GW_PREFIX + NOISE_MESSAGE1
// bytes. `ephemeral` is 32 fresh random bytes.
void gc_host(struct gc *c, uint8_t *buffer, size_t capacity, const uint8_t key[NOISE_KEY],
             const uint8_t node_public[NOISE_KEY], const uint8_t ephemeral[NOISE_KEY],
             uint8_t out[GW_PREFIX + NOISE_MESSAGE1], uint64_t now);
// A host's side whose private key is elsewhere (an import, with factotum):
// message 1 was made there. Writes it, framed, to `out`.
void gc_dial(struct gc *c, uint8_t *buffer, size_t capacity, const uint8_t message1[NOISE_MESSAGE1],
             uint8_t out[GW_PREFIX + NOISE_MESSAGE1], uint64_t now);
// After GC_MESSAGE2: the keys made of it. The request may then be sent.
void gc_keys(struct gc *c, const struct noise_transport *keys);
// To a larger one. What has come of a record moves with it.
void gc_buffer(struct gc *c, uint8_t *buffer, size_t capacity);

// Takes from *data, moving it on, up to one event. Call until GC_MORE.
enum gc_event gc_input(struct gc *c, const uint8_t **data, size_t *n, struct gc_item *item);

// The node, after GC_MESSAGE1 and with the host's key found in the list: writes
// message 2, framed, and takes the keys factotum gave.
void gc_accept(struct gc *c, const uint8_t message2[NOISE_MESSAGE2],
               const struct noise_transport *keys, uint8_t out[GW_PREFIX + NOISE_MESSAGE2],
               uint64_t now);

// Seals one record into `out` (GW_PREFIX + 1 + n + CRYPTO_TAG bytes); body may
// already be at out + GW_PREFIX + 1. 0 when this side may not send it now.
size_t gc_send(struct gc *c, enum gw_type type, const void *body, size_t n, uint8_t *out,
               size_t capacity, uint64_t now);
// The ping or pong to send now, framed; 0 when there is none.
#define GC_CONTROL (GW_PREFIX + 1 + CRYPTO_TAG)
size_t gc_control(struct gc *c, uint8_t *out, size_t capacity, uint64_t now);
// Closes the connection when it has run out of time, and says why; else null.
const char *gc_expired(struct gc *c, uint64_t now);
// When to call gc_control and gc_expired again.
uint64_t gc_deadline(const struct gc *c);
// Forgets the keys.
void gc_close(struct gc *c);

// The operations (§3.2).
enum gc_op : uint8_t {
    GC_OP_STATUS,
    GC_OP_LOG,
    GC_OP_PANIC_RECORD,
    GC_OP_PUSH,
    GC_OP_RUN,
    GC_OP_WARMBOOT,
    GC_OP_REBOOT,
    GC_OP_UPDATE,
    GC_OP_UPDATE_LOADER,
    GC_OP_COMMIT,
    GC_OP_ROLLBACK,
    GC_OP_TRUST,
    GC_OP_UNTRUST,
    GC_OP_EXPORT, // then 9P2000 both ways, as data records
    GC_OPS
};

struct gc_op_info {
    const char *name;
    uint8_t role; // GW_ROLE_*
    uint8_t min_args, max_args;
    bool from_host; // data flows host to node
    bool alone;     // one at a time over all connections
};

const struct gc_op_info *gc_op_info(enum gc_op op);
// False for an operation there is not, or the wrong number of arguments.
[[nodiscard]] bool gc_op_parse(const struct gw_request *r, enum gc_op *op);
