// SPDX-License-Identifier: BSD-2-Clause
// Two stacks on a link that loses, repeats and reorders.
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <inet/tcp.h>
#include <inet/udp.h>

#define A UINT32_C(0x0a000001)
#define B UINT32_C(0x0a000002)
#define S UINT64_C(1000000000)
// The two ends' addresses, of whichever family the run is.
static struct inet_addr addr_a, addr_b;
static bool six;
#define MS UINT64_C(1000000)
#define QUEUE 2048
#define CAP (64 * 1024)
#define ACCEPTED 8

struct frame {
    size_t length;
    uint8_t bytes[INET_FRAME_MAX];
};

struct end {
    struct inet stack;
    struct tcp tcp;
    struct frame *queue; // sent, not yet carried
    unsigned sent;
    struct tcp_conn accepted[ACCEPTED];
    uint8_t buffers[ACCEPTED][2][CAP];
    unsigned calls, events, take; // take: calls it will accept
    bool deaf;                    // to TCP, while its card still answers
};

static struct end a, b;
static uint64_t now;
static unsigned loss, repeat, reorder, random_state = 1;

static unsigned draw(unsigned below)
{
    random_state = random_state * 1103515245 + 12345;
    return (random_state >> 8) % below;
}

static void on_send(void *ctx, const uint8_t *frame, size_t length)
{
    struct end *e = ctx;
    if (e->sent == QUEUE)
        return;
    e->queue[e->sent].length = length;
    memcpy(e->queue[e->sent++].bytes, frame, length);
}

static void on_deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                       const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    struct end *e = ctx;
    if (protocol == INET_PROTO_TCP && !e->deaf)
        tcp_input(&e->tcp, source, destination, payload, length, now);
}

static void on_failed(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                      enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length)
{
    struct end *e = ctx;
    if (protocol == INET_PROTO_TCP)
        tcp_unreachable(&e->tcp, destination, why, mtu, head, length);
}

static struct tcp_conn *on_accept(void *ctx, struct tcp_conn *listener)
{
    (void)listener;
    struct end *e = ctx;
    if (e->calls >= e->take)
        return nullptr;
    struct tcp_conn *c = &e->accepted[e->calls];
    tcp_conn_init(c, e->buffers[e->calls][0], CAP, e->buffers[e->calls][1], CAP);
    e->calls++;
    return c;
}

static void on_event(void *ctx, struct tcp_conn *c)
{
    (void)c;
    ((struct end *)ctx)->events++;
}

static void drain(void);

static void start(void)
{
    static const uint8_t mac_a[6] = {2, 0, 0, 0, 0, 0xa}, mac_b[6] = {2, 0, 0, 0, 0, 0xb};
    static const uint8_t secret[2][32] = {{1}, {2}};
    struct end *ends[2] = {&a, &b};
    for (int i = 0; i < 2; i++) {
        struct end *e = ends[i];
        struct frame *queue = e->queue ? e->queue : malloc(QUEUE * sizeof *queue);
        memset(e, 0, sizeof *e);
        e->queue = queue;
        e->take = ACCEPTED;
        struct inet_ops ops = {on_send, on_deliver, on_failed, e};
        inet_init(&e->stack, i ? mac_b : mac_a, &ops);
        inet_configure(&e->stack, i ? B : A, 24, 0);
        struct tcp_ops t = {on_accept, on_event, e};
        tcp_init(&e->tcp, &e->stack, &t, secret[i]);
    }
    now = S;
    loss = repeat = reorder = 0;
    addr_a = inet_v4(A), addr_b = inet_v4(B);
    if (six) {
        // Each end's link-local address, checked (RFC 4862) before it is used.
        for (int i = 0; i < 2; i++)
            inet6_up(&ends[i]->stack, now);
        for (int k = 0; k < 8; k++) {
            drain();
            now += INET_RETRY_NS;
            for (int i = 0; i < 2; i++)
                inet_tick(&ends[i]->stack, now);
        }
        drain();
        addr_a = a.stack.six.address[0].address;
        addr_b = b.stack.six.address[0].address;
    }
}

// Carries one frame from `from`, as the link sees fit.
static void carry(struct end *from, struct end *to)
{
    unsigned i = reorder && from->sent > 1 && draw(100) < reorder ? 1 : 0;
    static struct frame f;
    f = from->queue[i];
    bool again = repeat && draw(100) < repeat;
    if (!again) {
        from->sent--;
        memmove(from->queue + i, from->queue + i + 1, (from->sent - i) * sizeof f);
    }
    bool arp = f.bytes[12] == 8 && f.bytes[13] == 6;
    if (arp || !loss || draw(100) >= loss)
        inet_input(&to->stack, f.bytes, f.length, now);
}

static void drain(void)
{
    for (int i = 0; (a.sent || b.sent) && i < 100000; i++) {
        if (a.sent)
            carry(&a, &b);
        if (b.sent)
            carry(&b, &a);
        now += 10000;
    }
}

// Lets time pass to the next thing anyone waits for.
static bool advance(void)
{
    uint64_t next = INET_NEVER;
    const uint64_t deadlines[] = {tcp_deadline(&a.tcp), tcp_deadline(&b.tcp),
                                  inet_deadline(&a.stack), inet_deadline(&b.stack)};
    for (int i = 0; i < 4; i++)
        next = deadlines[i] < next ? deadlines[i] : next;
    if (next == INET_NEVER)
        return false;
    now = next > now ? next : now;
    inet_tick(&a.stack, now);
    inet_tick(&b.stack, now);
    tcp_tick(&a.tcp, now);
    tcp_tick(&b.tcp, now);
    return true;
}

static struct tcp_conn client, listener;
static uint8_t client_tx[CAP], client_rx[CAP];

static void open_pair(void)
{
    tcp_conn_init(&listener, nullptr, 0, nullptr, 0);
    CHECK(tcp_listen(&b.tcp, &listener, nullptr, 17019));
    tcp_conn_init(&client, client_tx, CAP, client_rx, CAP);
    CHECK(tcp_connect(&a.tcp, &client, 50000, &addr_b, 17019, now));
    for (int i = 0; i < 40 && (client.state != TCP_ESTABLISHED || !b.calls ||
                               b.accepted[0].state != TCP_ESTABLISHED);
         i++) {
        drain();
        if (client.state != TCP_ESTABLISHED || b.accepted[0].state != TCP_ESTABLISHED)
            advance();
    }
    CHECK(client.state == TCP_ESTABLISHED && b.accepted[0].state == TCP_ESTABLISHED);
}

static uint8_t pattern(size_t i, int way)
{
    return (uint8_t)(i * 31 + i / 1021 + (size_t)way);
}

// `total` bytes each way at once, then both close.
static void transfer(size_t total)
{
    struct tcp_conn *server = &b.accepted[0];
    struct tcp *stacks[2] = {&a.tcp, &b.tcp};
    struct tcp_conn *conns[2] = {&client, server};
    size_t written[2] = {0}, got[2] = {0};
    bool closed[2] = {false};
    int bad = 0;
    for (int round = 0; round < 200000; round++) {
        for (int i = 0; i < 2; i++) {
            uint8_t chunk[3000];
            size_t n = total - written[i] < sizeof chunk ? total - written[i] : sizeof chunk;
            for (size_t k = 0; k < n; k++)
                chunk[k] = pattern(written[i] + k, i);
            written[i] += tcp_write(stacks[i], conns[i], chunk, n, now);
            if (written[i] == total && !closed[i]) {
                tcp_close(stacks[i], conns[i], now);
                closed[i] = true;
            }
            n = tcp_read(stacks[i], conns[i], chunk, sizeof chunk, now);
            for (size_t k = 0; k < n; k++)
                bad += chunk[k] != pattern(got[i] + k, !i);
            got[i] += n;
        }
        if (got[0] == total && got[1] == total && client.state == TCP_CLOSED &&
            server->state == TCP_CLOSED)
            break;
        if (a.sent || b.sent)
            drain();
        else
            advance();
    }
    CHECK(!bad);
    CHECK(got[0] == total && got[1] == total);
    CHECK(tcp_at_end(&client) && tcp_at_end(server));
    CHECK(client.state == TCP_CLOSED && server->state == TCP_CLOSED);
    CHECK(client.error == TCP_OK && server->error == TCP_OK);
}

static void test_clean(void)
{
    start();
    open_pair();
    CHECK(client.mss == (six ? TCP_MSS - 20 : TCP_MSS) && b.accepted[0].mss == client.mss);
    transfer(1 << 20);
}

static void test_bad_link(void)
{
    static const unsigned kind[][3] = {{5, 0, 0}, {0, 10, 0}, {0, 0, 30}, {8, 5, 20}, {20, 0, 0}};
    for (size_t i = 0; i < sizeof kind / sizeof *kind; i++) {
        for (unsigned seed = 1; seed <= 4; seed++) {
            start();
            random_state = seed * 7919;
            open_pair();
            loss = kind[i][0], repeat = kind[i][1], reorder = kind[i][2];
            transfer(200000);
        }
    }
}

static void test_refused(void)
{
    start();
    tcp_conn_init(&client, client_tx, CAP, client_rx, CAP);
    CHECK(tcp_connect(&a.tcp, &client, 50000, &addr_b, 9, now));
    CHECK(!tcp_connect(&a.tcp, &listener, 50000, &addr_b, 9, now)); // taken
    drain();
    CHECK(client.state == TCP_CLOSED && client.error == TCP_REFUSED);
}

static void test_no_one(void)
{
    start();
    tcp_conn_init(&client, client_tx, CAP, client_rx, CAP);
    CHECK(tcp_connect(&a.tcp, &client, 50000, &addr_b, 9, now));
    drain();
    CHECK(client.state == TCP_CLOSED); // refused; now one whose peer is silent
    CHECK(tcp_connect(&a.tcp, &client, 50001, &addr_b, 9, now));
    for (int i = 0; i < 100 && client.state != TCP_CLOSED; i++) {
        b.deaf = true;
        drain();
        advance();
    }
    CHECK(client.state == TCP_CLOSED && client.error == TCP_TIMED_OUT);
    CHECK(tcp_deadline(&a.tcp) == INET_NEVER);
}

static void test_shut_window(void)
{
    start();
    open_pair();
    static uint8_t data[CAP];
    size_t total = 0;
    for (int i = 0; i < 200; i++) {
        total += tcp_write(&a.tcp, &client, data, sizeof data, now);
        drain();
        advance();
    }
    // The reader has not read: its buffer and ours are full, and it still stands.
    CHECK(total == 2 * CAP && client.state == TCP_ESTABLISHED);
    size_t got = 0;
    for (int i = 0; i < 2000 && got < total; i++) {
        got += tcp_read(&b.tcp, &b.accepted[0], data, sizeof data, now);
        drain();
        if (got < total)
            advance();
    }
    CHECK(got == total);
}

// A quiet connection is probed, stays while the probes are answered, and ends
// when they are not.
static void test_keepalive(void)
{
    start();
    open_pair();
    struct tcp_conn *server = &b.accepted[0];
    drain();
    for (int i = 0; i < 20 && tcp_deadline(&a.tcp) != INET_NEVER; i++) {
        advance();
        drain();
    }
    CHECK(tcp_deadline(&a.tcp) == INET_NEVER);
    uint64_t began = now;
    tcp_keepalive(&a.tcp, &client, TCP_KEEPALIVE_NS, now);
    CHECK(tcp_deadline(&a.tcp) == began + TCP_KEEPALIVE_NS);
    for (int i = 0; i < 20; i++) {
        now = tcp_deadline(&a.tcp);
        tcp_tick(&a.tcp, now);
        CHECK(a.sent == 1);
        drain();
    }
    CHECK(client.state == TCP_ESTABLISHED && server->state == TCP_ESTABLISHED && !client.probes);
    CHECK(now - began >= 20 * TCP_KEEPALIVE_NS);
    // Data after probes is not disturbed by them.
    CHECK(tcp_write(&a.tcp, &client, "hello", 5, now) == 5);
    drain();
    char got[8];
    CHECK(tcp_read(&b.tcp, server, got, sizeof got, now) == 5 && !memcmp(got, "hello", 5));
    for (int i = 0; i < 20 && client.tx_len; i++) {
        advance();
        drain();
    }
    // The peer goes silent.
    began = now;
    for (int i = 0; i < 20 && client.state != TCP_CLOSED; i++) {
        now = tcp_deadline(&a.tcp);
        tcp_tick(&a.tcp, now);
        a.sent = 0;
    }
    CHECK(client.state == TCP_CLOSED && client.error == TCP_TIMED_OUT);
    CHECK(now - began <= (TCP_KEEPALIVE_PROBES + 1) * TCP_KEEPALIVE_NS);
    CHECK(tcp_deadline(&a.tcp) == INET_NEVER);
    // Turned off, it asks nothing.
    start();
    open_pair();
    tcp_keepalive(&a.tcp, &client, S, now);
    tcp_keepalive(&a.tcp, &client, 0, now);
    CHECK(client.keepalive_at == INET_NEVER);
}

// A probed peer's answer may lie past what we expect: it holds a byte of its
// own against our shut window. It is heard all the same.
static void test_keepalive_own_window_shut(void)
{
    start();
    open_pair();
    static uint8_t data[CAP];
    for (int i = 0; i < 20; i++) { // b writes, a does not read
        (void)tcp_write(&b.tcp, &b.accepted[0], data, sizeof data, now);
        drain();
        advance();
    }
    CHECK(client.rx_len == CAP);
    tcp_keepalive(&a.tcp, &client, 2 * S, now);
    uint64_t began = now;
    while (client.state == TCP_ESTABLISHED && now < began + 600 * S) {
        advance();
        drain();
    }
    CHECK(client.state == TCP_ESTABLISHED && b.accepted[0].state == TCP_ESTABLISHED);
}

// A shut window does not put off keepalive: a live peer stays, a silent one
// ends in about the keepalive time.
static void test_keepalive_peer_window_shut(void)
{
    start();
    open_pair();
    static uint8_t data[CAP];
    for (int i = 0; i < 20; i++) { // a writes, b does not read
        (void)tcp_write(&a.tcp, &client, data, sizeof data, now);
        drain();
        advance();
    }
    CHECK(client.tx_len && !client.snd_wnd);
    tcp_keepalive(&a.tcp, &client, TCP_KEEPALIVE_NS, now);
    uint64_t began = now;
    while (client.state == TCP_ESTABLISHED && now < began + 1200 * S) {
        advance();
        drain();
    }
    CHECK(client.state == TCP_ESTABLISHED);
    began = now;
    while (client.state != TCP_CLOSED && now < began + 7200 * S) {
        b.deaf = true;
        advance();
        drain();
    }
    CHECK(client.state == TCP_CLOSED && client.error == TCP_TIMED_OUT);
    CHECK(now - began <= (TCP_KEEPALIVE_PROBES + 2) * TCP_KEEPALIVE_NS);
}

// A close with nothing buffered against a shut window, whose reopening is lost:
// the FIN still arrives.
static void test_close_peer_window_shut(void)
{
    start();
    open_pair();
    static uint8_t data[CAP];
    CHECK(tcp_write(&a.tcp, &client, data, sizeof data, now) == CAP);
    for (int i = 0; i < 20; i++) { // b does not read
        drain();
        advance();
    }
    CHECK(!client.tx_len && !client.snd_wnd);
    tcp_close(&a.tcp, &client, now);
    drain();
    CHECK(client.state == TCP_FIN_WAIT_1);
    size_t got = 0, n;
    loss = 100; // the window update
    while ((n = tcp_read(&b.tcp, &b.accepted[0], data, sizeof data, now)))
        got += n;
    drain();
    loss = 0;
    CHECK(got == CAP);
    uint64_t began = now;
    while (client.state == TCP_FIN_WAIT_1 && now < began + 600 * S && advance())
        drain();
    CHECK(client.state == TCP_FIN_WAIT_2 && b.accepted[0].state == TCP_CLOSE_WAIT);
}

// Segments made up by one who does not know where the connection stands.
static void test_forged(void)
{
    start();
    open_pair();
    struct tcp_conn *server = &b.accepted[0];
    for (int kind = 0; kind < 3; kind++) {
        uint8_t s[20] = {0};
        s[0] = 50000 >> 8, s[1] = 50000 & 0xff;
        s[2] = 17019 >> 8, s[3] = 17019 & 0xff;
        uint32_t seq = server->rcv_nxt + (kind == 0 ? 1000 : 0);
        for (int i = 0; i < 4; i++)
            s[4 + i] = (uint8_t)(seq >> (24 - 8 * i));
        s[12] = 5 << 4;
        s[13] = kind == 0 ? 0x04 : kind == 1 ? 0x02 : 0x10; // RST, SYN, a wild ACK
        if (kind == 2)
            s[8] = (uint8_t)((server->snd_una >> 24) + 64);
        uint16_t sum = inet_transport_checksum(INET_PROTO_TCP, &addr_a, &addr_b, s, sizeof s);
        s[16] = (uint8_t)(sum >> 8), s[17] = (uint8_t)sum;
        b.sent = 0;
        tcp_input(&b.tcp, &addr_a, &addr_b, s, sizeof s, now);
        CHECK(server->state == TCP_ESTABLISHED && b.sent == 1); // a challenge
        b.sent = 0;
    }
    for (int i = 0; i < 100; i++) {
        uint8_t s[20] = {50000 >> 8, 50000 & 0xff, 17019 >> 8, 17019 & 0xff};
        s[12] = 5 << 4, s[13] = 0x02;
        uint16_t sum = inet_transport_checksum(INET_PROTO_TCP, &addr_a, &addr_b, s, sizeof s);
        s[16] = (uint8_t)(sum >> 8), s[17] = (uint8_t)sum;
        tcp_input(&b.tcp, &addr_a, &addr_b, s, sizeof s, now);
    }
    CHECK(b.sent <= 10);
    b.sent = 0;
    // The right reset is believed.
    tcp_release(&a.tcp, &client, now);
    drain();
    CHECK(server->state == TCP_CLOSED && server->error == TCP_RESET);
}

// A SYN from A's `port` to B, which nothing will follow.
static void syn(uint16_t port)
{
    uint8_t s[20] = {(uint8_t)(port >> 8), (uint8_t)port, 17019 >> 8, 17019 & 0xff};
    s[12] = 5 << 4, s[13] = 0x02;
    uint16_t sum = inet_transport_checksum(INET_PROTO_TCP, &addr_a, &addr_b, s, sizeof s);
    s[16] = (uint8_t)(sum >> 8), s[17] = (uint8_t)sum;
    tcp_input(&b.tcp, &addr_a, &addr_b, s, sizeof s, now);
    b.sent = 0;
}

static void test_half_open(void)
{
    start();
    tcp_conn_init(&listener, nullptr, 0, nullptr, 0);
    CHECK(tcp_listen(&b.tcp, &listener, nullptr, 17019));
    CHECK(!tcp_oldest_half_open(&b.tcp, &listener));
    syn(40000);
    syn(40001);
    CHECK(tcp_oldest_half_open(&b.tcp, &listener) == &b.accepted[0]);
    uint64_t began = now;
    while (b.accepted[1].state != TCP_CLOSED && now < began + 60 * S) {
        now = tcp_deadline(&b.tcp);
        tcp_tick(&b.tcp, now);
        b.sent = 0;
    }
    CHECK(now - began <= 8 * S && b.accepted[0].state == TCP_CLOSED);
    CHECK(!tcp_oldest_half_open(&b.tcp, &listener));
}

// Using up one connection's challenges leaves another's.
static void test_challenge_apart(void)
{
    start();
    open_pair();
    static struct tcp_conn second;
    static uint8_t tx[CAP], rx[CAP];
    tcp_conn_init(&second, tx, CAP, rx, CAP);
    CHECK(tcp_connect(&a.tcp, &second, 50001, &addr_b, 17019, now));
    drain();
    CHECK(second.state == TCP_ESTABLISHED && b.accepted[1].state == TCP_ESTABLISHED);
    b.sent = 0;
    for (int i = 0; i < 50; i++)
        syn(50000); // on an open connection: challenged
    for (int way = 0; way < 2; way++) {
        uint8_t s[20] = {50001 >> 8, 50001 & 0xff, 17019 >> 8, 17019 & 0xff};
        s[12] = 5 << 4, s[13] = 0x02;
        uint16_t sum = inet_transport_checksum(INET_PROTO_TCP, &addr_a, &addr_b, s, sizeof s);
        s[16] = (uint8_t)(sum >> 8), s[17] = (uint8_t)sum;
        b.sent = 0;
        tcp_input(&b.tcp, &addr_a, &addr_b, s, sizeof s, now);
        CHECK(b.sent == 1);
    }
}

static void test_damage(void)
{
    start();
    open_pair();
    CHECK(tcp_write(&a.tcp, &client, "hello", 5, now) == 5);
    CHECK(a.sent >= 1);
    struct frame f = a.queue[0];
    a.sent = 0;
    for (int i = 0; i < 20000; i++) {
        uint8_t s[INET_PAYLOAD_MAX];
        size_t from = six ? 14 + 40 : 14 + 20, n = f.length - from;
        memcpy(s, f.bytes + from, n);
        for (int k = 0; k < 3; k++)
            s[draw((unsigned)n)] = (uint8_t)draw(256);
        n = 1 + draw((unsigned)n);
        s[16] = s[17] = 0;
        uint16_t sum = inet_transport_checksum(INET_PROTO_TCP, &addr_a, &addr_b, s, n);
        if (n >= 18)
            s[16] = (uint8_t)(sum >> 8), s[17] = (uint8_t)sum;
        tcp_input(&b.tcp, &addr_a, &addr_b, s, n, now);
        b.sent = 0;
    }
}

int main(void)
{
    // The same over IPv4 and over IPv6.
    for (int family = 0; family < 2; family++) {
        six = family;
        test_clean();
        test_bad_link();
        test_refused();
        test_no_one();
        test_shut_window();
        test_forged();
        test_keepalive();
        test_keepalive_own_window_shut();
        test_keepalive_peer_window_shut();
        test_close_peer_window_shut();
        test_half_open();
        test_challenge_apart();
        test_damage();
    }
    return TEST_RESULT();
}
