// SPDX-License-Identifier: BSD-2-Clause
// gate's decisions (M05-1 §3.2, §4.1, §6). No I/O.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <gateconn/gateconn.h>

// The status of a reply.
enum gp_status : uint32_t {
    GP_OK,
    GP_DENIED,    // the key's roles do not allow it
    GP_NOT_BUILT, // an operation of a later step of the milestone
    GP_BUSY,
    GP_BAD,    // no such operation, or wrong arguments
    GP_FAILED, // it was tried and did not work
};

// ---- the limits (§6) ----

#define GP_UNCONFIRMED 8 // connections with no record opened yet
#define GP_PER_SOURCE 4  // of them, from one source
#define GP_CONFIRMED 8
#define GP_SLOTS (GP_UNCONFIRMED + GP_CONFIRMED)
#define GP_AGE_MAX (UINT64_C(24) * 3600 * GC_SECOND)

struct gp_peer {
    bool used, confirmed;
    uint8_t roles;   // once confirmed
    uint64_t source; // what gp_source gave
    uint64_t order;  // of accepting: the smaller is the older
};

// A new call from `source`: the slot to close first, or -1. A source at its
// bound loses its own oldest; when all are taken, the oldest of all goes.
int gp_evict(const struct gp_peer *peer, unsigned count, uint64_t source);
// A first record has opened: whether a key with these roles may keep the
// connection. One of the confirmed is kept for an admin.
bool gp_may_confirm(const struct gp_peer *peer, unsigned count, unsigned roles);

// "address!port", as net's remote file gives it. What counts as one source: an
// IPv4 address, or an IPv6 /64 (M05-1 §6).
bool gp_source(const char *text, size_t n, uint64_t *source);

// ---- refusals (§4.1) ----

#define GP_REFUSAL_PERIOD (10 * GC_SECOND)

struct gp_refusals {
    uint64_t next; // when a line may be written again
    uint32_t count;
};

void gp_refused(struct gp_refusals *r);
// The count to log now, or 0. It starts the next period.
uint32_t gp_refusals_due(struct gp_refusals *r, uint64_t now);
// When to ask again; GC_NEVER with nothing counted.
uint64_t gp_refusals_deadline(const struct gp_refusals *r);

// ---- trust and untrust ----

struct gp_trust_change {
    enum gp_status status;
    bool changed;           // the list is to be written
    uint8_t key[NOISE_KEY]; // whose, when changed
    bool close;             // that key's connections are to be closed
    const char *text;       // for the reply
};

// op is GC_OP_TRUST or GC_OP_UNTRUST and the request has parsed for it.
struct gp_trust_change gp_trust(struct gw_trust *t, enum gc_op op, const struct gw_request *r);
