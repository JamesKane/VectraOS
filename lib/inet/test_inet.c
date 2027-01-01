// SPDX-License-Identifier: BSD-2-Clause
// Two interfaces on an in-memory link.
#include <rt/test.h>
#include <string.h>
#include <inet/inet.h>

#define WIRE 64
#define A UINT32_C(0x0a000001)
#define B UINT32_C(0x0a000002)
#define S UINT64_C(1000000000)

struct end {
    struct inet stack;
    // What it sent and has not yet been carried.
    uint8_t frame[WIRE][INET_FRAME_MAX];
    size_t length[WIRE];
    unsigned sent;
    // What reached it.
    unsigned delivered, failed;
    uint8_t protocol, data[INET_PAYLOAD_MAX];
    size_t data_length;
    enum inet_unreachable why;
    uint32_t who;
    uint16_t mtu;
};

static void on_send(void *ctx, const uint8_t *frame, size_t length)
{
    struct end *e = ctx;
    CHECK(e->sent < WIRE && length <= INET_FRAME_MAX);
    memcpy(e->frame[e->sent], frame, length);
    e->length[e->sent++] = length;
}

static void on_deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                       const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    (void)destination;
    struct end *e = ctx;
    e->delivered++;
    e->protocol = protocol;
    e->who = inet_addr_v4(source);
    e->data_length = length;
    memcpy(e->data, payload, length);
}

static void on_unreachable(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                           enum inet_unreachable why, uint16_t mtu, const uint8_t *head,
                           size_t length)
{
    struct end *e = ctx;
    e->failed++;
    e->protocol = protocol;
    e->who = inet_addr_v4(destination);
    e->why = why;
    e->mtu = mtu;
    e->data_length = length;
    memcpy(e->data, head, length);
}

static struct end a, b;

static enum inet_error send(struct inet *s, uint8_t protocol, uint32_t to, const uint8_t *data,
                            size_t length, uint64_t now)
{
    const struct inet_addr a4 = inet_v4(to);
    return inet_send(s, protocol, nullptr, &a4, data, length, now);
}

static void start(void)
{
    static const uint8_t mac_a[6] = {2, 0, 0, 0, 0, 0xa}, mac_b[6] = {2, 0, 0, 0, 0, 0xb};
    struct end *ends[2] = {&a, &b};
    for (int i = 0; i < 2; i++) {
        memset(ends[i], 0, sizeof *ends[i]);
        struct inet_ops ops = {on_send, on_deliver, on_unreachable, ends[i]};
        inet_init(&ends[i]->stack, i ? mac_b : mac_a, &ops);
        inet_configure(&ends[i]->stack, i ? B : A, 24, 0);
    }
}

// Carries frames both ways until neither has more to say. Returns how many.
static unsigned run(uint64_t now)
{
    unsigned carried = 0;
    while (a.sent || b.sent) {
        struct end *from = a.sent ? &a : &b, *to = a.sent ? &b : &a;
        static uint8_t frame[INET_FRAME_MAX];
        size_t length = from->length[0];
        memcpy(frame, from->frame[0], length);
        from->sent--;
        memmove(from->frame, from->frame + 1, from->sent * sizeof from->frame[0]);
        memmove(from->length, from->length + 1, from->sent * sizeof from->length[0]);
        inet_input(&to->stack, frame, length, now);
        CHECK(++carried < 100);
    }
    return carried;
}

static size_t echo(uint8_t *m, size_t data)
{
    memset(m, 0, 8 + data);
    m[0] = 8;
    for (size_t i = 0; i < data; i++)
        m[8 + i] = (uint8_t)i;
    uint16_t sum = inet_checksum_end(inet_checksum(m, 8 + data, 0));
    m[2] = (uint8_t)(sum >> 8);
    m[3] = (uint8_t)sum;
    return 8 + data;
}

static void test_checksum(void)
{
    // RFC 1071's example.
    static const uint8_t data[] = {0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7};
    CHECK(inet_checksum_end(inet_checksum(data, 8, 0)) == (uint16_t)~0xddf2);
    CHECK(inet_checksum_end(inet_checksum(data + 2, 6, inet_checksum(data, 2, 0))) ==
          (uint16_t)~0xddf2);
}

static void test_ping(void)
{
    start();
    uint8_t m[64];
    size_t n = echo(m, 33); // an odd length
    CHECK(send(&a.stack, INET_PROTO_ICMP, B, m, n, 0) == INET_OK);
    CHECK(a.sent == 1); // the request for B; the echo waits
    // ARP and its answer, the echo and the reply. B learned A unasked, so its
    // first use of that probes it: two more.
    CHECK(run(0) == 6);
    CHECK(a.delivered == 1 && a.protocol == INET_PROTO_ICMP && a.who == B);
    CHECK(a.data_length == n && a.data[0] == 0 && !memcmp(a.data + 8, m + 8, 33));
    CHECK(!b.delivered);
    // Both know each other now.
    CHECK(send(&a.stack, INET_PROTO_ICMP, B, m, n, S) == INET_OK && run(S) == 2);
    CHECK(send(&a.stack, INET_PROTO_UDP, B, m, n, S) == INET_OK && run(S) == 1);
    CHECK(b.delivered == 1 && b.protocol == INET_PROTO_UDP && b.data_length == n);
}

static void test_no_answer(void)
{
    start();
    static const uint8_t data[12] = "first words";
    CHECK(send(&a.stack, INET_PROTO_UDP, A + 7, data, 4, 0) == INET_OK);
    CHECK(send(&a.stack, INET_PROTO_UDP, A + 7, data, 12, 0) == INET_OK);
    CHECK(a.sent == 1);
    uint64_t now = 0;
    for (int i = 1; i < INET_TRIES; i++) {
        CHECK(inet_deadline(&a.stack) == now + INET_RETRY_NS);
        now += INET_RETRY_NS;
        inet_tick(&a.stack, now);
        CHECK(a.sent == (unsigned)i + 1 && !a.failed);
    }
    inet_tick(&a.stack, now + INET_RETRY_NS);
    CHECK(a.failed == 1 && a.why == INET_UNREACHABLE_HOST && a.who == A + 7);
    CHECK(a.data_length == 12 && !memcmp(a.data, data, 12)); // the latest
    CHECK(inet_deadline(&a.stack) == INET_NEVER);
}

static void test_stale(void)
{
    start();
    uint8_t byte = 1;
    CHECK(send(&a.stack, INET_PROTO_UDP, B, &byte, 1, 0) == INET_OK);
    run(0);
    CHECK(inet_deadline(&a.stack) == INET_REACHABLE_NS);
    inet_tick(&a.stack, INET_REACHABLE_NS);
    CHECK(!a.sent && inet_deadline(&a.stack) == INET_NEVER); // kept, not asked
    // Used: sent at once with the old address, and checked.
    CHECK(send(&a.stack, INET_PROTO_UDP, B, &byte, 1, 40 * S) == INET_OK);
    CHECK(a.sent == 2);
    run(40 * S);
    CHECK(b.delivered == 2);
    CHECK(inet_deadline(&a.stack) == 40 * S + INET_REACHABLE_NS);
    // A neighbour that has gone: probed, then forgotten, with nothing to report.
    inet_tick(&a.stack, 80 * S);
    CHECK(send(&a.stack, INET_PROTO_UDP, B, &byte, 1, 80 * S) == INET_OK);
    a.sent = 0;
    for (uint64_t t = 81; t < 85; t++)
        inet_tick(&a.stack, t * S);
    CHECK(!a.failed && inet_deadline(&a.stack) == INET_NEVER);
}

static void test_routes(void)
{
    start();
    uint8_t byte = 1;
    CHECK(send(&a.stack, INET_PROTO_UDP, 0x08080808, &byte, 1, 0) == INET_UNREACHABLE);
    inet_configure(&a.stack, A, 24, B);
    CHECK(send(&a.stack, INET_PROTO_UDP, 0x08080808, &byte, 1, 0) == INET_OK);
    run(0);
    CHECK(b.stack.count.not_ours == 1); // it came to the gateway's card
    CHECK(send(&a.stack, INET_PROTO_UDP, B, a.data, INET_PAYLOAD_MAX + 1, 0) == INET_TOO_BIG);
    // Broadcasts need no neighbour, and no address.
    inet_configure(&a.stack, 0, 0, 0);
    CHECK(send(&a.stack, INET_PROTO_UDP, B, &byte, 1, 0) == INET_NO_ADDRESS);
    CHECK(send(&a.stack, INET_PROTO_UDP, INET_BROADCAST, &byte, 1, 0) == INET_OK);
    CHECK(run(0) == 1 && b.delivered == 1);
    CHECK(send(&b.stack, INET_PROTO_UDP, B | 0xff, &byte, 1, 0) == INET_OK);
    CHECK(run(0) == 1 && a.delivered == 1); // and one with no address takes it
}

static void test_table(void)
{
    start();
    uint8_t byte = 1;
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        CHECK(send(&a.stack, INET_PROTO_UDP, A + 10 + i, &byte, 1, i) == INET_OK);
        a.sent = 0;
    }
    // All are being asked about: the oldest gives way.
    CHECK(send(&a.stack, INET_PROTO_UDP, B, &byte, 1, 100) == INET_OK);
    a.sent = 0;
    // An address of ours claimed by another is not learned.
    inet_configure(&b.stack, A, 24, 0);
    CHECK(send(&b.stack, INET_PROTO_UDP, A + 10, &byte, 1, 0) == INET_OK);
    run(100);
    CHECK(a.stack.count.conflicts == 1);
}

static bool knows(const struct inet *s, uint32_t address)
{
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        if (s->neighbour[i].state != INET_FREE && inet_addr_v4(&s->neighbour[i].address) == address)
            return true;
    }
    return false;
}

// An ARP request for A from a sender that may be made up.
static void arp_from(uint32_t sender, uint64_t now)
{
    uint8_t f[42] = {0};
    memcpy(f, a.stack.mac, INET_MAC);
    f[12] = 8, f[13] = 6;
    uint8_t *p = f + 14;
    p[1] = 1, p[2] = 8, p[4] = 6, p[5] = 4, p[7] = 1;
    p[8] = 2, p[13] = (uint8_t)sender;
    for (int i = 0; i < 4; i++) {
        p[14 + i] = (uint8_t)(sender >> (24 - 8 * i));
        p[24 + i] = (uint8_t)(A >> (24 - 8 * i));
    }
    inet_input(&a.stack, f, sizeof f, now);
    a.sent = 0;
}

// Neighbours in use stay, whatever is made up around them.
static void test_flood(void)
{
    start();
    static const uint8_t byte = 1;
    CHECK(send(&a.stack, INET_PROTO_UDP, B, &byte, 1, 0) == INET_OK);
    run(0);
    // Made-up senders of ARP requests, then sends that nothing answers.
    for (uint32_t i = 0; i < 100; i++)
        arp_from(A + 10 + i, 1 + i);
    CHECK(knows(&a.stack, B));
    for (uint32_t i = 0; i < 100; i++) {
        CHECK(send(&a.stack, INET_PROTO_UDP, A + 120 + i, &byte, 1, 200 + i) == INET_OK);
        a.sent = 0;
    }
    CHECK(knows(&a.stack, B));
    // A table full of lookups takes nothing heard, but what we send still goes.
    for (uint32_t i = 0; i < 100; i++)
        arp_from(A + 10 + i, 400 + i);
    CHECK(knows(&a.stack, B) && knows(&a.stack, A + 219));
}

static void test_unreachable(void)
{
    start();
    static const uint8_t data[9] = "12345678";
    CHECK(send(&a.stack, INET_PROTO_UDP, B, data, 9, 0) == INET_OK);
    run(0);
    // B says the port is closed: an ICMP error carrying what A sent.
    uint8_t m[8 + 28] = {3, 3};
    uint8_t *ip = m + 8;
    ip[0] = 0x45;
    ip[9] = INET_PROTO_UDP;
    ip[12] = 10, ip[15] = 1;
    ip[16] = 10, ip[19] = 2;
    memcpy(ip + 20, data, 8);
    uint16_t sum = inet_checksum_end(inet_checksum(m, sizeof m, 0));
    m[2] = (uint8_t)(sum >> 8), m[3] = (uint8_t)sum;
    CHECK(send(&b.stack, INET_PROTO_ICMP, A, m, sizeof m, 0) == INET_OK);
    run(0);
    CHECK(a.failed == 1 && a.why == INET_UNREACHABLE_PORT && a.who == B && a.data_length == 8 &&
          !memcmp(a.data, data, 8));
}

// Every cut and every flipped byte of a good frame: nothing traps, and the
// sanitizers see every read.
static void test_damage(void)
{
    start();
    uint8_t m[64], frame[INET_FRAME_MAX];
    size_t n = echo(m, 20);
    CHECK(send(&a.stack, INET_PROTO_ICMP, B, m, n, 0) == INET_OK);
    size_t arp_length = a.length[0];
    memcpy(frame, a.frame[0], arp_length);
    for (int round = 0; round < 2; round++) {
        size_t length = round ? a.length[0] : arp_length;
        if (round) {
            run(0);
            CHECK(send(&a.stack, INET_PROTO_ICMP, B, m, n, 0) == INET_OK);
            length = a.length[0];
            memcpy(frame, a.frame[0], length);
            a.sent = 0;
        }
        for (size_t cut = 0; cut <= length; cut++) {
            uint8_t short_frame[INET_FRAME_MAX];
            memcpy(short_frame, frame, cut);
            inet_input(&b.stack, short_frame, cut, 0);
            b.sent = 0;
        }
        for (size_t i = 0; i < length; i++) {
            for (unsigned bit = 1; bit < 256; bit <<= 1) {
                frame[i] ^= (uint8_t)bit;
                inet_input(&b.stack, frame, length, 0);
                b.sent = 0;
                frame[i] ^= (uint8_t)bit;
            }
        }
    }
    CHECK(b.stack.count.checksum && b.stack.count.malformed);
}

// A fragment of a UDP datagram from B to A: `n` bytes of the pattern at
// `offset`.
static void fragment(uint16_t id, size_t offset, size_t n, bool more, uint64_t now)
{
    uint8_t f[INET_FRAME_MAX] = {0};
    memcpy(f, a.stack.mac, 6);
    memcpy(f + 6, b.stack.mac, 6);
    f[12] = 8;
    uint8_t *ip = f + 14;
    ip[0] = 0x45;
    ip[2] = (uint8_t)((20 + n) >> 8), ip[3] = (uint8_t)(20 + n);
    ip[4] = (uint8_t)(id >> 8), ip[5] = (uint8_t)id;
    uint16_t field = (uint16_t)(offset / 8 | (more ? 0x2000 : 0));
    ip[6] = (uint8_t)(field >> 8), ip[7] = (uint8_t)field;
    ip[8] = 64, ip[9] = INET_PROTO_UDP;
    ip[12] = 10, ip[15] = 2, ip[16] = 10, ip[19] = 1;
    uint16_t sum = inet_checksum_end(inet_checksum(ip, 20, 0));
    ip[10] = (uint8_t)(sum >> 8), ip[11] = (uint8_t)sum;
    for (size_t i = 0; i < n; i++)
        ip[20 + i] = (uint8_t)((offset + i) * 7);
    inet_input(&a.stack, f, 34 + n, now);
}

static bool whole(size_t n)
{
    for (size_t i = 0; i < n; i++) {
        if (a.data[i] != (uint8_t)(i * 7))
            return false;
    }
    return a.data_length == n;
}

static void test_fragments(void)
{
    start();
    // In order, and backwards.
    fragment(1, 0, 800, true, 0);
    CHECK(!a.delivered);
    fragment(1, 800, 301, false, 0);
    CHECK(a.delivered == 1 && whole(1101));
    fragment(2, 1472, 8, false, 0);
    fragment(2, 736, 736, true, 0);
    CHECK(a.delivered == 1);
    fragment(2, 0, 736, true, 0);
    CHECK(a.delivered == 2 && whole(INET_PAYLOAD_MAX) && !a.stack.count.fragments);
    // Too big, empty, and a middle one that is not whole blocks.
    fragment(3, 1472, 16, false, 0);
    fragment(3, 65528, 100, false, 0);
    fragment(3, 0, 0, true, 0);
    fragment(3, 0, 13, true, 0);
    CHECK(a.stack.count.fragments == 4);
    // One over another gives the datagram up.
    fragment(4, 0, 16, true, 0);
    fragment(4, 8, 16, true, 0);
    fragment(4, 16, 8, false, 0);
    CHECK(a.delivered == 2);
    // So do two ends, and an end short of what came.
    fragment(5, 32, 8, false, 0);
    fragment(5, 16, 8, false, 0);
    fragment(6, 64, 8, true, 0);
    fragment(6, 16, 8, false, 0);
    fragment(6, 0, 16, true, 0);
    CHECK(a.delivered == 2);
    // A piece past the end that is known.
    fragment(7, 16, 8, false, 0);
    fragment(7, 24, 8, true, 0);
    CHECK(a.delivered == 2);
    // One never finished is forgotten: its tail does not complete it later.
    start();
    fragment(8, 0, 8, true, 0);
    fragment(8, 8, 8, false, INET_REASSEMBLY_NS);
    CHECK(!a.delivered && a.stack.count.fragments == 1);
    // More at once than there is room for: the oldest goes.
    start();
    for (uint16_t id = 0; id <= INET_REASSEMBLIES; id++)
        fragment(id, 0, 8, true, id);
    fragment(INET_REASSEMBLIES, 8, 8, false, 10);
    CHECK(a.delivered == 1);
    fragment(0, 8, 8, false, 10);
    CHECK(a.delivered == 1);
    // Whatever the fields say.
    uint32_t r = 1;
    for (int i = 0; i < 200000; i++) {
        r = r * 1103515245 + 12345;
        uint32_t v = r >> 8;
        fragment((uint16_t)(v % 3), (v >> 2) % 200 * 8, (v >> 10) % 400, v >> 19 & 1,
                 (uint64_t)i * 1000000);
    }
}

int main(void)
{
    test_fragments();
    test_checksum();
    test_ping();
    test_no_answer();
    test_stale();
    test_routes();
    test_table();
    test_flood();
    test_unreachable();
    test_damage();
    return TEST_RESULT();
}
