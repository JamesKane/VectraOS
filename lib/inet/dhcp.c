// SPDX-License-Identifier: BSD-2-Clause
#include <inet/dhcp.h>
#include <rt/string.h>
#include <sha256/sha256.h>

#include "bytes.h"

#define BOOTP 236
#define COOKIE UINT32_C(0x63825363)
#define SECOND UINT64_C(1000000000)

#define DISCOVER 1
#define OFFER 2
#define REQUEST 3
#define DECLINE 4
#define ACKNOWLEDGE 5
#define NAK 6

#define PROBES 2

static uint32_t draw(struct dhcp *d)
{
    uint8_t digest[32];
    struct sha256 hash;
    sha256_init(&hash);
    sha256_update(&hash, d->secret, sizeof d->secret);
    sha256_update(&hash, (const uint8_t *)&d->drawn, sizeof d->drawn);
    sha256_final(&hash, digest);
    d->drawn++;
    return be32(digest);
}

// 4, 8, 16, 32 then 64 seconds, each within a second either way.
static uint64_t backoff(struct dhcp *d)
{
    unsigned step = d->tries < 4 ? d->tries : 4;
    return ((uint64_t)4 << step) * SECOND - SECOND + draw(d) % 2000 * (SECOND / 1000);
}

static size_t option(uint8_t *at, uint8_t code, uint32_t value, unsigned bytes)
{
    at[0] = code;
    at[1] = (uint8_t)bytes;
    for (unsigned i = 0; i < bytes; i++)
        at[2 + i] = (uint8_t)(value >> (8 * (bytes - 1 - i)));
    return 2 + bytes;
}

static void send(struct dhcp *d, uint8_t type, uint64_t now)
{
    uint8_t m[300] = {0};
    bool bound = d->state == DHCP_RENEWING || d->state == DHCP_REBINDING;
    m[0] = 1; // a request
    m[1] = 1; // Ethernet
    m[2] = INET_MAC;
    put_be32(m + 4, d->xid);
    if (bound)
        put_be32(m + 12, d->lease.address);
    else
        put_be16(m + 10, 0x8000); // answer by broadcast: we have no address
    memcpy(m + 28, d->inet->mac, INET_MAC);
    put_be32(m + BOOTP, COOKIE);
    size_t n = BOOTP + 4;
    n += option(m + n, 53, type, 1);
    if (d->state == DHCP_REQUESTING || type == DECLINE) {
        n += option(m + n, 50, d->offer.address, 4);
        n += option(m + n, 54, d->offer.server, 4);
    } else if (d->state == DHCP_REBOOTING) {
        n += option(m + n, 50, d->lease.address, 4);
    }
    if (type != DECLINE) {
        m[n++] = 55; // what we want to be told
        m[n++] = 3;
        m[n++] = 1, m[n++] = 3, m[n++] = 6;
    }
    m[n++] = 255;
    struct inet_addr to = inet_v4(d->state == DHCP_RENEWING ? d->lease.server : INET_BROADCAST);
    struct inet_addr from = inet_v4(d->inet->address); // 0.0.0.0 until there is one
    (void)inet_udp_send(d->inet, DHCP_CLIENT_PORT, &from, &to, DHCP_SERVER_PORT, m, sizeof m, now);
}

static void ask(struct dhcp *d, enum dhcp_state state, uint64_t now)
{
    d->state = state;
    d->tries = 0;
    d->xid = draw(d);
    d->asked = now;
    send(d, state == DHCP_SELECTING ? DISCOVER : REQUEST, now);
    d->next = now + backoff(d);
}

static void drop_lease(struct dhcp *d)
{
    if (!d->lease.address)
        return;
    d->lease = (struct dhcp_lease){};
    inet_configure(d->inet, 0, 0, 0);
    d->ops.changed(d->ops.ctx, nullptr);
}

static void restart(struct dhcp *d, uint64_t now)
{
    drop_lease(d);
    ask(d, DHCP_SELECTING, now);
}

void dhcp_start(struct dhcp *d, struct inet *inet, const struct dhcp_ops *ops,
                const uint8_t secret[32], uint64_t now)
{
    *d = (struct dhcp){.inet = inet, .ops = *ops};
    memcpy(d->secret, secret, sizeof d->secret);
    inet_configure(inet, 0, 0, 0);
    ask(d, DHCP_SELECTING, now);
}

void dhcp_stop(struct dhcp *d)
{
    d->state = DHCP_OFF;
    d->lease = (struct dhcp_lease){};
    inet_probe(d->inet, 0);
}

void dhcp_link_up(struct dhcp *d, uint64_t now)
{
    if (d->state == DHCP_BOUND || d->state == DHCP_RENEWING || d->state == DHCP_REBINDING)
        ask(d, DHCP_REBOOTING, now);
    else if (d->state != DHCP_OFF && d->state != DHCP_WAITING)
        ask(d, DHCP_SELECTING, now);
}

static unsigned prefix_of(uint32_t mask)
{
    unsigned n = 0;
    for (; mask & 0x80000000u; mask <<= 1)
        n++;
    return mask ? 0 : n; // a mask with holes is no mask
}

// The message type, and what it says into *lease. 0: not one for us.
static uint8_t parse(struct dhcp *d, const uint8_t *m, size_t length, struct dhcp_lease *lease,
                     uint32_t *renew, uint32_t *rebind)
{
    if (length < BOOTP + 4 || m[0] != 2 || m[1] != 1 || m[2] != INET_MAC || be32(m + 4) != d->xid ||
        memcmp(m + 28, d->inet->mac, INET_MAC) != 0 || be32(m + BOOTP) != COOKIE)
        return 0;
    *lease = (struct dhcp_lease){.address = be32(m + 16), .prefix = 24};
    *renew = *rebind = 0;
    uint8_t type = 0;
    for (size_t i = BOOTP + 4; i < length && m[i] != 255;) {
        if (!m[i]) {
            i++;
            continue;
        }
        if (length - i < 2 || m[i + 1] > length - i - 2)
            return 0;
        uint8_t code = m[i], n = m[i + 1];
        const uint8_t *v = m + i + 2;
        uint32_t word = n >= 4 ? be32(v) : 0;
        if (code == 53 && n == 1)
            type = v[0];
        else if (code == 54 && n == 4)
            lease->server = word;
        else if (code == 51 && n == 4)
            lease->seconds = word;
        else if (code == 58 && n == 4)
            *renew = word;
        else if (code == 59 && n == 4)
            *rebind = word;
        else if (code == 1 && n == 4 && prefix_of(word))
            lease->prefix = prefix_of(word);
        else if (code == 3 && n >= 4)
            lease->router = word;
        else if (code == 6) {
            for (unsigned k = 0; k + 4 <= n && lease->dns_count < DHCP_DNS_MAX; k += 4)
                lease->dns[lease->dns_count++] = be32(v + k);
        }
        i += 2u + n;
    }
    // An address a host can have.
    uint32_t a = lease->address;
    if (type != NAK && (!a || a == INET_BROADCAST || a >> 28 == 0xE || a >> 24 == 127))
        return 0;
    return type;
}

// The lease's times run from when it was asked for.
static void set_times(struct dhcp *d, uint32_t renew, uint32_t rebind)
{
    uint32_t all = d->lease.seconds;
    if (all == UINT32_MAX) {
        d->renew_at = d->rebind_at = d->end = INET_NEVER;
        return;
    }
    if (all < 30)
        all = 30;
    if (!rebind || rebind >= all)
        rebind = (uint32_t)((uint64_t)all * 7 / 8);
    if (!renew || renew >= rebind)
        renew = all / 2 < rebind ? all / 2 : rebind / 2;
    d->renew_at = d->asked + renew * SECOND;
    d->rebind_at = d->asked + rebind * SECOND;
    d->end = d->asked + all * SECOND;
}

static void bind(struct dhcp *d)
{
    d->state = DHCP_BOUND;
    d->next = d->renew_at;
}

void dhcp_input(struct dhcp *d, const struct inet_udp *udp, uint64_t now)
{
    if (udp->source_port != DHCP_SERVER_PORT)
        return;
    struct dhcp_lease got;
    uint32_t renew, rebind;
    uint8_t type = parse(d, udp->data, udp->length, &got, &renew, &rebind);
    if (d->state == DHCP_SELECTING) {
        if (type != OFFER || !got.server)
            return;
        d->offer = got;
        d->state = DHCP_REQUESTING;
        d->tries = 0;
        d->asked = now;
        send(d, REQUEST, now);
        d->next = now + backoff(d);
        return;
    }
    if (d->state != DHCP_REQUESTING && d->state != DHCP_RENEWING && d->state != DHCP_REBINDING &&
        d->state != DHCP_REBOOTING)
        return;
    if (type == NAK) {
        // Only the server asked, or the one that gave the lease, may say no.
        uint32_t asked = d->state == DHCP_REQUESTING ? d->offer.server : d->lease.server;
        if (got.server != asked)
            return;
        restart(d, now);
        return;
    }
    if (type != ACKNOWLEDGE)
        return;
    if (!got.server)
        got.server = d->state == DHCP_REQUESTING ? d->offer.server : d->lease.server;
    if (d->state == DHCP_REQUESTING) {
        d->offer = got;
        d->lease = (struct dhcp_lease){};
        d->state = DHCP_CHECKING;
        d->probes = 1;
        d->next = now + SECOND;
        d->offer_renew = renew;
        d->offer_rebind = rebind;
        inet_probe(d->inet, got.address);
        return;
    }
    if (got.address != d->lease.address) {
        restart(d, now);
        return;
    }
    d->lease = got;
    inet_configure(d->inet, got.address, got.prefix, got.router);
    set_times(d, renew, rebind);
    bind(d);
    d->ops.changed(d->ops.ctx, &d->lease);
}

void dhcp_tick(struct dhcp *d, uint64_t now)
{
    if (d->state == DHCP_OFF)
        return;
    if (d->state == DHCP_CHECKING) {
        if (d->inet->probe_answered) {
            inet_probe(d->inet, 0);
            send(d, DECLINE, now);
            d->state = DHCP_WAITING;
            d->next = now + 10 * SECOND;
        } else if (now >= d->next && d->probes < PROBES) {
            d->probes++;
            d->next = now + SECOND;
            inet_probe(d->inet, d->offer.address);
        } else if (now >= d->next) {
            inet_probe(d->inet, 0);
            d->lease = d->offer;
            inet_configure(d->inet, d->lease.address, d->lease.prefix, d->lease.router);
            set_times(d, d->offer_renew, d->offer_rebind);
            bind(d);
            d->ops.changed(d->ops.ctx, &d->lease);
        }
        return;
    }
    bool holding = d->state == DHCP_BOUND || d->state == DHCP_RENEWING ||
                   d->state == DHCP_REBINDING || d->state == DHCP_REBOOTING;
    if (holding && d->lease.address && now >= d->end) {
        restart(d, now);
        return;
    }
    if (d->state == DHCP_RENEWING && now >= d->rebind_at) {
        ask(d, DHCP_REBINDING, now);
        return;
    }
    if (now < d->next)
        return;
    if (d->state == DHCP_BOUND) {
        ask(d, DHCP_RENEWING, now);
        return;
    }
    if (d->state == DHCP_WAITING) {
        ask(d, DHCP_SELECTING, now);
        return;
    }
    d->tries++;
    if (d->state == DHCP_REQUESTING && d->tries >= 4) {
        ask(d, DHCP_SELECTING, now);
        return;
    }
    if (d->state == DHCP_REBOOTING && d->tries >= 2) {
        // No server says no: it is kept, and renewed in its turn.
        bind(d);
        if (d->next <= now)
            d->next = now + 60 * SECOND;
        return;
    }
    send(d, d->state == DHCP_SELECTING ? DISCOVER : REQUEST, now);
    d->next = now + backoff(d);
}

uint64_t dhcp_deadline(const struct dhcp *d)
{
    if (d->state == DHCP_OFF)
        return INET_NEVER;
    if (d->state == DHCP_CHECKING || !d->lease.address)
        return d->next;
    return d->next < d->end ? d->next : d->end;
}
