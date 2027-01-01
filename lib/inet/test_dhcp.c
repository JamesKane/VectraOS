// SPDX-License-Identifier: BSD-2-Clause
// The client against a server written here.
#include <rt/test.h>
#include <string.h>
#include <inet/dhcp.h>

#define S UINT64_C(1000000000)
#define MINE UINT32_C(0x0a000207)
#define SERVER UINT32_C(0x0a000201)

static struct inet stack;
static struct dhcp dhcp;
static uint8_t sent[INET_FRAME_MAX];
static unsigned frames, arps, changes;
static struct dhcp_lease last;
static bool have;

static void on_send(void *ctx, const uint8_t *frame, size_t length)
{
    (void)ctx;
    if (frame[12] == 8 && frame[13] == 6) {
        arps++;
        return;
    }
    frames++;
    memcpy(sent, frame, length);
}

static void on_deliver(void *ctx, uint8_t p, const struct inet_addr *s, const struct inet_addr *d,
                       const uint8_t *b, size_t n)
{
    (void)ctx, (void)p, (void)s, (void)d, (void)b, (void)n;
}

static void on_failed(void *ctx, uint8_t p, const struct inet_addr *d, enum inet_unreachable w,
                      uint16_t mtu, const uint8_t *h, size_t n)
{
    (void)ctx, (void)p, (void)d, (void)w, (void)mtu, (void)h, (void)n;
}

static void changed(void *ctx, const struct dhcp_lease *lease)
{
    (void)ctx;
    changes++;
    have = lease != nullptr;
    if (lease)
        last = *lease;
}

static const uint8_t mac[6] = {2, 0, 0, 0, 0, 1};

static void start(void)
{
    struct inet_ops ops = {on_send, on_deliver, on_failed, nullptr};
    inet_init(&stack, mac, &ops);
    struct dhcp_ops d = {changed, nullptr};
    frames = arps = changes = 0;
    have = false;
    static const uint8_t secret[32] = {12, 34};
    dhcp_start(&dhcp, &stack, &d, secret, 0);
}

// The type of the last message sent, and its transaction.
static uint8_t message(uint32_t *xid)
{
    const uint8_t *m = sent + 14 + 20 + 8;
    *xid = (uint32_t)m[4] << 24 | (uint32_t)m[5] << 16 | (uint32_t)m[6] << 8 | m[7];
    return m[242];
}

static void put(uint8_t *p, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        p[i] = (uint8_t)(v >> (24 - 8 * i));
}

static size_t reply(uint8_t *m, uint8_t type, uint32_t xid, uint32_t seconds)
{
    memset(m, 0, 300);
    m[0] = 2, m[1] = 1, m[2] = 6;
    put(m + 4, xid);
    put(m + 16, MINE);
    memcpy(m + 28, mac, 6);
    put(m + 236, 0x63825363);
    uint8_t *o = m + 240;
    const uint32_t values[][2] = {
        {54, SERVER}, {51, seconds}, {1, 0xffffff00}, {3, SERVER}, {6, 0x08080808}};
    *o++ = 53, *o++ = 1, *o++ = type;
    for (int i = 0; i < 5; i++) {
        *o++ = (uint8_t)values[i][0], *o++ = 4;
        put(o, values[i][1]);
        o += 4;
    }
    *o++ = 255;
    return 300;
}

static void answer(uint8_t type, uint32_t seconds, uint64_t now)
{
    uint8_t m[300];
    // The client's own id: a unicast renewal may still be waiting on ARP.
    uint32_t xid = dhcp.xid;
    struct inet_udp udp = {DHCP_SERVER_PORT, DHCP_CLIENT_PORT, m, reply(m, type, xid, seconds)};
    dhcp_input(&dhcp, &udp, now);
}

static void lease(uint32_t seconds)
{
    uint32_t xid;
    CHECK(message(&xid) == 1); // discover
    answer(2, seconds, 0);
    CHECK(message(&xid) == 3); // request
    answer(5, seconds, 0);
    CHECK(dhcp.state == DHCP_CHECKING && !have && arps == 1 && !stack.address);
    dhcp_tick(&dhcp, S);
    CHECK(arps == 2 && !have);
    dhcp_tick(&dhcp, 2 * S);
    CHECK(dhcp.state == DHCP_BOUND && have && stack.address == MINE && stack.gateway == SERVER);
    CHECK(last.prefix == 24 && last.dns_count == 1 && last.dns[0] == 0x08080808);
}

static void test_life(void)
{
    start();
    lease(1000);
    uint32_t xid;
    CHECK(dhcp_deadline(&dhcp) == 500 * S);
    frames = 0;
    dhcp_tick(&dhcp, 500 * S);
    CHECK(dhcp.state == DHCP_RENEWING);
    // Unicast to the server, so it waits for the server's address first.
    CHECK(frames == 0);
    answer(5, 1000, 501 * S);
    CHECK(dhcp.state == DHCP_BOUND && dhcp_deadline(&dhcp) == 1000 * S);
    // Nobody answers: rebinding at seven eighths, then the lease ends.
    dhcp_tick(&dhcp, 1000 * S);
    CHECK(dhcp.state == DHCP_RENEWING);
    dhcp_tick(&dhcp, 1375 * S);
    CHECK(dhcp.state == DHCP_REBINDING && message(&xid) == 3);
    dhcp_tick(&dhcp, 1500 * S);
    CHECK(dhcp.state == DHCP_SELECTING && !have && !stack.address && message(&xid) == 1);
}

static void test_nak_and_conflict(void)
{
    start();
    uint32_t xid;
    answer(2, 100, 0);
    answer(6, 100, 0);
    CHECK(dhcp.state == DHCP_SELECTING && !changes);
    answer(2, 100, 0);
    answer(5, 100, 0);
    stack.probe_answered = true;
    dhcp_tick(&dhcp, S);
    CHECK(dhcp.state == DHCP_WAITING && message(&xid) == 4 && !stack.address && !have);
    dhcp_tick(&dhcp, 11 * S);
    CHECK(dhcp.state == DHCP_SELECTING);
}

// Only the server that was asked, or that gave the lease, is believed in a NAK,
// and no id follows from the one before.
static void test_forgery(void)
{
    start();
    uint32_t first, xid;
    CHECK(message(&first) == 1);
    answer(2, 100, 0);
    uint8_t m[300];
    size_t n = reply(m, 6, dhcp.xid, 0);
    CHECK(m[243] == 54);
    m[248] ^= 1; // another server's id
    struct inet_udp udp = {DHCP_SERVER_PORT, DHCP_CLIENT_PORT, m, n};
    dhcp_input(&dhcp, &udp, 0);
    CHECK(dhcp.state == DHCP_REQUESTING);
    answer(6, 0, 0);
    CHECK(dhcp.state == DHCP_SELECTING && message(&xid) == 1 && xid != first);
    // Not the next of a generator whose output is its state (xorshift).
    uint32_t next = first;
    for (int i = 0; i < 16; i++) {
        next ^= next << 13, next ^= next >> 17, next ^= next << 5;
        CHECK(next != xid);
    }
    start();
    lease(1000);
    dhcp_tick(&dhcp, 500 * S);
    dhcp_tick(&dhcp, 875 * S);
    CHECK(dhcp.state == DHCP_REBINDING);
    n = reply(m, 6, dhcp.xid, 0);
    m[248] ^= 1;
    udp.length = n;
    dhcp_input(&dhcp, &udp, 875 * S);
    CHECK(dhcp.state == DHCP_REBINDING && stack.address == MINE);
    answer(6, 0, 875 * S);
    CHECK(dhcp.state == DHCP_SELECTING && !stack.address);
}

static void test_retries(void)
{
    start();
    uint64_t now = 0;
    for (int i = 0; i < 8; i++) {
        uint64_t next = dhcp_deadline(&dhcp);
        uint64_t wait = next - now, want = (uint64_t)4 << (i < 4 ? i : 4);
        CHECK(wait >= (want - 1) * S && wait <= (want + 1) * S);
        now = next;
        dhcp_tick(&dhcp, now);
    }
    CHECK(frames == 9);
}

// Every byte changed and every length: the sanitizers watch.
static void test_damage(void)
{
    start();
    uint8_t m[300];
    uint32_t xid;
    message(&xid);
    size_t n = reply(m, 2, xid, 100);
    for (size_t i = 0; i < n; i++) {
        for (unsigned v = 0; v < 256; v++) {
            uint8_t keep = m[i];
            m[i] = (uint8_t)v;
            struct inet_udp udp = {DHCP_SERVER_PORT, DHCP_CLIENT_PORT, m, n};
            dhcp_input(&dhcp, &udp, 0);
            dhcp.state = DHCP_SELECTING;
            dhcp.xid = xid;
            m[i] = keep;
        }
        struct inet_udp udp = {DHCP_SERVER_PORT, DHCP_CLIENT_PORT, m, i};
        dhcp_input(&dhcp, &udp, 0);
        dhcp.state = DHCP_SELECTING;
        dhcp.xid = xid;
    }
}

int main(void)
{
    test_life();
    test_nak_and_conflict();
    test_forgery();
    test_retries();
    test_damage();
    return TEST_RESULT();
}
