// SPDX-License-Identifier: BSD-2-Clause
// The provider's side of claims. Holders are counted: a thing goes off only
// when no claim has it enabled, and a claim that ends, by its consumer's will
// or death, takes its share with it. A provider that restarts reads what its
// hardware is doing and turns nothing off until a holder that it counted again
// lets go.
#pragma once
#include <claim/claim.h>
#include <session/session.h>

#define CLAIM_SESSIONS 32u
#define CLAIM_PULSE_MAX_US 100000u

enum claim_kind : uint32_t {
    CLAIM_POWER = 1, // a domain, supply or gate
    CLAIM_CLOCK = 2, // its rate
    CLAIM_RESET = 3,
};

// The cookie of the badge that is a claim on (kind, id): what devmgr mints.
static inline uint64_t claim_cookie(enum claim_kind kind, uint32_t id)
{
    return (uint64_t)kind << 32 | id;
}

// The hardware. Calls for a kind the provider does not have may be null.
struct claim_hw {
    // Whether there is such a thing.
    bool (*has)(void *ctx, enum claim_kind kind, uint32_t id);
    // Turns it on or off. False: it cannot be.
    bool (*power)(void *ctx, uint32_t id, bool on);
    uint64_t (*rate)(void *ctx, uint32_t id);
    bool (*set_rate)(void *ctx, uint32_t id, uint64_t hz);
    bool (*line)(void *ctx, uint32_t id, bool asserted);
    void (*sleep_us)(void *ctx, uint32_t us);
    void *ctx;
};

struct claim {
    bool enabled; // this claim holds its thing on
};

struct claim_server {
    struct session_server carriage;
    struct session session[CLAIM_SESSIONS];
    struct claim claim[CLAIM_SESSIONS];
    const struct claim_hw *hw;
};

void claim_server_init(struct claim_server *s, struct handle self, struct handle endpoint,
                       const struct claim_hw *hw);
// How many claims hold (kind, id), and how many of them have it on.
unsigned claim_holders(const struct claim_server *s, enum claim_kind kind, uint32_t id,
                       unsigned *enabled);
