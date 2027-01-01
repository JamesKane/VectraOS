// SPDX-License-Identifier: BSD-2-Clause
// A host with two interfaces, each on a link of its own with one other host:
//   a[0] 10.0.0.1/24          -- b 10.0.0.2
//   a[1] 192.168.1.1/24 gw .254 -- c 192.168.1.2
#include <inet/tcp.h>
#include <inet/udp.h>
#include <rt/test.h>
#include <string.h>

#define WIRE 64
#define CAP 4096

struct end {
    struct inet stack;
    struct tcp *tcp;
    uint8_t frame[WIRE][INET_FRAME_MAX];
    size_t length[WIRE];
    unsigned sent, delivered;
    struct inet_addr from, to;
};

static struct end a[2], b, c;
static struct inet_set set;
static struct tcp tcp_a, tcp_c;

static void on_send(void *ctx, const uint8_t *frame, size_t length)
{
    struct end *e = ctx;
    CHECK(e->sent < WIRE);
    memcpy(e->frame[e->sent], frame, length);
    e->length[e->sent++] = length;
}

static void on_deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                       const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    struct end *e = ctx;
    e->delivered++;
    e->from = *source;
    e->to = *destination;
    if (protocol == INET_PROTO_TCP && e->tcp)
        tcp_input(e->tcp, source, destination, payload, length, 0);
}

static void on_failed(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                      enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length)
{
    (void)ctx, (void)protocol, (void)destination, (void)why, (void)mtu, (void)head, (void)length;
}

static struct inet_addr four(uint8_t p, uint8_t q, uint8_t r, uint8_t s)
{
    return inet_v4((uint32_t)p << 24 | (uint32_t)q << 16 | (uint32_t)r << 8 | s);
}

static void end_init(struct end *e, uint8_t mac)
{
    memset(e, 0, sizeof *e);
    const uint8_t address[6] = {2, 0, 0, 0, 0, mac};
    inet_init(&e->stack, address, &(struct inet_ops){on_send, on_deliver, on_failed, e});
}

static void start(void)
{
    end_init(&a[0], 1);
    end_init(&a[1], 2);
    end_init(&b, 3);
    end_init(&c, 4);
    set = (struct inet_set){};
    CHECK(inet_join(&set, &a[0].stack) && inet_join(&set, &a[1].stack));
    CHECK(inet_join(&set, &a[0].stack) && set.count == 2);
    inet_configure(&a[0].stack, 0x0a000001, 24, 0);
    inet_configure(&a[1].stack, 0xc0a80101, 24, 0xc0a801fe);
    inet_configure(&b.stack, 0x0a000002, 24, 0);
    inet_configure(&c.stack, 0xc0a80102, 24, 0);
}

// One frame from `from` to `to`, if there is one.
static bool carry(struct end *from, struct end *to)
{
    if (!from->sent)
        return false;
    static uint8_t f[INET_FRAME_MAX];
    size_t n = from->length[0];
    memcpy(f, from->frame[0], n);
    from->sent--;
    memmove(from->frame, from->frame + 1, from->sent * sizeof from->frame[0]);
    memmove(from->length, from->length + 1, from->sent * sizeof from->length[0]);
    inet_input(&to->stack, f, n, 0);
    return true;
}

static void run(void)
{
    for (int i = 0; i < 1000; i++) {
        bool more = carry(&a[0], &b);
        more |= carry(&b, &a[0]);
        more |= carry(&a[1], &c);
        more |= carry(&c, &a[1]);
        inet_tick(&a[0].stack, 0);
        inet_tick(&a[1].stack, 0);
        if (!more && !a[0].stack.loop_count && !a[1].stack.loop_count)
            return;
    }
    CHECK(!"it never stops");
}

static enum inet_error udp(const struct inet_addr *to)
{
    return inet_udp_send(&a[0].stack, 5000, nullptr, to, 6000, "x", 1, 0);
}

static void test_routes(void)
{
    start();
    const struct inet_addr to_b = four(10, 0, 0, 2), to_c = four(192, 168, 1, 2),
                           far = four(8, 8, 8, 8), mine0 = four(10, 0, 0, 1),
                           mine1 = four(192, 168, 1, 1);
    struct inet_addr source;
    CHECK(inet_source(&a[0].stack, &to_b, &source) == INET_OK && inet_addr_eq(&source, &mine0));
    CHECK(inet_source(&a[0].stack, &to_c, &source) == INET_OK && inet_addr_eq(&source, &mine1));
    // Only the second has a gateway.
    CHECK(inet_source(&a[0].stack, &far, &source) == INET_OK && inet_addr_eq(&source, &mine1));
    CHECK(inet_is_ours(&a[0].stack, &mine1) && inet_is_ours(&a[1].stack, &mine0));
    CHECK(!inet_is_ours(&a[0].stack, &to_c) && !inet_is_ours(&b.stack, &mine0));
    CHECK(udp(&to_b) == INET_OK);
    run();
    CHECK(b.delivered == 1 && !c.delivered && inet_addr_eq(&b.from, &mine0));
    CHECK(udp(&to_c) == INET_OK);
    run();
    CHECK(c.delivered == 1 && b.delivered == 1 && inet_addr_eq(&c.from, &mine1));
    // Far goes to the gateway, which no one answers for.
    CHECK(udp(&far) == INET_OK);
    CHECK(a[1].sent == 1 && !a[0].sent);
    a[1].sent = 0;
    // Our own other address is ourselves: nothing reaches a wire.
    CHECK(udp(&mine1) == INET_OK);
    CHECK(!a[0].sent && !a[1].sent);
    run();
    CHECK(a[1].delivered == 1);
}

// What arrives on one interface for the other's address is not taken, nor what
// claims to be from us.
static void test_strong(void)
{
    start();
    // b says the second address is behind it.
    const struct inet_addr mine1 = four(192, 168, 1, 1), mine0 = four(10, 0, 0, 1);
    inet_configure(&b.stack, 0x0a000002, 24, 0x0a000001);
    CHECK(inet_udp_send(&b.stack, 1, nullptr, &mine1, 2, "x", 1, 0) == INET_OK);
    run();
    CHECK(!a[0].delivered && !a[1].delivered && a[0].stack.count.not_ours);
    CHECK(!a[0].stack.count.malformed);
    inet_configure(&b.stack, 0xc0a80101, 24, 0x0a000001); // b takes our second address
    CHECK(inet_udp_send(&b.stack, 1, nullptr, &mine0, 2, "x", 1, 0) == INET_OK);
    run();
    CHECK(!a[0].delivered && a[0].stack.count.malformed);
}

// An interface with no address takes nothing for another's.
static void test_strong_unaddressed(void)
{
    start();
    const struct inet_addr mine0 = four(10, 0, 0, 1), mine1 = four(192, 168, 1, 1);
    inet_configure(&c.stack, 0xc0a80102, 24, 0xc0a80101);
    CHECK(inet_udp_send(&c.stack, 1, nullptr, &mine0, 2, "x", 1, 0) == INET_OK);
    run(); // c learns the card's address from this
    CHECK(!a[1].delivered);
    inet_configure(&a[1].stack, 0, 0, 0);
    CHECK(inet_udp_send(&c.stack, 1, nullptr, &mine0, 2, "x", 1, 0) == INET_OK);
    run();
    CHECK(!a[1].delivered && !a[0].delivered);
    (void)mine1;
}

// The addresses that are no interface's own, yet are received on.
static void test_shared(void)
{
    start();
    const struct inet_addr all = inet_v4(INET_BROADCAST), net1 = four(192, 168, 1, 255),
                           group = four(224, 0, 0, 251), one = four(192, 168, 1, 2),
                           mine = four(10, 0, 0, 1);
    CHECK(inet_is_shared(&a[0].stack, &all) && inet_is_shared(&a[0].stack, &net1));
    CHECK(inet_is_shared(&a[0].stack, &group));
    CHECK(!inet_is_shared(&a[0].stack, &one) && !inet_is_shared(&a[0].stack, &mine));
}

// A card whose link is down loses to one that is up.
static void test_link_down(void)
{
    start();
    const struct inet_addr far = four(8, 8, 8, 8), mine0 = four(10, 0, 0, 1),
                           mine1 = four(192, 168, 1, 1), to_b = four(10, 0, 0, 2);
    struct inet_addr source;
    inet_configure(&a[0].stack, 0x0a000001, 24, 0x0a0000fe);
    CHECK(inet_source(&a[0].stack, &far, &source) == INET_OK && inet_addr_eq(&source, &mine0));
    a[0].stack.down = true;
    CHECK(inet_source(&a[0].stack, &far, &source) == INET_OK && inet_addr_eq(&source, &mine1));
    // With no other way, it is still the one.
    CHECK(inet_source(&a[0].stack, &to_b, &source) == INET_OK && inet_addr_eq(&source, &mine1));
    a[1].stack.down = true;
    CHECK(inet_source(&a[0].stack, &to_b, &source) == INET_OK && inet_addr_eq(&source, &mine0));
}

// An IPv6 address that goes is said; one set again as it was stays.
static void test_address_lost(void)
{
    start();
    struct inet *s = &a[0].stack;
    inet6_up(s, 0);
    struct inet_addr one, two;
    CHECK(inet_addr_parse("2001:db8::1", 11, &one) && inet_addr_parse("2001:db8::2", 11, &two));
    inet6_static(s, &one, 64, 0);
    for (uint64_t now = 0; now <= 2 * INET_RETRY_NS; now += INET_RETRY_NS)
        inet_tick(s, now);
    CHECK(inet_is_ours(s, &one) && !s->lost);
    inet6_static(s, &one, 64, 3 * INET_RETRY_NS);
    CHECK(inet_is_ours(s, &one) && !s->lost);
    inet6_static(s, &two, 64, 3 * INET_RETRY_NS);
    CHECK(!inet_is_ours(s, &one) && s->lost);
    for (uint64_t now = 3 * INET_RETRY_NS; now <= 5 * INET_RETRY_NS; now += INET_RETRY_NS)
        inet_tick(s, now);
    s->lost = false;
    inet6_static(s, nullptr, 0, 6 * INET_RETRY_NS);
    CHECK(!inet_is_ours(s, &two) && s->lost);
    // One whose time is up.
    inet6_static(s, &one, 64, 7 * INET_RETRY_NS);
    for (uint64_t now = 7 * INET_RETRY_NS; now <= 9 * INET_RETRY_NS; now += INET_RETRY_NS)
        inet_tick(s, now);
    s->lost = false;
    for (unsigned i = 1; i < INET6_ADDRESSES; i++) {
        if (s->six.address[i].state != INET6_NONE)
            s->six.address[i].valid_until = 10 * INET_RETRY_NS;
    }
    inet_tick(s, 10 * INET_RETRY_NS);
    CHECK(!inet_is_ours(s, &one) && s->lost);
}

static struct tcp_conn *accepted;
static struct tcp_conn child;
static uint8_t buffers[4][CAP];

static struct tcp_conn *accept(void *ctx, struct tcp_conn *listener)
{
    (void)ctx, (void)listener;
    tcp_conn_init(&child, buffers[2], CAP, buffers[3], CAP);
    return accepted = &child;
}

static void event(void *ctx, struct tcp_conn *conn)
{
    (void)ctx, (void)conn;
}

// One TCP stack over both: a connection by the second interface.
static void test_tcp_second(void)
{
    start();
    static const uint8_t secret[32] = {1};
    tcp_init(&tcp_a, &a[0].stack, &(struct tcp_ops){accept, event, nullptr}, secret);
    tcp_init(&tcp_c, &c.stack, &(struct tcp_ops){accept, event, nullptr}, secret);
    a[0].tcp = a[1].tcp = &tcp_a;
    c.tcp = &tcp_c;
    static struct tcp_conn client, listener;
    tcp_conn_init(&listener, nullptr, 0, nullptr, 0);
    CHECK(tcp_listen(&tcp_c, &listener, nullptr, 7));
    tcp_conn_init(&client, buffers[0], CAP, buffers[1], CAP);
    const struct inet_addr to_c = four(192, 168, 1, 2), mine1 = four(192, 168, 1, 1);
    CHECK(tcp_connect(&tcp_a, &client, 50000, &to_c, 7, 0));
    run();
    CHECK(client.state == TCP_ESTABLISHED && inet_addr_eq(&client.local, &mine1));
    CHECK(tcp_write(&tcp_a, &client, "hello", 5, 0) == 5);
    run();
    char got[8];
    CHECK(accepted && tcp_read(&tcp_c, accepted, got, sizeof got, 0) == 5);
    CHECK(!b.delivered);
}

// A link-local address is ambiguous: the interface that has heard of it.
static void test_link_local(void)
{
    start();
    inet6_up(&a[0].stack, 0);
    inet6_up(&a[1].stack, 0);
    inet6_up(&c.stack, 0);
    for (uint64_t now = 0; now <= 2 * INET_RETRY_NS; now += INET_RETRY_NS) {
        inet_tick(&a[0].stack, now);
        inet_tick(&a[1].stack, now);
        inet_tick(&c.stack, now);
    }
    a[0].sent = a[1].sent = c.sent = 0;
    const struct inet_addr theirs = c.stack.six.address[0].address,
                           mine1 = a[1].stack.six.address[0].address;
    // c speaks first, so that the second interface has heard it.
    CHECK(inet_udp_send(&c.stack, 1, nullptr, &mine1, 2, "x", 1, 0) == INET_OK);
    run();
    CHECK(a[1].delivered == 1);
    struct inet_addr source;
    CHECK(inet_source(&a[0].stack, &theirs, &source) == INET_OK && inet_addr_eq(&source, &mine1));
    CHECK(inet_udp_send(&a[0].stack, 2, nullptr, &theirs, 1, "y", 1, 0) == INET_OK);
    run();
    CHECK(c.delivered == 1 && inet_addr_eq(&c.from, &mine1));
}

int main(void)
{
    test_routes();
    test_strong();
    test_strong_unaddressed();
    test_shared();
    test_link_down();
    test_address_lost();
    test_tcp_second();
    test_link_local();
    return TEST_RESULT();
}
