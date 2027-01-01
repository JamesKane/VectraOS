// SPDX-License-Identifier: BSD-2-Clause
// A DHCP client (RFC 2131) for one interface, with the address checked before it
// is used (services §4.2). It configures the interface itself and says what it
// got. No calls: datagrams in through dhcp_input, the time through dhcp_tick.
#pragma once
#include <inet/udp.h>

#define DHCP_CLIENT_PORT 68
#define DHCP_SERVER_PORT 67
#define DHCP_DNS_MAX 2

enum dhcp_state : uint8_t {
    DHCP_OFF,
    DHCP_SELECTING,
    DHCP_REQUESTING,
    DHCP_CHECKING,
    DHCP_BOUND,
    DHCP_RENEWING,
    DHCP_REBINDING,
    DHCP_REBOOTING, // asking to keep what it had
    DHCP_WAITING,   // after declining an address
};

struct dhcp_lease {
    uint32_t address, router, server;
    uint32_t dns[DHCP_DNS_MAX];
    unsigned prefix, dns_count;
    uint32_t seconds; // all ones: for ever
};

struct dhcp_ops {
    // The interface is configured with this lease, or has lost it (null).
    void (*changed)(void *ctx, const struct dhcp_lease *lease);
    void *ctx;
};

struct dhcp {
    enum dhcp_state state;
    struct inet *inet;
    struct dhcp_ops ops;
    struct dhcp_lease lease, offer;
    uint32_t xid;
    uint8_t secret[32]; // what the ids and jitter are drawn from
    uint64_t drawn;
    unsigned tries, probes;
    uint32_t offer_renew, offer_rebind;       // the server's times, while checking
    uint64_t next;                            // when to act again
    uint64_t asked, renew_at, rebind_at, end; // of the lease
};

// secret is random, fresh at each start: the transaction ids must not be told
// from the ones before, which everyone on the link has seen.
void dhcp_start(struct dhcp *d, struct inet *inet, const struct dhcp_ops *ops,
                const uint8_t secret[32], uint64_t now);
// A datagram that came to DHCP_CLIENT_PORT.
void dhcp_input(struct dhcp *d, const struct inet_udp *udp, uint64_t now);
void dhcp_tick(struct dhcp *d, uint64_t now);
uint64_t dhcp_deadline(const struct dhcp *d);
// For an address set by hand: forgets the lease and says nothing more. The
// interface is the caller's to configure.
void dhcp_stop(struct dhcp *d);
// The link came back: ask to keep the lease there was.
void dhcp_link_up(struct dhcp *d, uint64_t now);
