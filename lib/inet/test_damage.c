// SPDX-License-Identifier: BSD-2-Clause
// Damaged and made-up frames into a stack with TCP on it, and damaged text into
// the address parser: nothing read or written out of place (the host tests run
// under the sanitizers).
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <inet/tcp.h>
#include <inet/udp.h>

#include "bytes.h"

static struct inet stack;
static struct tcp tcp;
static struct tcp_conn listener, accepted;
static uint8_t tx[4096], rx[4096];
static uint64_t now = 1000000000;
static uint32_t random_state = 7;

static uint32_t draw(uint32_t below)
{
    random_state = random_state * 1103515245 + 12345;
    return (random_state >> 8) % below;
}

static void on_send(void *ctx, const uint8_t *frame, size_t length)
{
    (void)ctx, (void)frame;
    CHECK(length <= INET_FRAME_MAX);
}

static void on_deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                       const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    (void)ctx;
    struct inet_udp udp;
    if (protocol == INET_PROTO_TCP)
        tcp_input(&tcp, source, destination, payload, length, now);
    else if (protocol == INET_PROTO_UDP)
        (void)inet_udp_parse(source, destination, payload, length, &udp);
}

static void on_failed(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                      enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length)
{
    (void)ctx;
    if (protocol == INET_PROTO_TCP)
        tcp_unreachable(&tcp, destination, why, mtu, head, length);
}

static struct tcp_conn *on_accept(void *ctx, struct tcp_conn *l)
{
    (void)ctx, (void)l;
    if (accepted.state != TCP_CLOSED)
        tcp_release(&tcp, &accepted, now);
    tcp_conn_init(&accepted, tx, sizeof tx, rx, sizeof rx);
    return &accepted;
}

static void on_event(void *ctx, struct tcp_conn *c)
{
    (void)ctx, (void)c;
}

static void start(void)
{
    static const uint8_t mac[6] = {2, 0, 0, 0, 0, 0xa};
    static const uint8_t secret[32] = {3};
    inet_init(&stack, mac, &(struct inet_ops){on_send, on_deliver, on_failed, nullptr});
    inet_configure(&stack, 0x0a000001, 24, 0x0a000002);
    inet6_up(&stack, now);
    now += 2000000000;
    inet_tick(&stack, now);
    tcp_init(&tcp, &stack, &(struct tcp_ops){on_accept, on_event, nullptr}, secret);
    tcp_conn_init(&listener, nullptr, 0, nullptr, 0);
    tcp_conn_init(&accepted, tx, sizeof tx, rx, sizeof rx);
    CHECK(tcp_listen(&tcp, &listener, nullptr, 80));
}

// A datagram of some protocol, its checksums right so that damage reaches past
// them. Returns the frame's length.
static size_t make(uint8_t *f)
{
    static const uint8_t protocols[] = {1, 6, 17, 58, 58, 58, 0, 43, 44, 60};
    bool six = draw(3) != 0;
    memset(f, 0, INET_FRAME_MAX);
    const uint8_t mac[6] = {2, 0, 0, 0, 0, 0xa};
    memcpy(f, mac, 6);
    if (!draw(4))
        memcpy(f, "\x33\x33\x00\x00\x00\x01", 6);
    f[11] = 1;
    uint8_t protocol = protocols[draw(sizeof protocols)];
    size_t n = 8 + draw(120);
    struct inet_addr from, to;
    uint8_t *ip = f + 14, *p;
    if (six) {
        put_be16(f + 12, 0x86dd);
        from = (struct inet_addr){{0xfe, 0x80, [15] = (uint8_t)(1 + draw(3))}};
        to = draw(3) ? stack.six.address[0].address : (struct inet_addr){{0xff, 0x02, [15] = 1}};
        ip[0] = 0x60;
        put_be16(ip + 4, (uint16_t)n);
        ip[6] = protocol;
        ip[7] = draw(4) ? 255 : 64;
        memcpy(ip + 8, from.b, 16);
        memcpy(ip + 24, to.b, 16);
        p = ip + 40;
    } else {
        put_be16(f + 12, draw(5) ? 0x0800 : 0x0806);
        from = inet_v4(0x0a000002), to = inet_v4(0x0a000001);
        ip[0] = 0x45;
        put_be16(ip + 2, (uint16_t)(20 + n));
        ip[8] = 64;
        ip[9] = protocol;
        put_be32(ip + 12, 0x0a000002);
        put_be32(ip + 16, 0x0a000001);
        put_be16(ip + 10, inet_checksum_end(inet_checksum(ip, 20, 0)));
        p = ip + 20;
    }
    for (size_t i = 0; i < n; i++)
        p[i] = (uint8_t)draw(256);
    if (protocol == 58) {
        static const uint8_t types[] = {1, 2, 3, 4, 128, 133, 134, 135, 136};
        p[0] = types[draw(sizeof types)];
        p[1] = draw(5) ? 0 : p[1];
        // Options that walk, some of the time.
        for (size_t at = p[0] == 134 ? 16 : 24; at + 8 <= n && draw(8);) {
            static const uint8_t kinds[] = {1, 2, 3, 5, 25};
            p[at] = kinds[draw(sizeof kinds)];
            p[at + 1] = (uint8_t)(1 + draw(4));
            at += (size_t)p[at + 1] * 8;
        }
        if (p[0] >= 133 && n >= 24 && p[0] != 134)
            memcpy(p + 8, stack.six.address[0].address.b, 16);
        p[2] = p[3] = 0;
        put_be16(p + 2, inet_transport_checksum(58, &from, &to, p, n));
    } else if (protocol == 6 && n >= 20) {
        put_be16(p + 2, 80);
        p[12] = (uint8_t)((5 + draw(3)) << 4);
        p[16] = p[17] = 0;
        put_be16(p + 16, inet_transport_checksum(6, &from, &to, p, n));
    } else if (protocol == 17) {
        put_be16(p + 4, (uint16_t)n);
        p[6] = p[7] = 0;
        put_be16(p + 6, inet_transport_checksum(17, &from, &to, p, n));
    } else if (protocol == 1) {
        p[0] = draw(2) ? 8 : 3;
        p[2] = p[3] = 0;
        put_be16(p + 2, inet_checksum_end(inet_checksum(p, n, 0)));
    }
    return (size_t)(p - f) + n;
}

static void test_frames(void)
{
    start();
    for (unsigned i = 0; i < 200000; i++) {
        static uint8_t built[INET_FRAME_MAX];
        size_t n = make(built);
        if (draw(2)) {
            for (unsigned k = draw(6); k; k--)
                built[draw((uint32_t)n)] = (uint8_t)draw(256);
            if (!draw(4))
                n = draw((uint32_t)n + 1);
        }
        // A copy of the exact size, so that reading past it is seen.
        uint8_t *f = malloc(n ? n : 1);
        memcpy(f, built, n);
        inet_input(&stack, f, n, now);
        free(f);
        now += draw(1000000);
        if (!draw(64)) {
            inet_tick(&stack, now);
            tcp_tick(&tcp, now);
        }
        if (!draw(20000))
            start();
    }
}

static void test_text(void)
{
    static const char alphabet[] = "0123456789abcdefg:.%*![]";
    for (unsigned i = 0; i < 200000; i++) {
        size_t n = draw(48);
        char *s = malloc(n ? n : 1);
        for (size_t k = 0; k < n; k++)
            s[k] = alphabet[draw(sizeof alphabet - 1)];
        struct inet_addr a;
        if (inet_addr_parse(s, n, &a)) {
            char out[INET_ADDR_TEXT];
            struct inet_addr b;
            size_t length = inet_addr_format(out, &a);
            CHECK(inet_addr_parse(out, length, &b) && inet_addr_eq(&a, &b));
        }
        free(s);
    }
}

int main(void)
{
    test_frames();
    test_text();
    return TEST_RESULT();
}
