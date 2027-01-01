// SPDX-License-Identifier: BSD-2-Clause
// IPv6 (RFC 8200), ICMPv6 (RFC 4443), neighbour discovery (RFC 4861), address
// autoconfiguration (RFC 4862) and DNS servers from a router (RFC 8106). The
// interface identifier is the card's MAC address (EUI-64). Nothing is
// fragmented or put together, and no multicast but neighbour discovery's.
#include <inet/udp.h>

#include "internal.h"

#define ICMP6_UNREACHABLE 1
#define ICMP6_TOO_BIG 2
#define ICMP6_TIME_EXCEEDED 3
#define ICMP6_PARAMETER 4
#define ICMP6_ECHO 128
#define ICMP6_ECHO_REPLY 129
#define ND_ROUTER_SOLICIT 133
#define ND_ROUTER_ADVERTISE 134
#define ND_SOLICIT 135
#define ND_ADVERTISE 136

#define NA_ROUTER 0x80
#define NA_SOLICITED 0x40
#define NA_OVERRIDE 0x20

#define OPT_SOURCE_MAC 1
#define OPT_TARGET_MAC 2
#define OPT_PREFIX 3
#define OPT_MTU 5
#define OPT_RDNSS 25

#define SOLICITS 3
#define SOLICIT_NS UINT64_C(4000000000)
#define SECONDS UINT64_C(1000000000)
#define TWO_HOURS (7200 * SECONDS)

static const struct inet_addr unspecified;
static const struct inet_addr all_nodes = {{0xff, 0x02, [15] = 1}};
static const struct inet_addr all_routers = {{0xff, 0x02, [15] = 2}};

static struct inet_addr solicited_node(const struct inet_addr *a)
{
    struct inet_addr g = {{0xff, 0x02, [11] = 1, [12] = 0xff}};
    memcpy(g.b + 13, a->b + 13, 3);
    return g;
}

static void multicast_mac(uint8_t mac[INET_MAC], const struct inet_addr *group)
{
    mac[0] = mac[1] = 0x33;
    memcpy(mac + 2, group->b + 12, 4);
}

static bool same_prefix(const struct inet_addr *a, const struct inet_addr *b, unsigned length)
{
    if (memcmp(a->b, b->b, length / 8) != 0)
        return false;
    return !(length % 8) || !((a->b[length / 8] ^ b->b[length / 8]) >> (8 - length % 8));
}

static bool usable(const struct inet6_address *a)
{
    return a->state == INET6_PREFERRED || a->state == INET6_DEPRECATED;
}

static struct inet6_address *address_of(struct inet *s, const struct inet_addr *address)
{
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        struct inet6_address *a = &s->six.address[i];
        if (a->state != INET6_NONE && inet_addr_eq(&a->address, address))
            return a;
    }
    return nullptr;
}

bool inet6_wants(const struct inet *s, const uint8_t mac[INET_MAC])
{
    if (!s->six.up || mac[0] != 0x33 || mac[1] != 0x33)
        return false;
    uint8_t want[INET_MAC];
    multicast_mac(want, &all_nodes);
    if (!memcmp(mac, want, INET_MAC))
        return true;
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *a = &s->six.address[i];
        if (a->state == INET6_NONE || a->state == INET6_DUPLICATE)
            continue;
        struct inet_addr group = solicited_node(&a->address);
        multicast_mac(want, &group);
        if (!memcmp(mac, want, INET_MAC))
            return true;
    }
    return false;
}

// ---- sending ----

static size_t header(uint8_t *ip, uint8_t protocol, const struct inet_addr *source,
                     const struct inet_addr *destination, const uint8_t *payload, size_t length,
                     uint8_t hops)
{
    memset(ip, 0, IPV6);
    ip[0] = 0x60;
    put_be16(ip + 4, (uint16_t)length);
    ip[6] = protocol;
    ip[7] = hops;
    memcpy(ip + 8, source->b, 16);
    memcpy(ip + 24, destination->b, 16);
    if (length)
        memcpy(ip + IPV6, payload, length);
    return IPV6 + length;
}

// An ICMPv6 message with its checksum filled in, to the MAC given: what
// neighbour discovery sends, with the hop limit that says it was not routed.
static void icmp_to(struct inet *s, const struct inet_addr *source,
                    const struct inet_addr *destination, const uint8_t mac[INET_MAC], uint8_t *m,
                    size_t length, uint8_t hops)
{
    m[2] = m[3] = 0;
    put_be16(m + 2, inet_transport_checksum(INET_PROTO_ICMPV6, source, destination, m, length));
    uint8_t frame[INET_FRAME_MAX];
    size_t n = header(frame + ETHER, INET_PROTO_ICMPV6, source, destination, m, length, hops);
    inet_transmit(s, frame, ETHER + n, mac, ETHER_IPV6);
}

static size_t mac_option(uint8_t *o, uint8_t type, const uint8_t mac[INET_MAC])
{
    o[0] = type;
    o[1] = 1;
    memcpy(o + 2, mac, INET_MAC);
    return 8;
}

void inet6_solicit(struct inet *s, const struct inet_addr *target, const uint8_t *mac)
{
    // The source is one of our addresses; without one there is nothing to ask with.
    struct inet_addr source;
    if (inet6_source(s, target, &source) && !(s->six.address[0].state == INET6_PREFERRED))
        return;
    if (inet_addr_any(&source))
        source = s->six.address[0].address;
    uint8_t m[32] = {ND_SOLICIT};
    memcpy(m + 8, target->b, 16);
    size_t n = 24 + mac_option(m + 24, OPT_SOURCE_MAC, s->mac);
    struct inet_addr to = *target;
    uint8_t group[INET_MAC];
    if (!mac) {
        to = solicited_node(target);
        multicast_mac(group, &to);
        mac = group;
    }
    icmp_to(s, &source, &to, mac, m, n, 255);
}

// Duplicate address detection: from nowhere, with no option (RFC 4862 §5.4.2).
static void probe(struct inet *s, const struct inet_addr *target)
{
    uint8_t m[24] = {ND_SOLICIT};
    memcpy(m + 8, target->b, 16);
    struct inet_addr group = solicited_node(target);
    uint8_t mac[INET_MAC];
    multicast_mac(mac, &group);
    icmp_to(s, &unspecified, &group, mac, m, sizeof m, 255);
}

static void solicit_routers(struct inet *s)
{
    const struct inet6_address *link = &s->six.address[0];
    uint8_t m[16] = {ND_ROUTER_SOLICIT};
    size_t n = 8;
    if (link->state == INET6_PREFERRED)
        n += mac_option(m + 8, OPT_SOURCE_MAC, s->mac);
    uint8_t mac[INET_MAC];
    multicast_mac(mac, &all_routers);
    icmp_to(s, link->state == INET6_PREFERRED ? &link->address : &unspecified, &all_routers, mac, m,
            n, 255);
}

// ---- choosing ----

enum inet_error inet6_source(const struct inet *s, const struct inet_addr *destination,
                             struct inet_addr *source)
{
    if (inet_addr_loopback(destination) || inet_owns(s, destination)) {
        *source = *destination;
        return INET_OK;
    }
    *source = unspecified;
    const struct inet6_address *link = &s->six.address[0];
    bool local = inet_addr_linklocal(destination) ||
                 (destination->b[0] == 0xff && (destination->b[1] & 15) <= 2);
    if (local) {
        if (link->state != INET6_PREFERRED)
            return INET_NO_ADDRESS;
        *source = link->address;
        return INET_OK;
    }
    // A preferred one before a deprecated one; one whose prefix holds the
    // destination before another.
    const struct inet6_address *best = nullptr;
    int best_score = -1;
    for (unsigned i = 1; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *a = &s->six.address[i];
        if (!usable(a))
            continue;
        int score = (a->state == INET6_PREFERRED ? 2 : 0) +
                    (same_prefix(&a->address, destination, a->prefix) ? 1 : 0);
        if (score > best_score)
            best = a, best_score = score;
    }
    if (!best)
        return INET_NO_ADDRESS;
    *source = best->address;
    return INET_OK;
}

// The next hop for a destination that is not ourselves.
static bool next_hop(const struct inet *s, const struct inet_addr *destination,
                     struct inet_addr *next)
{
    *next = *destination;
    if (inet_addr_linklocal(destination))
        return true;
    for (unsigned i = 0; i < INET6_PREFIXES; i++) {
        const struct inet6_prefix *p = &s->six.onlink[i];
        if (p->until && same_prefix(&p->prefix, destination, p->length))
            return true;
    }
    for (unsigned i = 1; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *a = &s->six.address[i];
        if (usable(a) && !a->autoconf && same_prefix(&a->address, destination, a->prefix))
            return true;
    }
    if (!inet_addr_any(&s->six.gateway)) {
        *next = s->six.gateway;
        return true;
    }
    for (unsigned i = 0; i < INET6_ROUTERS; i++) {
        if (s->six.router[i].until) {
            *next = s->six.router[i].address;
            return true;
        }
    }
    return false;
}

unsigned inet6_reach(const struct inet *s, const struct inet_addr *destination)
{
    if (!s->six.up)
        return 0;
    if (inet_addr_linklocal(destination) || inet_addr_multicast(destination)) {
        for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
            if (s->neighbour[i].state != INET_FREE &&
                inet_addr_eq(&s->neighbour[i].address, destination))
                return 3;
        }
        return s->six.address[0].state == INET6_PREFERRED ? 1 : 0;
    }
    bool global = false;
    for (unsigned i = 1; i < INET6_ADDRESSES; i++)
        global = global || usable(&s->six.address[i]);
    struct inet_addr next;
    if (!global || !next_hop(s, destination, &next))
        return global ? 1 : 0;
    return inet_addr_eq(&next, destination) ? 3 : 2;
}

enum inet_error inet6_send(struct inet *s, uint8_t protocol, const struct inet_addr *source,
                           const struct inet_addr *destination, const uint8_t *payload,
                           size_t length, uint64_t now)
{
    if (length > inet_payload_max(s, destination))
        return INET_TOO_BIG;
    struct inet_addr from;
    if (source) {
        from = *source;
    } else {
        enum inet_error e = inet6_source(s, destination, &from);
        if (e)
            return e;
    }
    uint8_t packet[INET_FRAME_MAX - ETHER];
    uint8_t hops = s->six.hop_limit ? s->six.hop_limit : TTL;
    if (inet_owns(s, destination)) {
        inet_loop(s, packet, header(packet, protocol, &from, destination, payload, length, hops));
        return INET_OK;
    }
    if (inet_addr_loopback(&from) || inet_addr_any(&from))
        return INET_UNREACHABLE; // a loopback address never leaves
    size_t n = header(packet, protocol, &from, destination, payload, length, hops);
    if (inet_addr_multicast(destination)) {
        uint8_t frame[INET_FRAME_MAX], mac[INET_MAC];
        multicast_mac(mac, destination);
        memcpy(frame + ETHER, packet, n);
        inet_transmit(s, frame, ETHER + n, mac, ETHER_IPV6);
        return INET_OK;
    }
    struct inet_addr next;
    if (!next_hop(s, destination, &next))
        return INET_UNREACHABLE;
    inet_output(s, &next, packet, n, now);
    return INET_OK;
}

// ---- addresses ----

static struct inet_addr link_identifier(const struct inet *s, const struct inet_addr *prefix)
{
    struct inet_addr a = *prefix;
    memset(a.b + 8, 0, 8);
    a.b[8] = s->mac[0] ^ 2;
    a.b[9] = s->mac[1];
    a.b[10] = s->mac[2];
    a.b[11] = 0xff;
    a.b[12] = 0xfe;
    memcpy(a.b + 13, s->mac + 3, 3);
    return a;
}

static void begin(struct inet *s, struct inet6_address *a, uint64_t now)
{
    a->state = INET6_TENTATIVE;
    a->probe_at = now + INET_RETRY_NS;
    probe(s, &a->address);
}

void inet6_up(struct inet *s, uint64_t now)
{
    struct inet6 *six = &s->six;
    six->up = true;
    if (!six->mtu)
        six->mtu = INET_FRAME_MAX - ETHER;
    struct inet6_address *link = &six->address[0];
    if (link->state == INET6_NONE) {
        struct inet_addr prefix = {{0xfe, 0x80}};
        *link = (struct inet6_address){.autoconf = true,
                                       .prefix = 64,
                                       .address = link_identifier(s, &prefix),
                                       .preferred_until = INET_NEVER,
                                       .valid_until = INET_NEVER};
        begin(s, link, now);
    }
    // After the link-local address has had its check, ask who routes.
    six->solicits_left = SOLICITS;
    six->solicit_at = now + INET_RETRY_NS;
}

bool inet6_add(struct inet *s, const struct inet_addr *address, unsigned prefix, uint64_t now)
{
    if (!s->six.up || inet_addr_is_v4(address) || inet_addr_any(address) ||
        inet_addr_multicast(address) || inet_addr_loopback(address) ||
        inet_addr_linklocal(address) || !prefix || prefix > 128 || address_of(s, address))
        return false;
    for (unsigned i = 1; i < INET6_ADDRESSES; i++) {
        struct inet6_address *a = &s->six.address[i];
        if (a->state == INET6_NONE) {
            *a = (struct inet6_address){.prefix = (uint8_t)prefix,
                                        .address = *address,
                                        .preferred_until = INET_NEVER,
                                        .valid_until = INET_NEVER};
            begin(s, a, now);
            return true;
        }
    }
    return false;
}

static void take_away(struct inet *s, struct inet6_address *a)
{
    s->lost = s->lost || usable(a);
    *a = (struct inet6_address){};
}

// The addresses set by hand go, but for `keep`.
static void clear_static(struct inet *s, const struct inet6_address *keep)
{
    for (unsigned i = 1; i < INET6_ADDRESSES; i++) {
        struct inet6_address *a = &s->six.address[i];
        if (a != keep && a->state != INET6_NONE && !a->autoconf)
            take_away(s, a);
    }
}

void inet6_clear_static(struct inet *s)
{
    clear_static(s, nullptr);
}

bool inet6_static(struct inet *s, const struct inet_addr *address, unsigned prefix, uint64_t now)
{
    struct inet6_address *a = prefix ? address_of(s, address) : nullptr;
    // One found to be another's is checked again.
    if (a && (a->autoconf || a->prefix != prefix || a->state == INET6_DUPLICATE))
        a = nullptr;
    clear_static(s, a);
    return !prefix || a || inet6_add(s, address, prefix, now);
}

void inet6_gateway(struct inet *s, const struct inet_addr *gateway)
{
    s->six.gateway = *gateway;
}

static uint64_t until(uint64_t now, uint32_t seconds)
{
    return seconds == UINT32_MAX ? INET_NEVER : now + seconds * SECONDS;
}

// A prefix for autoconfiguration (RFC 4862 §5.5.3).
static void autoconfigure(struct inet *s, const struct inet_addr *prefix, uint32_t valid,
                          uint32_t preferred, uint64_t now)
{
    struct inet_addr address = link_identifier(s, prefix);
    struct inet6_address *a = address_of(s, &address);
    if (a && !a->autoconf)
        return; // set by hand
    if (!a) {
        if (!valid)
            return;
        for (unsigned i = 1; i < INET6_ADDRESSES && !a; i++) {
            if (s->six.address[i].state == INET6_NONE)
                a = &s->six.address[i];
        }
        if (!a)
            return;
        *a = (struct inet6_address){.autoconf = true,
                                    .prefix = 64,
                                    .address = address,
                                    .preferred_until = until(now, preferred),
                                    .valid_until = until(now, valid)};
        begin(s, a, now);
        return;
    }
    // One who says a short life cannot take an address away at once.
    uint64_t new_until = until(now, valid);
    if (new_until > now + TWO_HOURS || new_until > a->valid_until)
        a->valid_until = new_until;
    else if (a->valid_until > now + TWO_HOURS)
        a->valid_until = now + TWO_HOURS;
    a->preferred_until = until(now, preferred);
    if (usable(a))
        a->state = a->preferred_until > now ? INET6_PREFERRED : INET6_DEPRECATED;
}

// ---- router advertisements ----

static void note_router(struct inet *s, const struct inet_addr *from, uint16_t lifetime,
                        uint64_t now)
{
    struct inet6_router *r = nullptr, *free = nullptr;
    for (unsigned i = 0; i < INET6_ROUTERS; i++) {
        struct inet6_router *k = &s->six.router[i];
        if (k->until && inet_addr_eq(&k->address, from))
            r = k;
        else if (!k->until && !free)
            free = k;
    }
    if (!r)
        r = free;
    if (!r)
        return;
    r->address = *from;
    r->until = lifetime ? now + lifetime * SECONDS : 0;
}

static void note_prefix(struct inet *s, const struct inet_addr *prefix, unsigned length,
                        uint32_t valid, uint64_t now)
{
    struct inet6_prefix *p = nullptr, *free = nullptr;
    for (unsigned i = 0; i < INET6_PREFIXES; i++) {
        struct inet6_prefix *k = &s->six.onlink[i];
        if (k->until && k->length == length && same_prefix(&k->prefix, prefix, length))
            p = k;
        else if (!k->until && !free)
            free = k;
    }
    if (!p)
        p = free;
    if (!p)
        return;
    p->prefix = *prefix;
    p->length = (uint8_t)length;
    p->until = valid ? until(now, valid) : 0;
}

static void note_server(struct inet *s, const struct inet_addr *address, uint32_t lifetime,
                        uint64_t now)
{
    if (inet_addr_any(address) || inet_addr_multicast(address) || inet_addr_is_v4(address) ||
        inet_addr_loopback(address))
        return;
    struct inet6_server *d = nullptr, *free = nullptr;
    for (unsigned i = 0; i < INET6_DNS; i++) {
        struct inet6_server *k = &s->six.dns[i];
        if (k->until && inet_addr_eq(&k->address, address))
            d = k;
        else if (!k->until && !free)
            free = k;
    }
    if (!d)
        d = free;
    if (!d)
        return;
    d->address = *address;
    d->until = lifetime ? until(now, lifetime) : 0;
}

// Every option has a length and lies inside the message.
static bool options_whole(const uint8_t *o, size_t length)
{
    while (length) {
        if (length < 8 || !o[1] || (size_t)o[1] * 8 > length)
            return false;
        length -= (size_t)o[1] * 8;
        o += (size_t)o[1] * 8;
    }
    return true;
}

// The option of `type`, at least `size` bytes; null if there is none.
static const uint8_t *option(const uint8_t *o, size_t length, uint8_t type, size_t size)
{
    for (size_t at = 0; at < length; at += (size_t)o[at + 1] * 8) {
        if (o[at] == type && (size_t)o[at + 1] * 8 >= size)
            return o + at;
    }
    return nullptr;
}

// What a message from a neighbour says of its address: taken as heard.
static void heard(struct inet *s, const struct inet_addr *address, const uint8_t *mac, uint64_t now)
{
    if (mac[0] & 1)
        return;
    struct inet_neighbour *n = inet_neighbour_find(s, address);
    if (!n) {
        n = inet_neighbour_room(s, true);
        if (!n)
            return;
        *n = (struct inet_neighbour){.state = INET_STALE, .address = *address, .used = now};
        memcpy(n->mac, mac, INET_MAC);
    } else if (n->state == INET_INCOMPLETE) {
        inet_neighbour_confirm(s, n, mac, now);
        n->state = INET_STALE;
    } else if (memcmp(n->mac, mac, INET_MAC) != 0) {
        memcpy(n->mac, mac, INET_MAC);
        n->state = INET_STALE;
    }
}

static void router_advertisement(struct inet *s, const struct inet_addr *from, const uint8_t *m,
                                 size_t length, uint64_t now)
{
    if (length < 16 || !inet_addr_linklocal(from) || !options_whole(m + 16, length - 16)) {
        s->count.malformed++;
        return;
    }
    s->six.solicits_left = 0;
    if (m[4])
        s->six.hop_limit = m[4];
    note_router(s, from, be16(m + 6), now);
    const uint8_t *o = m + 16;
    size_t n = length - 16;
    const uint8_t *mac = option(o, n, OPT_SOURCE_MAC, 8);
    if (mac)
        heard(s, from, mac + 2, now);
    for (size_t at = 0; at < n; at += (size_t)o[at + 1] * 8) {
        const uint8_t *p = o + at;
        size_t size = (size_t)p[1] * 8;
        if (p[0] == OPT_MTU && size >= 8) {
            uint32_t mtu = be32(p + 4);
            if (mtu >= INET6_MTU_MIN && mtu <= INET_FRAME_MAX - ETHER)
                s->six.mtu = (uint16_t)mtu;
        } else if (p[0] == OPT_PREFIX && size >= 32) {
            unsigned bits = p[2];
            uint32_t valid = be32(p + 4), preferred = be32(p + 8);
            struct inet_addr prefix;
            memcpy(prefix.b, p + 16, 16);
            if (bits > 128 || inet_addr_linklocal(&prefix) || inet_addr_multicast(&prefix) ||
                inet_addr_any(&prefix) || inet_addr_is_v4(&prefix) || inet_addr_loopback(&prefix) ||
                preferred > valid)
                continue;
            if (p[3] & 0x80 && bits)
                note_prefix(s, &prefix, bits, valid, now);
            if (p[3] & 0x40 && bits == 64)
                autoconfigure(s, &prefix, valid, preferred, now);
        } else if (p[0] == OPT_RDNSS && size >= 24) {
            uint32_t lifetime = be32(p + 4);
            for (size_t k = 8; k + 16 <= size; k += 16) {
                struct inet_addr server;
                memcpy(server.b, p + k, 16);
                note_server(s, &server, lifetime, now);
            }
        }
    }
}

// ---- neighbour solicitation and advertisement ----

static void advertise(struct inet *s, const struct inet_addr *target, const struct inet_addr *to,
                      const uint8_t mac[INET_MAC], bool solicited)
{
    uint8_t m[32] = {ND_ADVERTISE};
    m[4] = (uint8_t)(NA_OVERRIDE | (solicited ? NA_SOLICITED : 0));
    memcpy(m + 8, target->b, 16);
    size_t n = 24 + mac_option(m + 24, OPT_TARGET_MAC, s->mac);
    icmp_to(s, target, to, mac, m, n, 255);
}

static void solicitation(struct inet *s, const uint8_t *frame_mac, const struct inet_addr *from,
                         const struct inet_addr *to, const uint8_t *m, size_t length, uint64_t now)
{
    if (length < 24 || !options_whole(m + 24, length - 24)) {
        s->count.malformed++;
        return;
    }
    struct inet_addr target;
    memcpy(target.b, m + 8, 16);
    const uint8_t *mac = option(m + 24, length - 24, OPT_SOURCE_MAC, 8);
    if (inet_addr_multicast(&target) || (inet_addr_any(from) && (mac || to->b[0] != 0xff))) {
        s->count.malformed++;
        return;
    }
    struct inet6_address *a = address_of(s, &target);
    if (!a || a->state == INET6_DUPLICATE)
        return;
    if (inet_addr_any(from)) {
        // Another is checking the same address. If we are too, neither has it;
        // if it is ours, we say so.
        if (a->state == INET6_TENTATIVE) {
            if (memcmp(frame_mac, s->mac, INET_MAC) != 0)
                a->state = INET6_DUPLICATE;
        } else {
            uint8_t group[INET_MAC];
            multicast_mac(group, &all_nodes);
            advertise(s, &target, &all_nodes, group, false);
        }
        return;
    }
    if (a->state == INET6_TENTATIVE)
        return;
    if (mac)
        heard(s, from, mac + 2, now);
    advertise(s, &target, from, mac ? mac + 2 : frame_mac, true);
}

static void advertisement(struct inet *s, const struct inet_addr *to, const uint8_t *m,
                          size_t length, uint64_t now)
{
    if (length < 24 || !options_whole(m + 24, length - 24)) {
        s->count.malformed++;
        return;
    }
    struct inet_addr target;
    memcpy(target.b, m + 8, 16);
    uint8_t flags = m[4];
    if (inet_addr_multicast(&target) || (to->b[0] == 0xff && flags & NA_SOLICITED)) {
        s->count.malformed++;
        return;
    }
    struct inet6_address *a = address_of(s, &target);
    if (a) {
        if (a->state == INET6_TENTATIVE)
            a->state = INET6_DUPLICATE;
        else
            s->count.conflicts++;
        return;
    }
    const uint8_t *option_mac = option(m + 24, length - 24, OPT_TARGET_MAC, 8);
    const uint8_t *mac = option_mac ? option_mac + 2 : nullptr;
    if (mac && (mac[0] & 1))
        return;
    struct inet_neighbour *n = inet_neighbour_find(s, &target);
    if (!n)
        return;                 // not asked for
    if (!(flags & NA_ROUTER)) { // it says it routes no more
        for (unsigned i = 0; i < INET6_ROUTERS; i++) {
            if (s->six.router[i].until && inet_addr_eq(&s->six.router[i].address, &target))
                s->six.router[i].until = 0;
        }
    }
    if (n->state == INET_INCOMPLETE) {
        if (!mac)
            return;
        inet_neighbour_confirm(s, n, mac, now);
        if (!(flags & NA_SOLICITED))
            n->state = INET_STALE;
        return;
    }
    bool different = mac && memcmp(n->mac, mac, INET_MAC) != 0;
    if (different && !(flags & NA_OVERRIDE)) {
        if (n->state == INET_REACHABLE)
            n->state = INET_STALE;
        return;
    }
    if (different)
        memcpy(n->mac, mac, INET_MAC);
    if (flags & NA_SOLICITED)
        inet_neighbour_confirm(s, n, n->mac, now);
    else if (different)
        n->state = INET_STALE;
}

// ---- errors, echo ----

// An error about a datagram of ours: its header and what of it fits follow.
static void error(struct inet *s, const uint8_t *m, size_t length)
{
    const uint8_t *ip = m + 8;
    if (length < 8 + IPV6 || ip[0] >> 4 != 6)
        return;
    struct inet_addr source, destination;
    memcpy(source.b, ip + 8, 16);
    memcpy(destination.b, ip + 24, 16);
    if (!inet_owns(s, &source))
        return;
    enum inet_unreachable why = INET_UNREACHABLE_HOST;
    uint32_t mtu = 0;
    if (m[0] == ICMP6_UNREACHABLE) {
        why = m[1] == 0 ? INET_UNREACHABLE_NET : m[1] == 4 ? INET_UNREACHABLE_PORT : why;
    } else if (m[0] == ICMP6_TOO_BIG) {
        why = INET_UNREACHABLE_SIZE;
        mtu = be32(m + 4);
        if (mtu < INET6_MTU_MIN) // RFC 8201 §4
            mtu = INET6_MTU_MIN;
        if (mtu > INET_FRAME_MAX - ETHER)
            mtu = INET_FRAME_MAX - ETHER;
    }
    // We send no extension headers, so what follows is the protocol's.
    s->ops.failed(s->ops.ctx, ip[6], &destination, why, (uint16_t)mtu, ip + IPV6,
                  length - 8 - IPV6);
}

static void icmp6(struct inet *s, const uint8_t *frame_mac, const struct inet_addr *from,
                  const struct inet_addr *to, uint8_t hops, const uint8_t *m, size_t length,
                  uint64_t now)
{
    if (length < 8) {
        s->count.malformed++;
        return;
    }
    if (inet_transport_checksum(INET_PROTO_ICMPV6, from, to, m, length) != 0) {
        s->count.checksum++;
        return;
    }
    // Neighbour discovery is the link's alone: a hop limit of 255 has passed
    // through no router.
    if (m[0] >= ND_ROUTER_SOLICIT && m[0] <= ND_ADVERTISE + 1) {
        if (hops != 255 || m[1]) {
            s->count.malformed++;
        } else if (m[0] == ND_ROUTER_ADVERTISE) {
            router_advertisement(s, from, m, length, now);
        } else if (m[0] == ND_SOLICIT) {
            solicitation(s, frame_mac, from, to, m, length, now);
        } else if (m[0] == ND_ADVERTISE) {
            advertisement(s, to, m, length, now);
        }
        return;
    }
    if (m[0] >= ICMP6_UNREACHABLE && m[0] <= ICMP6_PARAMETER) {
        error(s, m, length);
    } else if (m[0] == ICMP6_ECHO) {
        if (inet_addr_any(from) || inet_addr_multicast(from) || length > inet_payload_max(s, from))
            return;
        uint8_t reply[INET_FRAME_MAX - ETHER - IPV6];
        memcpy(reply, m, length);
        reply[0] = ICMP6_ECHO_REPLY;
        reply[2] = reply[3] = 0;
        struct inet_addr source = *to;
        if (inet_addr_multicast(to) && inet6_source(s, from, &source))
            return;
        put_be16(reply + 2,
                 inet_transport_checksum(INET_PROTO_ICMPV6, &source, from, reply, length));
        (void)inet6_send(s, INET_PROTO_ICMPV6, &source, from, reply, length, now);
    } else {
        s->ops.deliver(s->ops.ctx, INET_PROTO_ICMPV6, from, to, m, length);
    }
}

// ---- receiving ----

static bool for_us(const struct inet *s, const struct inet_addr *to)
{
    if (inet_addr_eq(to, &all_nodes) || inet_owns(s, to))
        return !inet_addr_loopback(to);
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *a = &s->six.address[i];
        if (a->state == INET6_NONE || a->state == INET6_DUPLICATE)
            continue;
        struct inet_addr group = solicited_node(&a->address);
        // One being checked hears its group, and what is sent to it.
        if (inet_addr_eq(to, &group) || inet_addr_eq(to, &a->address))
            return true;
    }
    return false;
}

void inet6_input(struct inet *s, const uint8_t *frame_mac, const uint8_t *ip, size_t length,
                 uint64_t now, bool looped)
{
    if (!looped && !s->six.up) {
        s->count.not_ours++;
        return;
    }
    if (length < IPV6 || ip[0] >> 4 != 6 || (size_t)be16(ip + 4) > length - IPV6) {
        s->count.malformed++;
        return;
    }
    struct inet_addr from, to;
    memcpy(from.b, ip + 8, 16);
    memcpy(to.b, ip + 24, 16);
    // The frame may be padded past the datagram.
    size_t left = be16(ip + 4);
    const uint8_t *p = ip + IPV6;
    if (!looped) {
        if (inet_addr_multicast(&from) || inet_addr_is_v4(&from) || inet_addr_is_v4(&to) ||
            inet_addr_loopback(&from) || inet_addr_loopback(&to) ||
            (inet_addr_multicast(&to) && (to.b[1] & 15) < 2)) {
            s->count.malformed++;
            return;
        }
        if (!for_us(s, &to)) {
            s->count.not_ours++;
            return;
        }
        const struct inet6_address *mine = address_of(s, &from);
        if ((mine && usable(mine)) || inet_is_ours(s, &from)) {
            s->count.conflicts++;
            return;
        }
    }
    uint8_t next = ip[6];
    // Extension headers: hop-by-hop options, routing with nowhere more to go,
    // destination options and a fragment that is the whole. Others end it.
    for (unsigned turns = 0;; turns++) {
        if (next != 0 && next != 43 && next != 44 && next != 60)
            break;
        if (turns == 8 || left < 8) {
            s->count.malformed++;
            return;
        }
        size_t size = next == 44 ? 8 : ((size_t)p[1] + 1) * 8;
        if (size > left || (next == 43 && p[3])) {
            s->count.malformed++;
            return;
        }
        if (next == 44 && (be16(p + 2) & 0xfff9)) {
            s->count.fragments++;
            return;
        }
        next = p[0];
        p += size;
        left -= size;
    }
    // One still being checked takes nothing but what checks it.
    const struct inet6_address *a = address_of(s, &to);
    if (!looped && a && !usable(a) && next != INET_PROTO_ICMPV6)
        return;
    if (next == INET_PROTO_ICMPV6)
        icmp6(s, frame_mac, &from, &to, ip[7], p, left, now);
    else if (looped || !inet_addr_multicast(&to))
        s->ops.deliver(s->ops.ctx, next, &from, &to, p, left);
}

// ---- time ----

void inet6_tick(struct inet *s, uint64_t now)
{
    struct inet6 *six = &s->six;
    if (!six->up)
        return;
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        struct inet6_address *a = &six->address[i];
        if (a->state == INET6_NONE)
            continue;
        if (now >= a->valid_until) {
            take_away(s, a);
            continue;
        }
        if (a->state == INET6_TENTATIVE && now >= a->probe_at)
            a->state = a->preferred_until > now ? INET6_PREFERRED : INET6_DEPRECATED;
        else if (a->state == INET6_PREFERRED && now >= a->preferred_until)
            a->state = INET6_DEPRECATED;
    }
    for (unsigned i = 0; i < INET6_ROUTERS; i++) {
        if (six->router[i].until && now >= six->router[i].until)
            six->router[i].until = 0;
    }
    for (unsigned i = 0; i < INET6_PREFIXES; i++) {
        if (six->onlink[i].until && now >= six->onlink[i].until)
            six->onlink[i].until = 0;
    }
    for (unsigned i = 0; i < INET6_DNS; i++) {
        if (six->dns[i].until && now >= six->dns[i].until)
            six->dns[i].until = 0;
    }
    if (six->solicits_left && now >= six->solicit_at) {
        six->solicits_left--;
        six->solicit_at = now + SOLICIT_NS;
        solicit_routers(s);
    }
}

uint64_t inet6_deadline(const struct inet *s)
{
    const struct inet6 *six = &s->six;
    uint64_t next = INET_NEVER;
    if (!six->up)
        return next;
#define SOONER(t)                                                                                  \
    do {                                                                                           \
        if ((t) < next)                                                                            \
            next = (t);                                                                            \
    } while (0)
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *a = &six->address[i];
        if (a->state == INET6_NONE)
            continue;
        SOONER(a->valid_until);
        if (a->state == INET6_TENTATIVE)
            SOONER(a->probe_at);
        if (a->state == INET6_PREFERRED)
            SOONER(a->preferred_until);
    }
    for (unsigned i = 0; i < INET6_ROUTERS; i++) {
        if (six->router[i].until)
            SOONER(six->router[i].until);
    }
    for (unsigned i = 0; i < INET6_PREFIXES; i++) {
        if (six->onlink[i].until)
            SOONER(six->onlink[i].until);
    }
    for (unsigned i = 0; i < INET6_DNS; i++) {
        if (six->dns[i].until)
            SOONER(six->dns[i].until);
    }
    if (six->solicits_left)
        SOONER(six->solicit_at);
#undef SOONER
    return next;
}
