// SPDX-License-Identifier: BSD-2-Clause
// A host and a node talking, factotum's part done here.
#include <rt/test.h>
#include <string.h>
#include <gateconn/gateconn.h>

#define S GC_SECOND

static const uint8_t node_key[32] = {8}, host_key[32] = {16}, e1[32] = {24}, e2[32] = {32};

static struct gc host, node;
static uint8_t host_in[70000], node_in[70000], wire[70000];

// Feeds n bytes a piece at a time; returns the first event.
static enum gc_event feed(struct gc *c, const uint8_t *bytes, size_t n, size_t piece,
                          struct gc_item *item)
{
    enum gc_event e = GC_MORE;
    while (n && e == GC_MORE) {
        size_t k = n < piece ? n : piece, left = k;
        const uint8_t *p = bytes;
        e = gc_input(c, &p, &left, item);
        bytes += k - left;
        n -= k - left;
    }
    return e;
}

static void begin(size_t node_capacity)
{
    uint8_t m1[GW_PREFIX + NOISE_MESSAGE1], node_public[32], m2[NOISE_MESSAGE2];
    crypto_x25519_public(node_public, node_key);
    gc_node(&node, node_in, node_capacity, 0);
    gc_host(&host, host_in, sizeof host_in, host_key, node_public, e1, m1, 0);
    struct gc_item item;
    CHECK(feed(&node, m1, sizeof m1, 7, &item) == GC_MESSAGE1 && item.length == NOISE_MESSAGE1);
    struct noise hs;
    struct noise_transport keys;
    size_t got = 0;
    noise_responder(&hs, GW_PROLOGUE, GW_PROLOGUE_LENGTH, node_key);
    CHECK(noise_read1(&hs, item.data, item.length, nullptr, 0, &got));
    CHECK(noise_write2(&hs, e2, nullptr, 0, m2) && noise_split(&hs, &keys));
    uint8_t out[GW_PREFIX + NOISE_MESSAGE2];
    gc_accept(&node, m2, &keys, out, S);
    CHECK(feed(&host, out, sizeof out, 1, &item) == GC_OPEN);
}

static void request(const char *const *words, unsigned count)
{
    uint8_t body[GW_REQUEST_MAX];
    size_t n = gw_request_build(body, sizeof body, words, count);
    size_t length = gc_send(&host, GW_REQUEST, body, n, wire, sizeof wire, S);
    CHECK(length);
    struct gc_item item;
    CHECK(feed(&node, wire, length, 3, &item) == GC_REQUEST && item.length == n);
}

static enum gc_event node_to_host(enum gw_type type, const void *body, size_t n,
                                  struct gc_item *item)
{
    size_t length = gc_send(&node, type, body, n, wire, sizeof wire, 2 * S);
    CHECK(length);
    return feed(&host, wire, length, 11, item);
}

// A host whose private key is elsewhere (an import).
static void test_dial(void)
{
    uint8_t node_public[32], m1[GW_PREFIX + NOISE_MESSAGE1], out[GW_PREFIX + NOISE_MESSAGE2];
    uint8_t message1[NOISE_MESSAGE1], m2[NOISE_MESSAGE2];
    crypto_x25519_public(node_public, node_key);
    struct noise mine, theirs;
    noise_initiator(&mine, GW_PROLOGUE, GW_PROLOGUE_LENGTH, host_key, node_public);
    CHECK(noise_write1(&mine, e1, nullptr, 0, message1));
    gc_node(&node, node_in, GC_REQUEST_BUFFER, 0);
    gc_dial(&host, host_in, sizeof host_in, message1, m1, 0);
    struct gc_item item;
    CHECK(feed(&node, m1, sizeof m1, 7, &item) == GC_MESSAGE1);
    noise_responder(&theirs, GW_PROLOGUE, GW_PROLOGUE_LENGTH, node_key);
    struct noise_transport node_keys, host_keys;
    size_t got = 0;
    CHECK(noise_read1(&theirs, item.data, item.length, nullptr, 0, &got));
    CHECK(noise_write2(&theirs, e2, nullptr, 0, m2) && noise_split(&theirs, &node_keys));
    gc_accept(&node, m2, &node_keys, out, S);
    CHECK(feed(&host, out, sizeof out, 5, &item) == GC_MESSAGE2 && item.length == NOISE_MESSAGE2);
    // Nothing may be sent, and nothing more taken, before the keys.
    CHECK(!gc_send(&host, GW_REQUEST, "log", 4, wire, sizeof wire, S));
    CHECK(noise_read2(&mine, item.data, item.length, nullptr, 0, &got));
    CHECK(noise_split(&mine, &host_keys));
    gc_keys(&host, &host_keys);
    const char *words[] = {"export", "tree"};
    request(words, 2);
    uint8_t reply[64];
    size_t n = gw_reply_build(reply, sizeof reply, 0, "", 0);
    CHECK(node_to_host(GW_REPLY, reply, n, &item) == GC_REPLY && !item.status);
    CHECK(node_to_host(GW_DATA, "9p", 2, &item) == GC_DATA && item.length == 2);
    // Never answered: closed in time.
    gc_dial(&host, host_in, sizeof host_in, message1, m1, 0);
    CHECK(!gc_expired(&host, GC_OPEN_DEADLINE - 1) && gc_expired(&host, GC_OPEN_DEADLINE));
}

static void test_operation(void)
{
    begin(GC_REQUEST_BUFFER);
    // Nothing but a request may go first.
    CHECK(!gc_send(&node, GW_DATA, "x", 1, wire, sizeof wire, S));
    const char *words[] = {"log"};
    request(words, 1);
    CHECK(!gc_send(&host, GW_EXIT, "\0\0\0\0", 4, wire, sizeof wire, S));

    uint8_t reply[64];
    size_t n = gw_reply_build(reply, sizeof reply, 0, "ok", 2);
    struct gc_item item;
    CHECK(node_to_host(GW_REPLY, reply, n, &item) == GC_REPLY);
    CHECK(!item.status && item.length == 2 && !memcmp(item.data, "ok", 2));
    CHECK(node_to_host(GW_DATA, "lines", 5, &item) == GC_DATA && item.length == 5);
    CHECK(node_to_host(GW_END, nullptr, 0, &item) == GC_END);
    CHECK(!gc_send(&node, GW_DATA, "x", 1, wire, sizeof wire, S));
    CHECK(node_to_host(GW_REPLY, reply, n, &item) == GC_CLOSE);
    CHECK(host.state == GC_CLOSED && gc_deadline(&host) == GC_NEVER);
}

// A large record once the node has a large buffer.
static void test_data_from_host(void)
{
    begin(GC_REQUEST_BUFFER);
    const char *words[] = {"update", "build=1"};
    request(words, 2);
    gc_buffer(&node, node_in, sizeof node_in);
    static uint8_t big[GW_BODY_MAX];
    memset(big, 0x5a, sizeof big);
    size_t length = gc_send(&host, GW_DATA, big, sizeof big, wire, sizeof wire, S);
    struct gc_item item;
    CHECK(feed(&node, wire, length, 1460, &item) == GC_DATA);
    CHECK(item.length == sizeof big && !memcmp(item.data, big, sizeof big));
}

// The buffer is changed with a record partly in.
static void test_buffer_mid_record(void)
{
    begin(GC_REQUEST_BUFFER);
    const char *words[] = {"update", "build=1"};
    request(words, 2);
    static uint8_t body[600], other[GW_FRAME_MAX];
    for (size_t i = 0; i < sizeof body; i++)
        body[i] = (uint8_t)i;
    size_t length = gc_send(&host, GW_DATA, body, sizeof body, wire, sizeof wire, S);
    struct gc_item item;
    CHECK(length && feed(&node, wire, 100, 100, &item) == GC_MORE);
    gc_buffer(&node, other, sizeof other);
    CHECK(feed(&node, wire + 100, length - 100, 100, &item) == GC_DATA);
    CHECK(item.length == sizeof body && !memcmp(item.data, body, sizeof body));
}

static void test_violations(void)
{
    struct gc_item item;
    // A ping before the request.
    begin(GC_REQUEST_BUFFER);
    size_t length = gc_send(&host, GW_PING, nullptr, 0, wire, sizeof wire, S);
    CHECK(feed(&node, wire, length, 100, &item) == GC_CLOSE);
    // A record changed on the way.
    begin(GC_REQUEST_BUFFER);
    length = gc_send(&host, GW_REQUEST, "status", 7, wire, sizeof wire, S);
    wire[length - 1] ^= 1;
    CHECK(feed(&node, wire, length, 100, &item) == GC_CLOSE);
    // A record longer than a request may be, refused by its length alone.
    begin(GC_REQUEST_BUFFER);
    uint8_t prefix[GW_PREFIX];
    gw_put_prefix(prefix, GC_REQUEST_BUFFER + 1);
    CHECK(feed(&node, prefix, sizeof prefix, 2, &item) == GC_CLOSE);
    // Message 1 of the wrong size.
    gc_node(&node, node_in, GC_REQUEST_BUFFER, 0);
    gw_put_prefix(prefix, NOISE_MESSAGE1 + 1);
    CHECK(feed(&node, prefix, sizeof prefix, 2, &item) == GC_CLOSE);
}

static void test_time(void)
{
    uint8_t out[GC_CONTROL];
    struct gc_item item;
    gc_node(&node, node_in, GC_REQUEST_BUFFER, 5 * S);
    CHECK(gc_deadline(&node) == 15 * S && !gc_expired(&node, 15 * S - 1));
    CHECK(gc_expired(&node, 15 * S) && node.state == GC_CLOSED);

    begin(GC_REQUEST_BUFFER);
    CHECK(gc_expired(&node, 10 * S)); // the handshake alone is not enough

    begin(GC_REQUEST_BUFFER);
    const char *words[] = {"status"};
    request(words, 1);
    CHECK(!gc_expired(&node, 11 * S));
    // The node is quiet: it pings, and the host answers.
    uint64_t now = node.sent + GC_PING_AFTER;
    size_t length = gc_control(&node, out, sizeof out, now);
    CHECK(length == GC_CONTROL);
    CHECK(feed(&host, out, length, 5, &item) == GC_MORE && gc_deadline(&host) == 0);
    length = gc_control(&host, out, sizeof out, now);
    CHECK(length && feed(&node, out, length, 5, &item) == GC_MORE && !node.pings);
    // Three with no answer, then closed.
    for (int i = 0; i < GC_PINGS; i++) {
        now = gc_deadline(&node);
        CHECK(!gc_expired(&node, now));
        CHECK(gc_control(&node, out, sizeof out, now));
    }
    now = gc_deadline(&node);
    CHECK(!gc_control(&node, out, sizeof out, now));
    CHECK(gc_expired(&node, now) && node.state == GC_CLOSED);
}

static void test_ops(void)
{
    struct gw_request r = {.count = 1, .word = {"status"}};
    enum gc_op op;
    CHECK(gc_op_parse(&r, &op) && op == GC_OP_STATUS);
    CHECK(gc_op_info(op)->role == GW_ROLE_TERMINAL && !gc_op_info(op)->alone);
    r.word[0] = "commit";
    CHECK(!gc_op_parse(&r, &op));
    r.count = 2, r.word[1] = "stamp=x";
    CHECK(gc_op_parse(&r, &op) && gc_op_info(op)->alone);
    r.word[0] = "shutdown";
    CHECK(!gc_op_parse(&r, &op));
    for (unsigned i = 0; i < GC_OPS; i++)
        CHECK(gc_op_info((enum gc_op)i)->name);
    CHECK(!gc_op_info(GC_OPS));
}

int main(void)
{
    test_dial();
    test_operation();
    test_data_from_host();
    test_buffer_mid_record();
    test_violations();
    test_time();
    test_ops();
    return TEST_RESULT();
}
