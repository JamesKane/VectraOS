// SPDX-License-Identifier: BSD-2-Clause
#include <inet/inet.h>
#include <rt/string.h>

#include "bytes.h"

#define ETHER 14
#define ETHER_IPV4 0x0800
#define ETHER_ARP 0x0806
#define ARP_BYTES 28
#define ARP_REQUEST 1
#define ARP_REPLY 2
#define IPV4 20
#define ICMP 8
#define ICMP_ECHO_REPLY 0
#define ICMP_UNREACHABLE 3
#define ICMP_ECHO 8
#define TTL 64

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
    memset(s->neighbour, 0, sizeof s->neighbour);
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

static void transmit(struct inet *s, uint8_t *frame, size_t length, const uint8_t to[INET_MAC],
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
    transmit(s, frame, sizeof frame, to, ETHER_ARP);
}

static struct inet_neighbour *find(struct inet *s, uint32_t address)
{
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        struct inet_neighbour *n = &s->neighbour[i];
        if (n->state != INET_FREE && n->address == address)
            return n;
    }
    return nullptr;
}

// A free entry, else one to give up: first one we never sent to, then one still
// being asked about (which may have no one to answer), then a stale one, then
// any; the longest unused of its kind. One only heard from takes none that we
// send to, so that what arrives unasked cannot put those out.
static struct inet_neighbour *room(struct inet *s, bool heard)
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

// The neighbour said what its address is: send what waited.
static void confirm(struct inet *s, struct inet_neighbour *n, const uint8_t mac[INET_MAC],
                    uint64_t now)
{
    memcpy(n->mac, mac, INET_MAC);
    n->state = INET_REACHABLE;
    n->deadline = now + INET_REACHABLE_NS;
    if (n->held) {
        size_t length = n->held;
        n->held = 0;
        transmit(s, n->frame, length, n->mac, ETHER_IPV4);
    }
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
    struct inet_neighbour *n = sender ? find(s, sender) : nullptr;
    if (!n && ours && sender) { // only one who speaks to us takes an entry
        n = room(s, true);
        if (n) {
            *n = (struct inet_neighbour){.state = INET_STALE, .address = sender, .used = now};
            memcpy(n->mac, mac, INET_MAC);
        }
    }
    if (n) {
        if (operation == ARP_REPLY && ours)
            confirm(s, n, mac, now);
        else if (n->state == INET_INCOMPLETE) {
            confirm(s, n, mac, now);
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

// The frame of one datagram, built in `frame`. Returns its length.
static size_t datagram(struct inet *s, uint8_t *frame, uint8_t protocol, uint32_t destination,
                       const uint8_t *payload, size_t length)
{
    uint8_t *ip = frame + ETHER;
    memset(ip, 0, IPV4);
    ip[0] = 0x45;
    put_be16(ip + 2, (uint16_t)(IPV4 + length));
    put_be16(ip + 4, s->id++);
    ip[6] = 0x40; // don't fragment
    ip[8] = TTL;
    ip[9] = protocol;
    put_be32(ip + 12, s->address);
    put_be32(ip + 16, destination);
    put_be16(ip + 10, inet_checksum_end(inet_checksum(ip, IPV4, 0)));
    if (length)
        memcpy(ip + IPV4, payload, length);
    return ETHER + IPV4 + length;
}

enum inet_error inet_send(struct inet *s, uint8_t protocol, uint32_t destination,
                          const uint8_t *payload, size_t length, uint64_t now)
{
    if (length > INET_PAYLOAD_MAX)
        return INET_TOO_BIG;
    uint8_t frame[INET_FRAME_MAX];
    if (broadcast(s, destination)) {
        size_t n = datagram(s, frame, protocol, destination, payload, length);
        transmit(s, frame, n, everyone, ETHER_IPV4);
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
    struct inet_neighbour *n = find(s, next);
    if (!n) {
        n = room(s, false);
        *n = (struct inet_neighbour){.state = INET_INCOMPLETE,
                                     .sent = true,
                                     .address = next,
                                     .used = now,
                                     .tries = 1,
                                     .deadline = now + INET_RETRY_NS};
        n->held = datagram(s, n->frame, protocol, destination, payload, length);
        arp(s, ARP_REQUEST, everyone, nullptr, next);
        return INET_OK;
    }
    n->used = now;
    n->sent = true;
    if (n->state == INET_INCOMPLETE) { // the latest takes the one place
        n->held = datagram(s, n->frame, protocol, destination, payload, length);
        return INET_OK;
    }
    size_t size = datagram(s, frame, protocol, destination, payload, length);
    transmit(s, frame, size, n->mac, ETHER_IPV4);
    if (n->state == INET_STALE) {
        n->state = INET_PROBE;
        n->tries = 1;
        n->deadline = now + INET_RETRY_NS;
        arp(s, ARP_REQUEST, n->mac, nullptr, next);
    }
    return INET_OK;
}

void inet_tick(struct inet *s, uint64_t now)
{
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        struct inet_neighbour *n = &s->neighbour[i];
        if (n->state == INET_FREE || n->state == INET_STALE || now < n->deadline)
            continue;
        if (n->state == INET_REACHABLE) {
            n->state = INET_STALE;
        } else if (n->tries < INET_TRIES) {
            n->tries++;
            n->deadline = now + INET_RETRY_NS;
            arp(s, ARP_REQUEST, n->state == INET_PROBE ? n->mac : everyone, nullptr, n->address);
        } else {
            n->state = INET_FREE;
            if (n->held) {
                const uint8_t *ip = n->frame + ETHER;
                size_t payload = n->held - ETHER - IPV4;
                n->held = 0;
                s->ops.failed(s->ops.ctx, ip[9], be32(ip + 16), INET_UNREACHABLE_HOST, 0, ip + IPV4,
                              payload);
            }
        }
    }
}

uint64_t inet_deadline(const struct inet *s)
{
    uint64_t next = INET_NEVER;
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        const struct inet_neighbour *n = &s->neighbour[i];
        if (n->state != INET_FREE && n->state != INET_STALE && n->deadline < next)
            next = n->deadline;
    }
    return next;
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
    s->ops.failed(s->ops.ctx, ip[9], be32(ip + 16), why,
                  why == INET_UNREACHABLE_SIZE ? be16(m + 6) : 0, ip + header, inner - header);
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
    } else if (m[0] == ICMP_ECHO && s->address && destination == s->address &&
               length <= INET_PAYLOAD_MAX) {
        uint8_t reply[INET_PAYLOAD_MAX];
        memcpy(reply, m, length);
        reply[0] = ICMP_ECHO_REPLY;
        reply[2] = reply[3] = 0;
        put_be16(reply + 2, inet_checksum_end(inet_checksum(reply, length, 0)));
        // A full table or a source off the link with no gateway: not answered.
        (void)inet_send(s, INET_PROTO_ICMP, source, reply, length, now);
    } else {
        s->ops.deliver(s->ops.ctx, INET_PROTO_ICMP, source, destination, m, length);
    }
}

static void ipv4_input(struct inet *s, const uint8_t *ip, size_t length, uint64_t now)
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
    if (s->address && destination != s->address && !broadcast(s, destination)) {
        s->count.not_ours++;
        return;
    }
    if (broadcast(s, source) || multicast(source) || (s->address && source == s->address)) {
        s->count.malformed++;
        return;
    }
    if (be16(ip + 6) & 0x3fff) { // more fragments, or an offset
        s->count.fragments++;
        return;
    }
    const uint8_t *payload = ip + header;
    if (ip[9] == INET_PROTO_ICMP)
        icmp_input(s, source, destination, payload, total - header, now);
    else
        s->ops.deliver(s->ops.ctx, ip[9], source, destination, payload, total - header);
}

void inet_input(struct inet *s, const uint8_t *frame, size_t length, uint64_t now)
{
    if (length < ETHER || length > INET_FRAME_MAX) {
        s->count.malformed++;
        return;
    }
    if (memcmp(frame, s->mac, INET_MAC) != 0 && memcmp(frame, everyone, INET_MAC) != 0) {
        s->count.not_ours++;
        return;
    }
    uint16_t type = be16(frame + 12);
    if (type == ETHER_ARP)
        arp_input(s, frame + ETHER, length - ETHER, now);
    else if (type == ETHER_IPV4)
        ipv4_input(s, frame + ETHER, length - ETHER, now);
    else
        s->count.not_ours++;
}
