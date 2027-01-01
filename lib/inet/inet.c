// SPDX-License-Identifier: BSD-2-Clause
#include <inet/inet.h>
#include <inet/udp.h>

#include "internal.h"

#define ARP_BYTES 28
#define ARP_REQUEST 1
#define ARP_REPLY 2
#define ICMP 8
#define ICMP_ECHO_REPLY 0
#define ICMP_UNREACHABLE 3
#define ICMP_ECHO 8

static const uint8_t everyone[INET_MAC] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff};

uint32_t inet_checksum(const void *data, size_t length, uint32_t sum)
{
    const uint8_t *p = data;
    for (; length > 1; p += 2, length -= 2) {
        sum += be16(p);
        sum = (sum & 0xffff) + (sum >> 16);
    }
    if (length)
        sum += (uint32_t)p[0] << 8;
    return sum;
}

uint16_t inet_checksum_end(uint32_t sum)
{
    while (sum >> 16)
        sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)~sum;
}

void inet_init(struct inet *s, const uint8_t mac[INET_MAC], const struct inet_ops *ops)
{
    memset(s, 0, sizeof *s);
    s->ops = *ops;
    memcpy(s->mac, mac, INET_MAC);
}

void inet_configure(struct inet *s, uint32_t address, unsigned prefix, uint32_t gateway)
{
    s->address = address;
    s->mask = prefix == 0 ? 0 : INET_BROADCAST << (32 - (prefix > 32 ? 32 : prefix));
    s->gateway = gateway;
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        if (inet_addr_is_v4(&s->neighbour[i].address))
            s->neighbour[i] = (struct inet_neighbour){};
    }
}

static bool broadcast(const struct inet *s, uint32_t address)
{
    return address == INET_BROADCAST ||
           (s->address && s->mask < UINT32_C(0xFFFFFFFE) && address == (s->address | ~s->mask));
}

static bool multicast(uint32_t address)
{
    return address >> 28 == 0xE;
}

void inet_transmit(struct inet *s, uint8_t *frame, size_t length, const uint8_t to[INET_MAC],
                   uint16_t type)
{
    memcpy(frame, to, INET_MAC);
    memcpy(frame + INET_MAC, s->mac, INET_MAC);
    put_be16(frame + 12, type);
    s->ops.send(s->ops.ctx, frame, length);
}

static void arp(struct inet *s, uint16_t operation, const uint8_t to[INET_MAC],
                const uint8_t target_mac[INET_MAC], uint32_t target)
{
    uint8_t frame[ETHER + ARP_BYTES] = {0};
    uint8_t *a = frame + ETHER;
    put_be16(a, 1); // Ethernet
    put_be16(a + 2, ETHER_IPV4);
    a[4] = INET_MAC;
    a[5] = 4;
    put_be16(a + 6, operation);
    memcpy(a + 8, s->mac, INET_MAC);
    put_be32(a + 14, s->address);
    if (target_mac)
        memcpy(a + 18, target_mac, INET_MAC);
    put_be32(a + 24, target);
    inet_transmit(s, frame, sizeof frame, to, ETHER_ARP);
}

struct inet_neighbour *inet_neighbour_find(struct inet *s, const struct inet_addr *address)
{
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        struct inet_neighbour *n = &s->neighbour[i];
        if (n->state != INET_FREE && inet_addr_eq(&n->address, address))
            return n;
    }
    return nullptr;
}

// A free entry, else one to give up: first one we never sent to, then one still
// being asked about (which may have no one to answer), then a stale one, then
// any; the longest unused of its kind. One only heard from takes none that we
// send to, so that what arrives unasked cannot put those out.
struct inet_neighbour *inet_neighbour_room(struct inet *s, bool heard)
{
    struct inet_neighbour *best = nullptr;
    unsigned best_kind = 0;
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        struct inet_neighbour *n = &s->neighbour[i];
        if (n->state == INET_FREE)
            return n;
        unsigned kind = !n->sent                      ? 0
                        : n->state == INET_INCOMPLETE ? 1
                        : n->state == INET_STALE      ? 2
                                                      : 3;
        if (heard && kind)
            continue;
        if (!best || kind < best_kind || (kind == best_kind && n->used < best->used))
            best = n, best_kind = kind;
    }
    return best;
}

static void ipv4_input(struct inet *s, const uint8_t *ip, size_t length, uint64_t now, bool looped);

// A frame's type, from the datagram in it.
static uint16_t type_of(const uint8_t *frame)
{
    return frame[ETHER] >> 4 == 6 ? ETHER_IPV6 : ETHER_IPV4;
}

void inet_neighbour_confirm(struct inet *s, struct inet_neighbour *n, const uint8_t mac[INET_MAC],
                            uint64_t now)
{
    memcpy(n->mac, mac, INET_MAC);
    n->state = INET_REACHABLE;
    n->deadline = now + INET_REACHABLE_NS;
    if (n->held) {
        size_t length = n->held;
        n->held = 0;
        inet_transmit(s, n->frame, length, n->mac, type_of(n->frame));
    }
}

static void ask(struct inet *s, const struct inet_addr *address, const uint8_t *mac)
{
    if (inet_addr_is_v4(address))
        arp(s, ARP_REQUEST, mac ? mac : everyone, nullptr, inet_addr_v4(address));
    else
        inet6_solicit(s, address, mac);
}

static void hold(struct inet_neighbour *n, const uint8_t *packet, size_t length)
{
    memcpy(n->frame + ETHER, packet, length);
    n->held = ETHER + length;
}

void inet_output(struct inet *s, const struct inet_addr *next, const uint8_t *packet, size_t length,
                 uint64_t now)
{
    struct inet_neighbour *n = inet_neighbour_find(s, next);
    if (!n) {
        n = inet_neighbour_room(s, false);
        *n = (struct inet_neighbour){.state = INET_INCOMPLETE,
                                     .sent = true,
                                     .address = *next,
                                     .used = now,
                                     .tries = 1,
                                     .deadline = now + INET_RETRY_NS};
        hold(n, packet, length);
        ask(s, next, nullptr);
        return;
    }
    n->used = now;
    n->sent = true;
    if (n->state == INET_INCOMPLETE) { // the latest takes the one place
        hold(n, packet, length);
        return;
    }
    uint8_t frame[INET_FRAME_MAX];
    memcpy(frame + ETHER, packet, length);
    inet_transmit(s, frame, ETHER + length, n->mac, type_of(frame));
    if (n->state == INET_STALE) {
        n->state = INET_PROBE;
        n->tries = 1;
        n->deadline = now + INET_RETRY_NS;
        ask(s, next, n->mac);
    }
}

void inet_loop(struct inet *s, const uint8_t *packet, size_t length)
{
    if (s->loop_count == INET_LOOPBACK)
        return; // dropped, as a network may
    struct inet_looped *l = &s->loop[(s->loop_first + s->loop_count++) % INET_LOOPBACK];
    l->length = (uint16_t)length;
    memcpy(l->packet, packet, length);
}

static void arp_input(struct inet *s, const uint8_t *a, size_t length, uint64_t now)
{
    if (length < ARP_BYTES || be16(a) != 1 || be16(a + 2) != ETHER_IPV4 || a[4] != INET_MAC ||
        a[5] != 4) {
        s->count.malformed++;
        return;
    }
    uint16_t operation = be16(a + 6);
    const uint8_t *mac = a + 8;
    uint32_t sender = be32(a + 14), target = be32(a + 24);
    if ((operation != ARP_REQUEST && operation != ARP_REPLY) || (mac[0] & 1) ||
        broadcast(s, sender) || multicast(sender)) {
        s->count.malformed++;
        return;
    }
    // Another who has, or is probing for, the address we are probing for.
    if (s->probing && memcmp(mac, s->mac, INET_MAC) != 0 &&
        (sender == s->probing || (!sender && target == s->probing)))
        s->probe_answered = true;
    if (s->address && sender == s->address) {
        s->count.conflicts++; // another has our address: never learned
        return;
    }
    bool ours = s->address && target == s->address;
    const struct inet_addr from = inet_v4(sender);
    struct inet_neighbour *n = sender ? inet_neighbour_find(s, &from) : nullptr;
    if (!n && ours && sender) { // only one who speaks to us takes an entry
        n = inet_neighbour_room(s, true);
        if (n) {
            *n = (struct inet_neighbour){.state = INET_STALE, .address = from, .used = now};
            memcpy(n->mac, mac, INET_MAC);
        }
    }
    if (n) {
        if (operation == ARP_REPLY && ours)
            inet_neighbour_confirm(s, n, mac, now);
        else if (n->state == INET_INCOMPLETE) {
            inet_neighbour_confirm(s, n, mac, now);
            n->state = INET_STALE;
        } else if (memcmp(n->mac, mac, INET_MAC) != 0) {
            // Heard, not asked: take it, and check it when it is next used.
            memcpy(n->mac, mac, INET_MAC);
            n->state = INET_STALE;
        }
    }
    if (operation == ARP_REQUEST && ours)
        arp(s, ARP_REPLY, mac, mac, sender);
}

void inet_probe(struct inet *s, uint32_t address)
{
    s->probing = address;
    s->probe_answered = false;
    if (address) {
        // The sender address is 0 until the address is ours (s->address is).
        uint32_t held = s->address;
        s->address = 0;
        arp(s, ARP_REQUEST, everyone, nullptr, address);
        s->address = held;
    }
}

// One IPv4 datagram, built in `ip`. Returns its length.
static size_t datagram(struct inet *s, uint8_t *ip, uint8_t protocol, uint32_t source,
                       uint32_t destination, const uint8_t *payload, size_t length)
{
    memset(ip, 0, IPV4);
    ip[0] = 0x45;
    put_be16(ip + 2, (uint16_t)(IPV4 + length));
    put_be16(ip + 4, s->id++);
    ip[6] = 0x40; // don't fragment
    ip[8] = TTL;
    ip[9] = protocol;
    put_be32(ip + 12, source);
    put_be32(ip + 16, destination);
    put_be16(ip + 10, inet_checksum_end(inet_checksum(ip, IPV4, 0)));
    if (length)
        memcpy(ip + IPV4, payload, length);
    return IPV4 + length;
}

static bool loopback4(uint32_t a)
{
    return a >> 24 == 127;
}

static enum inet_error send4(struct inet *s, uint8_t protocol, const struct inet_addr *from,
                             uint32_t destination, const uint8_t *payload, size_t length,
                             uint64_t now)
{
    if (length > INET_PAYLOAD_MAX)
        return INET_TOO_BIG;
    uint32_t source = from ? inet_addr_v4(from) : s->address;
    uint8_t frame[INET_FRAME_MAX], *ip = frame + ETHER;
    if (loopback4(destination) || (s->address && destination == s->address)) {
        if (!from)
            source = loopback4(destination) ? destination : s->address;
        inet_loop(s, ip, datagram(s, ip, protocol, source, destination, payload, length));
        return INET_OK;
    }
    if (loopback4(source))
        return INET_UNREACHABLE; // a loopback address never leaves
    if (broadcast(s, destination)) {
        size_t n = datagram(s, ip, protocol, source, destination, payload, length);
        inet_transmit(s, frame, ETHER + n, everyone, ETHER_IPV4);
        return INET_OK;
    }
    if (!s->address)
        return INET_NO_ADDRESS;
    uint32_t next = destination;
    if ((destination & s->mask) != (s->address & s->mask)) {
        if (!s->gateway)
            return INET_UNREACHABLE;
        next = s->gateway;
    }
    size_t n = datagram(s, ip, protocol, source, destination, payload, length);
    const struct inet_addr hop = inet_v4(next);
    inet_output(s, &hop, ip, n, now);
    return INET_OK;
}

bool inet_join(struct inet_set *set, struct inet *s)
{
    unsigned i = 0;
    while (i < set->count && set->at[i] != s)
        i++;
    if (i == INET_INTERFACES)
        return false;
    set->at[i] = s;
    set->count += i == set->count;
    s->set = set;
    return true;
}

bool inet_owns(const struct inet *s, const struct inet_addr *address)
{
    if (inet_addr_loopback(address))
        return true;
    if (inet_addr_is_v4(address))
        return s->address && inet_addr_v4(address) == s->address;
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *a = &s->six.address[i];
        if ((a->state == INET6_PREFERRED || a->state == INET6_DEPRECATED) &&
            inet_addr_eq(&a->address, address))
            return true;
    }
    return false;
}

// The interface of s's set that has the address, or null.
static struct inet *owner(const struct inet *s, const struct inet_addr *address)
{
    for (unsigned i = 0; i < s->set->count; i++) {
        if (inet_owns(s->set->at[i], address))
            return s->set->at[i];
    }
    return nullptr;
}

bool inet_is_ours(const struct inet *s, const struct inet_addr *address)
{
    return s->set ? owner(s, address) != nullptr : inet_owns(s, address);
}

bool inet_is_shared(const struct inet *s, const struct inet_addr *address)
{
    if (inet_addr_multicast(address))
        return true;
    if (!inet_addr_is_v4(address))
        return false;
    uint32_t a = inet_addr_v4(address);
    if (!s->set)
        return broadcast(s, a);
    for (unsigned i = 0; i < s->set->count; i++) {
        if (broadcast(s->set->at[i], a))
            return true;
    }
    return a == INET_BROADCAST;
}

// As inet6_reach, for IPv4: a network the destination is on, the longest
// first, then a gateway, then any address.
static unsigned reach4(const struct inet *s, uint32_t destination)
{
    if (!s->address)
        return 0;
    if (s->mask && (destination & s->mask) == (s->address & s->mask))
        return 3 + (unsigned)__builtin_popcount(s->mask);
    return s->gateway ? 2 : 1;
}

// A reach, with every interface whose link is up before any whose is down.
static unsigned rank(const struct inet *s, unsigned reach)
{
    return reach && !s->down ? reach + 256 : reach;
}

// The interface something for `destination` leaves by, when no source says.
static struct inet *route(const struct inet *s, const struct inet_addr *destination)
{
    struct inet *best = (struct inet *)s;
    if (!s->set || inet_addr_loopback(destination))
        return best;
    struct inet *own = owner(s, destination);
    if (own)
        return own;
    bool four = inet_addr_is_v4(destination);
    uint32_t to = four ? inet_addr_v4(destination) : 0;
    if (four && (to == INET_BROADCAST || multicast(to)))
        return best;
    unsigned most = rank(s, four ? reach4(s, to) : inet6_reach(s, destination));
    for (unsigned i = 0; i < s->set->count; i++) {
        struct inet *k = s->set->at[i];
        unsigned r = rank(k, four ? reach4(k, to) : inet6_reach(k, destination));
        if (r > most)
            best = k, most = r;
    }
    return best;
}

enum inet_error inet_send(struct inet *s, uint8_t protocol, const struct inet_addr *source,
                          const struct inet_addr *destination, const uint8_t *payload,
                          size_t length, uint64_t now)
{
    struct inet *by = nullptr;
    // To ourselves first, whichever address is the source's.
    if (s->set && !inet_addr_loopback(destination)) {
        by = owner(s, destination);
        if (!by && source && !inet_addr_loopback(source))
            by = owner(s, source);
    }
    s = by ? by : route(s, destination);
    if (inet_addr_is_v4(destination))
        return send4(s, protocol, source, inet_addr_v4(destination), payload, length, now);
    return inet6_send(s, protocol, source, destination, payload, length, now);
}

void inet_tick(struct inet *s, uint64_t now)
{
    // What is queued now; what these lead to comes the next time.
    for (unsigned n = s->loop_count; n; n--) {
        uint8_t packet[INET_FRAME_MAX - ETHER];
        size_t length = s->loop[s->loop_first].length;
        memcpy(packet, s->loop[s->loop_first].packet, length);
        s->loop_first = (s->loop_first + 1) % INET_LOOPBACK;
        s->loop_count--;
        if (packet[0] >> 4 == 6)
            inet6_input(s, s->mac, packet, length, now, true);
        else
            ipv4_input(s, packet, length, now, true);
    }
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        struct inet_neighbour *n = &s->neighbour[i];
        if (n->state == INET_FREE || n->state == INET_STALE || now < n->deadline)
            continue;
        if (n->state == INET_REACHABLE) {
            n->state = INET_STALE;
        } else if (n->tries < INET_TRIES) {
            n->tries++;
            n->deadline = now + INET_RETRY_NS;
            ask(s, &n->address, n->state == INET_PROBE ? n->mac : nullptr);
        } else {
            n->state = INET_FREE;
            if (n->held) {
                const uint8_t *ip = n->frame + ETHER;
                struct inet_addr destination;
                uint8_t protocol;
                size_t header;
                if (ip[0] >> 4 == 6) {
                    memcpy(destination.b, ip + 24, 16);
                    protocol = ip[6];
                    header = IPV6;
                } else {
                    destination = inet_v4(be32(ip + 16));
                    protocol = ip[9];
                    header = IPV4;
                }
                size_t payload = n->held - ETHER - header;
                n->held = 0;
                s->ops.failed(s->ops.ctx, protocol, &destination, INET_UNREACHABLE_HOST, 0,
                              ip + header, payload);
            }
        }
    }
    inet6_tick(s, now);
}

uint64_t inet_deadline(const struct inet *s)
{
    if (s->loop_count)
        return 0;
    uint64_t next = inet6_deadline(s);
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        const struct inet_neighbour *n = &s->neighbour[i];
        if (n->state != INET_FREE && n->state != INET_STALE && n->deadline < next)
            next = n->deadline;
    }
    return next;
}

size_t inet_payload_max(const struct inet *s, const struct inet_addr *destination)
{
    s = route(s, destination);
    if (inet_addr_is_v4(destination))
        return INET_PAYLOAD_MAX;
    return (size_t)(s->six.mtu ? s->six.mtu : INET_FRAME_MAX - ETHER) - IPV6;
}

enum inet_error inet_source(const struct inet *s, const struct inet_addr *destination,
                            struct inet_addr *source)
{
    s = route(s, destination);
    if (!inet_addr_is_v4(destination))
        return inet6_source(s, destination, source);
    uint32_t to = inet_addr_v4(destination);
    if (loopback4(to)) {
        *source = *destination;
        return INET_OK;
    }
    if (!s->address)
        return INET_NO_ADDRESS;
    if (to != s->address && !broadcast(s, to) && (to & s->mask) != (s->address & s->mask) &&
        !s->gateway)
        return INET_UNREACHABLE;
    *source = inet_v4(s->address);
    return INET_OK;
}

// An error about a datagram of ours: its header and 8 bytes or more follow.
static void icmp_unreachable(struct inet *s, const uint8_t *m, size_t length)
{
    const uint8_t *ip = m + ICMP;
    size_t inner = length - ICMP;
    if (inner < IPV4 || ip[0] >> 4 != 4)
        return;
    size_t header = (size_t)(ip[0] & 15) * 4;
    if (header < IPV4 || header > inner || !s->address || be32(ip + 12) != s->address)
        return;
    enum inet_unreachable why;
    switch (m[1]) {
    case 0:
        why = INET_UNREACHABLE_NET;
        break;
    case 3:
        why = INET_UNREACHABLE_PORT;
        break;
    case 4:
        why = INET_UNREACHABLE_SIZE;
        break;
    default:
        why = INET_UNREACHABLE_HOST;
    }
    const struct inet_addr to = inet_v4(be32(ip + 16));
    s->ops.failed(s->ops.ctx, ip[9], &to, why, why == INET_UNREACHABLE_SIZE ? be16(m + 6) : 0,
                  ip + header, inner - header);
}

static void icmp_input(struct inet *s, uint32_t source, uint32_t destination, const uint8_t *m,
                       size_t length, uint64_t now)
{
    if (length < ICMP) {
        s->count.malformed++;
        return;
    }
    if (inet_checksum_end(inet_checksum(m, length, 0)) != 0) {
        s->count.checksum++;
        return;
    }
    if (m[0] == ICMP_UNREACHABLE) {
        icmp_unreachable(s, m, length);
    } else if (m[0] == ICMP_ECHO &&
               (loopback4(destination) || (s->address && destination == s->address)) &&
               length <= INET_PAYLOAD_MAX) {
        uint8_t reply[INET_PAYLOAD_MAX];
        memcpy(reply, m, length);
        reply[0] = ICMP_ECHO_REPLY;
        reply[2] = reply[3] = 0;
        put_be16(reply + 2, inet_checksum_end(inet_checksum(reply, length, 0)));
        // A full table or a source off the link with no gateway: not answered.
        (void)send4(s, INET_PROTO_ICMP, nullptr, source, reply, length, now);
    } else {
        const struct inet_addr from = inet_v4(source), to = inet_v4(destination);
        s->ops.deliver(s->ops.ctx, INET_PROTO_ICMP, &from, &to, m, length);
    }
}

// One IPv4 fragment: `n` bytes at `offset` of the datagram it is part of. The
// whole datagram when this was the last piece missing, else null. Anything odd
// gives the datagram up: a piece over another, two ends, more than fits.
static struct inet_reassembly *reassemble(struct inet *s, const uint8_t *ip, const uint8_t *data,
                                          size_t n, uint64_t now)
{
    uint16_t field = be16(ip + 6), id = be16(ip + 4);
    size_t offset = (size_t)(field & 0x1fff) * 8, end = offset + n;
    bool more = field & 0x2000;
    uint32_t source = be32(ip + 12), destination = be32(ip + 16);
    struct inet_reassembly *r = nullptr, *room = nullptr;
    for (unsigned i = 0; i < INET_REASSEMBLIES; i++) {
        struct inet_reassembly *k = &s->reassembly[i];
        if (k->until && now >= k->until) {
            k->until = 0;
            s->count.fragments++;
        }
        if (k->until && k->source == source && k->destination == destination && k->id == id &&
            k->protocol == ip[9])
            r = k;
        else if (!room || k->until < room->until) // a free one, else the oldest
            room = k;
    }
    // All but the last are whole blocks of 8, and none is empty.
    bool bad = !n || (more && n % 8) || end > INET_PAYLOAD_MAX;
    if (!bad && r)
        bad = r->total ? (more ? end >= r->total : true) : false;
    if (!bad && r) {
        for (size_t b = offset / 8; !bad && b < (end + 7) / 8; b++)
            bad = r->have[b / 64] >> (b % 64) & 1;
        // An end short of what is already held.
        for (size_t b = (end + 7) / 8; !bad && !more && b < sizeof r->have * 8; b++)
            bad = r->have[b / 64] >> (b % 64) & 1;
    }
    if (bad) {
        if (r)
            r->until = 0;
        s->count.fragments++;
        return nullptr;
    }
    if (!r) {
        r = room;
        if (r->until)
            s->count.fragments++; // it gives way
        r->until = now + INET_REASSEMBLY_NS;
        r->source = source;
        r->destination = destination;
        r->id = id;
        r->protocol = ip[9];
        r->total = r->received = 0;
        memset(r->have, 0, sizeof r->have);
    }
    memcpy(r->data + offset, data, n);
    for (size_t b = offset / 8; b < (end + 7) / 8; b++)
        r->have[b / 64] |= UINT64_C(1) << (b % 64);
    r->received = (uint16_t)(r->received + n);
    if (!more)
        r->total = (uint16_t)end;
    // Nothing overlaps and nothing lies past the end, so the count says it all.
    if (!r->total || r->received != r->total)
        return nullptr;
    r->until = 0;
    return r;
}

static void ipv4_input(struct inet *s, const uint8_t *ip, size_t length, uint64_t now, bool looped)
{
    if (length < IPV4 || ip[0] >> 4 != 4) {
        s->count.malformed++;
        return;
    }
    size_t header = (size_t)(ip[0] & 15) * 4, total = be16(ip + 2);
    // The frame may be padded past the datagram.
    if (header < IPV4 || total < header || total > length) {
        s->count.malformed++;
        return;
    }
    if (inet_checksum_end(inet_checksum(ip, header, 0)) != 0) {
        s->count.checksum++;
        return;
    }
    uint32_t source = be32(ip + 12), destination = be32(ip + 16);
    // With no address everything sent to this card is taken, as DHCP needs.
    // What we sent ourselves is ours; from the wire, no loopback address is.
    if (!looped) {
        if (loopback4(source) || loopback4(destination)) {
            s->count.malformed++;
            return;
        }
        if (s->address && destination != s->address && !broadcast(s, destination)) {
            s->count.not_ours++;
            return;
        }
        const struct inet_addr sender = inet_v4(source), us = inet_v4(destination);
        // With no address, still not what is another interface's.
        if (!s->address && s->set && owner(s, &us)) {
            s->count.not_ours++;
            return;
        }
        if (broadcast(s, source) || multicast(source) || inet_is_ours(s, &sender)) {
            s->count.malformed++;
            return;
        }
    }
    const uint8_t *payload = ip + header;
    size_t size = total - header;
    if (be16(ip + 6) & 0x3fff) { // more fragments, or an offset
        const struct inet_reassembly *r = reassemble(s, ip, payload, size, now);
        if (!r)
            return;
        payload = r->data; // the slot is free, and nothing fills it before we return
        size = r->total;
    }
    if (ip[9] == INET_PROTO_ICMP)
        icmp_input(s, source, destination, payload, size, now);
    else {
        const struct inet_addr from = inet_v4(source), to = inet_v4(destination);
        s->ops.deliver(s->ops.ctx, ip[9], &from, &to, payload, size);
    }
}

void inet_input(struct inet *s, const uint8_t *frame, size_t length, uint64_t now)
{
    if (length < ETHER || length > INET_FRAME_MAX) {
        s->count.malformed++;
        return;
    }
    if (memcmp(frame, s->mac, INET_MAC) != 0 && memcmp(frame, everyone, INET_MAC) != 0 &&
        !inet6_wants(s, frame)) {
        s->count.not_ours++;
        return;
    }
    uint16_t type = be16(frame + 12);
    // A multicast group of IPv6 carries nothing else.
    if (type == ETHER_IPV6)
        inet6_input(s, frame + INET_MAC, frame + ETHER, length - ETHER, now, false);
    else if (frame[0] == 0x33)
        s->count.not_ours++;
    else if (type == ETHER_ARP)
        arp_input(s, frame + ETHER, length - ETHER, now);
    else if (type == ETHER_IPV4)
        ipv4_input(s, frame + ETHER, length - ETHER, now, false);
    else
        s->count.not_ours++;
}
