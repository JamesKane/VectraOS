// SPDX-License-Identifier: BSD-2-Clause
// IPv6: addresses as text, neighbour discovery, autoconfiguration from a router
// written here, ICMPv6, loopback and UDP, on two stacks joined in memory.
#include <rt/test.h>
#include <string.h>
#include <inet/udp.h>

#include "bytes.h"

#define S UINT64_C(1000000000)
#define WIRE 64

struct end {
    struct inet stack;
    uint8_t frame[WIRE][INET_FRAME_MAX];
    size_t length[WIRE];
    unsigned sent;
    unsigned delivered, failed;
    uint8_t protocol, data[INET_FRAME_MAX];
    size_t data_length;
    struct inet_addr who, whom;
    enum inet_unreachable why;
    uint16_t mtu;
};

static struct end a, b;
static uint64_t now;

static void on_send(void *ctx, const uint8_t *frame, size_t length)
{
    struct end *e = ctx;
    CHECK(e->sent < WIRE && length <= INET_FRAME_MAX);
    if (e->sent == WIRE)
        return;
    memcpy(e->frame[e->sent], frame, length);
    e->length[e->sent++] = length;
}

static void on_deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                       const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    struct end *e = ctx;
    e->delivered++;
    e->protocol = protocol;
    e->who = *source;
    e->whom = *destination;
    e->data_length = length;
    memcpy(e->data, payload, length);
}

static void on_failed(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                      enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length)
{
    struct end *e = ctx;
    e->failed++;
    e->protocol = protocol;
    e->who = *destination;
    e->why = why;
    e->mtu = mtu;
    e->data_length = length;
    memcpy(e->data, head, length);
}

static struct inet_addr addr(const char *text)
{
    struct inet_addr out = {};
    CHECK(inet_addr_parse(text, strlen(text), &out));
    return out;
}

static const uint8_t mac_a[6] = {2, 0, 0, 0, 0, 0xa}, mac_b[6] = {2, 0, 0, 0, 0, 0xb};

static void run(void)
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
        CHECK(++carried < 200);
        if (carried >= 200)
            return;
    }
}

static void pass(uint64_t ns)
{
    uint64_t end = now + ns;
    run();
    while (now < end) {
        uint64_t next = inet_deadline(&a.stack), other = inet_deadline(&b.stack);
        next = other < next ? other : next;
        now = next > end ? end : next > now ? next : now;
        inet_tick(&a.stack, now);
        inet_tick(&b.stack, now);
        run();
        if (next > end)
            return;
    }
}

static void start(void)
{
    struct end *ends[2] = {&a, &b};
    for (int i = 0; i < 2; i++) {
        memset(ends[i], 0, sizeof *ends[i]);
        struct inet_ops ops = {on_send, on_deliver, on_failed, ends[i]};
        inet_init(&ends[i]->stack, i ? mac_b : mac_a, &ops);
    }
    now = S;
    inet6_up(&a.stack, now);
    inet6_up(&b.stack, now);
}

static void text(const char *in, const char *out)
{
    struct inet_addr x = addr(in);
    char s[INET_ADDR_TEXT];
    size_t n = inet_addr_format(s, &x);
    CHECK(n == strlen(s) && !strcmp(s, out));
    struct inet_addr y = addr(s);
    CHECK(inet_addr_eq(&x, &y));
}

static void test_text(void)
{
    text("::", "::");
    text("::1", "::1");
    text("1::", "1::");
    text("FE80::0:1", "fe80::1");
    text("2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1");
    text("2001:0:0:1:0:0:0:1", "2001:0:0:1::1");
    text("1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8");
    text("1:0:3:4:5:6:7:8", "1:0:3:4:5:6:7:8");
    text("::ffff:10.0.2.2", "10.0.2.2");
    text("64:ff9b::10.0.2.2", "64:ff9b::a00:202");
    text("1.2.3.4", "1.2.3.4");
    text("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff");
    static const char *const bad[] = {"",
                                      ":",
                                      ":::",
                                      "1::2::3",
                                      "1:2:3",
                                      "1:2:3:4:5:6:7:8:9",
                                      "12345::",
                                      "g::",
                                      "::1%0",
                                      "[::1]",
                                      "1.2.3",
                                      "1.2.3.4.5",
                                      "256.0.0.1",
                                      "::1.2.3",
                                      "1:",
                                      "::1:",
                                      ":1::",
                                      "1:2:3:4:5:6:7::8",
                                      "1:2:3:4:5:6:7:1.2.3.4"};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        struct inet_addr x;
        CHECK(!inet_addr_parse(bad[i], strlen(bad[i]), &x));
    }
}

static void test_link(void)
{
    start();
    struct inet_addr from = addr("fe80::ff:fe00:a"), to = addr("fe80::ff:fe00:b");
    // Not used until it has been checked.
    CHECK(a.stack.six.address[0].state == INET6_TENTATIVE);
    CHECK(inet_udp_send(&a.stack, 5, nullptr, &to, 6, "x", 1, now) == INET_NO_ADDRESS);
    pass(2 * S);
    CHECK(a.stack.six.address[0].state == INET6_PREFERRED);
    CHECK(inet_addr_eq(&a.stack.six.address[0].address, &from));
    CHECK(inet_udp_send(&a.stack, 5, nullptr, &to, 6, "hello", 5, now) == INET_OK);
    run();
    struct inet_udp u;
    CHECK(b.delivered == 1 && b.protocol == INET_PROTO_UDP && inet_addr_eq(&b.who, &from));
    CHECK(inet_udp_parse(&b.who, &b.whom, b.data, b.data_length, &u) && u.length == 5 &&
          u.destination_port == 6 && !memcmp(u.data, "hello", 5));
    // A checksum of none is refused in IPv6.
    b.data[6] = b.data[7] = 0;
    CHECK(!inet_udp_parse(&b.who, &b.whom, b.data, b.data_length, &u));
    CHECK(inet_payload_max(&a.stack, &to) == 1460);
    static uint8_t big[1500];
    CHECK(inet_udp_send(&a.stack, 5, nullptr, &to, 6, big, 1453, now) == INET_TOO_BIG);
    CHECK(inet_udp_send(&a.stack, 5, nullptr, &to, 6, big, 1452, now) == INET_OK);
    run();
    CHECK(b.delivered == 2 && b.data_length == 1460);
    // No one there: the neighbour is asked three times and given up.
    struct inet_addr nobody = addr("fe80::99");
    CHECK(inet_udp_send(&a.stack, 5, nullptr, &nobody, 6, "x", 1, now) == INET_OK);
    pass(5 * S);
    CHECK(a.failed == 1 && a.why == INET_UNREACHABLE_HOST && inet_addr_eq(&a.who, &nobody));
    // Off the link with no router.
    struct inet_addr far = addr("2001:db8::1");
    CHECK(inet_udp_send(&a.stack, 5, nullptr, &far, 6, "x", 1, now) == INET_NO_ADDRESS);
}

static void test_duplicate(void)
{
    start();
    memcpy(b.stack.mac, mac_a, 6); // the same card's address
    b.stack.six = (struct inet6){};
    inet6_up(&b.stack, now);
    // Each has the other's Ethernet address as its own, so hears it only by
    // multicast, which is how the check is made.
    uint8_t frame[INET_FRAME_MAX];
    size_t length = b.length[b.sent - 1];
    memcpy(frame, b.frame[b.sent - 1], length);
    frame[11] ^= 1; // from another card
    a.sent = b.sent = 0;
    inet_input(&a.stack, frame, length, now);
    CHECK(a.stack.six.address[0].state == INET6_DUPLICATE);
    // One that has its address says so to one that checks it.
    start();
    pass(2 * S);
    struct inet6_address *mine = &b.stack.six.address[0];
    mine->address = a.stack.six.address[0].address;
    mine->state = INET6_TENTATIVE;
    mine->probe_at = now + S;
    struct inet_addr global = addr("2001:db8::5");
    CHECK(inet6_add(&a.stack, &global, 64, now));
    pass(2 * S);
    a.sent = b.sent = 0;
    CHECK(inet6_add(&b.stack, &global, 64, now));
    pass(2 * S);
    CHECK(b.stack.six.address[1].state == INET6_DUPLICATE);
    CHECK(!inet_is_ours(&b.stack, &global) && inet_is_ours(&a.stack, &global));
}

// ---- a router ----

struct advert {
    uint16_t lifetime;
    uint32_t valid, preferred;
    uint8_t flags; // of the prefix
};

// A router advertisement from fe80::1 to all nodes, into a's card.
static void advertise(const struct advert *v, uint8_t hops, const char *source)
{
    uint8_t f[14 + 40 + 16 + 8 + 32 + 24 + 8] = {0x33, 0x33, 0, 0, 0, 1, 2, 0, 0, 0, 0, 1};
    put_be16(f + 12, 0x86dd);
    uint8_t *ip = f + 14, *m = ip + 40;
    size_t n = sizeof f - 14 - 40;
    ip[0] = 0x60;
    put_be16(ip + 4, (uint16_t)n);
    ip[6] = 58;
    ip[7] = hops;
    struct inet_addr from = addr(source), to = addr("ff02::1"), prefix = addr("2001:db8:1::"),
                     dns = addr("2001:db8:1::53");
    memcpy(ip + 8, from.b, 16);
    memcpy(ip + 24, to.b, 16);
    m[0] = 134;
    m[4] = 64;
    put_be16(m + 6, v->lifetime);
    uint8_t *o = m + 16;
    o[0] = 1, o[1] = 1, o[2] = 2, o[7] = 1;
    o += 8;
    o[0] = 3, o[1] = 4, o[2] = 64, o[3] = v->flags;
    put_be32(o + 4, v->valid);
    put_be32(o + 8, v->preferred);
    memcpy(o + 16, prefix.b, 16);
    o += 32;
    o[0] = 25, o[1] = 3;
    put_be32(o + 4, v->lifetime);
    memcpy(o + 8, dns.b, 16);
    o += 24;
    o[0] = 5, o[1] = 1;
    put_be32(o + 4, 1400);
    put_be16(m + 2, inet_transport_checksum(INET_PROTO_ICMPV6, &from, &to, m, n));
    inet_input(&a.stack, f, sizeof f, now);
}

static void test_router(void)
{
    start();
    pass(2 * S);
    const struct advert v = {.lifetime = 1800, .valid = 86400, .preferred = 14400, .flags = 0xc0};
    // Only from the link, and only from a link-local address.
    advertise(&v, 64, "fe80::1");
    advertise(&v, 255, "2001:db8::1");
    CHECK(!a.stack.six.router[0].until && a.stack.six.address[1].state == INET6_NONE);
    advertise(&v, 255, "fe80::1");
    CHECK(a.stack.six.router[0].until == now + 1800 * S && a.stack.six.mtu == 1400);
    CHECK(a.stack.six.address[1].state == INET6_TENTATIVE && a.stack.six.dns[0].until);
    pass(2 * S);
    struct inet_addr mine = addr("2001:db8:1::ff:fe00:a"), far = addr("2001:db8:ffff::1"), source;
    CHECK(a.stack.six.address[1].state == INET6_PREFERRED && inet_is_ours(&a.stack, &mine));
    CHECK(inet_source(&a.stack, &far, &source) == INET_OK && inet_addr_eq(&source, &mine));
    a.sent = 0;
    CHECK(inet_udp_send(&a.stack, 1, nullptr, &far, 2, "x", 1, now) == INET_OK);
    // To the router's card, and its address checked, being only heard of.
    CHECK(a.sent == 2 && !memcmp(a.frame[0], "\x02\0\0\0\0\x01", 6));
    // A later advertisement cannot cut the address's life short (RFC 4862 §5.5.3).
    struct advert shorter = {.lifetime = 0, .valid = 1, .preferred = 0, .flags = 0xc0};
    advertise(&shorter, 255, "fe80::1");
    CHECK(a.stack.six.address[1].valid_until == now + 7200 * S);
    CHECK(a.stack.six.address[1].state == INET6_DEPRECATED && !a.stack.six.router[0].until);
    pass(7201 * S);
    CHECK(a.stack.six.address[1].state == INET6_NONE && !inet_is_ours(&a.stack, &mine));
}

static size_t echo_request(uint8_t *m, const struct inet_addr *from, const struct inet_addr *to)
{
    memset(m, 0, 16);
    m[0] = 128;
    memcpy(m + 8, "ping-v6!", 8);
    put_be16(m + 2, inet_transport_checksum(INET_PROTO_ICMPV6, from, to, m, 16));
    return 16;
}

static void test_icmp(void)
{
    start();
    pass(2 * S);
    struct inet_addr from = a.stack.six.address[0].address, to = b.stack.six.address[0].address;
    struct inet_addr all = addr("ff02::1");
    const struct inet_addr *targets[] = {&to, &all};
    for (int i = 0; i < 2; i++) {
        uint8_t m[16];
        size_t n = echo_request(m, &from, targets[i]);
        unsigned was = a.delivered;
        CHECK(inet_send(&a.stack, INET_PROTO_ICMPV6, nullptr, targets[i], m, n, now) == INET_OK);
        run();
        CHECK(a.delivered == was + 1 && a.data[0] == 129 && !memcmp(a.data + 8, "ping-v6!", 8));
        CHECK(inet_addr_eq(&a.who, &to));
    }
    // Errors about what was sent: a port, and a packet too big.
    static const struct {
        uint8_t type, code;
        uint32_t word;
        enum inet_unreachable why;
        uint16_t mtu;
    } errors[] = {{1, 4, 0, INET_UNREACHABLE_PORT, 0},
                  {2, 0, 600, INET_UNREACHABLE_SIZE, INET6_MTU_MIN},
                  {2, 0, 1400, INET_UNREACHABLE_SIZE, 1400},
                  {3, 0, 0, INET_UNREACHABLE_HOST, 0}};
    for (unsigned i = 0; i < 4; i++) {
        uint8_t m[8 + 40 + 8] = {errors[i].type, errors[i].code};
        put_be32(m + 4, errors[i].word);
        m[8] = 0x60;
        m[8 + 6] = INET_PROTO_UDP;
        memcpy(m + 8 + 8, from.b, 16);
        memcpy(m + 8 + 24, to.b, 16);
        put_be16(m + 2, inet_transport_checksum(INET_PROTO_ICMPV6, &to, &from, m, sizeof m));
        unsigned was = a.failed;
        CHECK(inet_send(&b.stack, INET_PROTO_ICMPV6, nullptr, &from, m, sizeof m, now) == INET_OK);
        run();
        CHECK(a.failed == was + 1 && a.why == errors[i].why && a.mtu == errors[i].mtu);
        CHECK(a.protocol == INET_PROTO_UDP && inet_addr_eq(&a.who, &to) && a.data_length == 8);
    }
}

static void test_loopback(void)
{
    start();
    inet_configure(&a.stack, 0x0a000001, 24, 0);
    pass(2 * S);
    struct inet_addr own6 = a.stack.six.address[0].address;
    const char *const to[] = {"127.0.0.1", "::1", "10.0.0.1"};
    for (unsigned i = 0; i < 4; i++) {
        struct inet_addr t = i < 3 ? addr(to[i]) : own6;
        unsigned was = a.delivered;
        CHECK(inet_udp_send(&a.stack, 1, nullptr, &t, 2, "me", 2, now) == INET_OK);
        CHECK(a.delivered == was && inet_deadline(&a.stack) == 0); // never from inside
        a.sent = 0;
        inet_tick(&a.stack, now);
        CHECK(a.delivered == was + 1 && inet_addr_eq(&a.who, &t) && inet_addr_eq(&a.whom, &t));
        CHECK(!a.sent);
    }
    // From the wire, a loopback address is nobody's.
    uint8_t f[14 + 40 + 8] = {2, 0, 0, 0, 0, 0xa, 2, 0, 0, 0, 0, 0xb, 0x86, 0xdd, 0x60};
    f[14 + 5] = 8, f[14 + 6] = 17, f[14 + 7] = 64;
    struct inet_addr one = addr("::1");
    memcpy(f + 14 + 8, one.b, 16);
    memcpy(f + 14 + 24, own6.b, 16);
    unsigned was = a.delivered;
    uint64_t bad = a.stack.count.malformed;
    inet_input(&a.stack, f, sizeof f, now);
    CHECK(a.delivered == was && a.stack.count.malformed == bad + 1);
}

int main(void)
{
    test_text();
    test_link();
    test_duplicate();
    test_router();
    test_icmp();
    test_loopback();
    return TEST_RESULT();
}
