// SPDX-License-Identifier: BSD-2-Clause
// Sleeping and waking for rings between domains (kernel §3.11). Each side of a
// channel waits on a Signal of its own and holds a Doorbell onto the other's.
// The Doorbell's gone bits are the only notice of the peer's death. The memory,
// the rings and the handles are the caller's.
//
// The side that makes the channel creates, for each side, a Signal and a
// Doorbell on it with these two bits, and gives the peer its own Signal (to
// wait on) and the Doorbell onto the maker's. It then closes what it gave.
#pragma once
#include <ring/ring.h>
#include <sys/sys.h>

#define RINGBELL_RING UINT64_C(1) // a Doorbell's ring bits
#define RINGBELL_GONE UINT64_C(2) // and its gone bits

struct ringbell {
    struct handle signal; // this side's, waited on
    struct handle bell;   // onto the peer's Signal
    bool gone;            // the peer's Doorbell has closed
};

// After publish or release, with what they said about the peer.
static inline void ringbell_notify(const struct ringbell *b, bool ring_peer)
{
    if (ring_peer)
        vx_doorbell_ring(b->bell);
}

// Returns when one of the rings this side uses has something to do (an entry to
// consume or room to produce), sleeping if none has. One Signal serves them all.
// VX_OK: look again. VX_REVOKED: the peer is gone and no ring has anything left
// to do. VX_INVALID: the peer broke a ring. Otherwise what the wait answered
// (VX_TIMED_OUT, VX_CANCELED). One thread at a time.
enum vx_status ringbell_wait(struct ringbell *b, struct ring *const *rings, unsigned count,
                             uint64_t deadline);
