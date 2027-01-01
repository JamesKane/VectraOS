// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <string.h>
#include <gatewire/gatewire.h>

static uint64_t seed = UINT64_C(0x2545f4914f6cdd1d);

static uint64_t next(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

static uint8_t buffer[GW_FRAME_MAX], wire[GW_PREFIX + GW_FRAME_MAX], body[GW_FRAME_MAX];

static void test_reader(void)
{
    // Three messages, cut at every size of chunk.
    static const size_t lengths[] = {96, 17, 300};
    size_t total = 0;
    for (int m = 0; m < 3; m++) {
        gw_put_prefix(wire + total, lengths[m]);
        total += GW_PREFIX;
        for (size_t i = 0; i < lengths[m]; i++)
            wire[total++] = (uint8_t)(m + i);
    }
    for (size_t chunk = 1; chunk <= total; chunk++) {
        struct gw_reader r;
        gw_reader_init(&r, buffer, sizeof buffer);
        gw_reader_limit(&r, 17, GW_FRAME_MAX);
        int got = 0;
        for (size_t at = 0; at < total; at += chunk) {
            const uint8_t *data = wire + at;
            size_t n = total - at < chunk ? total - at : chunk, length;
            enum gw_read result;
            while ((result = gw_reader_push(&r, &data, &n, &length)) == GW_MESSAGE) {
                CHECK(got < 3 && length == lengths[got]);
                CHECK(buffer[0] == (uint8_t)got &&
                      buffer[length - 1] == (uint8_t)(got + length - 1));
                got++;
            }
            CHECK(result == GW_MORE && n == 0);
        }
        CHECK(got == 3);
    }

    // Each bound, one past it, and nothing taken of the message.
    static const struct {
        size_t min, max, capacity, length;
        bool good;
    } cases[] = {
        {96, 96, 200, 95, false},        {96, 96, 200, 96, true},     {96, 96, 200, 97, false},
        {17, 65535, 100, 101, false},    {17, 65535, 100, 100, true}, {17, 65535, 65535, 16, false},
        {17, 65535, 65535, 65535, true}, {1, 65535, 65535, 0, false},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        struct gw_reader r;
        gw_reader_init(&r, buffer, cases[i].capacity);
        gw_reader_limit(&r, cases[i].min, cases[i].max);
        gw_put_prefix(wire, cases[i].length);
        const uint8_t *data = wire;
        size_t n = GW_PREFIX + cases[i].length, length = 0;
        enum gw_read result = gw_reader_push(&r, &data, &n, &length);
        CHECK(result == (cases[i].good ? GW_MESSAGE : GW_BAD));
        if (!cases[i].good) {
            CHECK(n == cases[i].length);
            CHECK(gw_reader_push(&r, &data, &n, &length) == GW_BAD);
        }
    }

    // Without a limit set, nothing is accepted.
    struct gw_reader r;
    gw_reader_init(&r, buffer, sizeof buffer);
    gw_put_prefix(wire, 96);
    const uint8_t *data = wire;
    size_t n = 98, length;
    CHECK(gw_reader_push(&r, &data, &n, &length) == GW_BAD);

    // Random streams: every message stays within the limits.
    for (int round = 0; round < 2000; round++) {
        uint8_t noise[64];
        for (size_t i = 0; i < sizeof noise; i++)
            noise[i] = (uint8_t)(next() & (i % 3 ? 0xff : 0x01));
        gw_reader_init(&r, buffer, 40);
        gw_reader_limit(&r, 1, 40);
        data = noise;
        n = sizeof noise;
        while (gw_reader_push(&r, &data, &n, &length) == GW_MESSAGE)
            CHECK(length >= 1 && length <= 40);
    }
}

static bool open(struct noise_cipher *c, enum gw_side from, size_t sealed_length,
                 enum gw_type *type, size_t *n)
{
    static const uint8_t *at;
    bool ok = gw_record_open(c, from, wire + GW_PREFIX, sealed_length, type, &at, n);
    if (ok)
        CHECK(at == wire + GW_PREFIX + 1);
    return ok;
}

static void test_records(void)
{
    static const struct {
        enum gw_type type;
        enum gw_side from;
        size_t n;
        bool good;
    } cases[] = {
        {GW_REQUEST, GW_HOST, 7, true},
        {GW_REQUEST, GW_HOST, GW_REQUEST_MAX, true},
        {GW_REQUEST, GW_HOST, GW_REQUEST_MAX + 1, false},
        {GW_REQUEST, GW_HOST, 0, false},
        {GW_REQUEST, GW_NODE, 7, false},
        {GW_REPLY, GW_NODE, 4, true},
        {GW_REPLY, GW_NODE, 3, false},
        {GW_REPLY, GW_HOST, 4, false},
        {GW_DATA, GW_HOST, 0, true},
        {GW_DATA, GW_NODE, GW_BODY_MAX, true},
        {GW_DATA, GW_NODE, GW_BODY_MAX + 1, false},
        {GW_END, GW_HOST, 0, true},
        {GW_END, GW_NODE, 1, false},
        {GW_EXIT, GW_NODE, 4, true},
        {GW_EXIT, GW_NODE, 5, false},
        {GW_EXIT, GW_HOST, 4, false},
        {GW_PING, GW_HOST, 0, true},
        {GW_PONG, GW_NODE, 0, true},
        {GW_PONG, GW_NODE, 1, false},
        {(enum gw_type)0, GW_HOST, 0, false},
        {(enum gw_type)8, GW_HOST, 0, false},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        struct noise_cipher a = {.key = {1}}, b = {.key = {1}};
        size_t n = cases[i].n, got;
        for (size_t k = 0; k < n && k < sizeof body; k++)
            body[k] = (uint8_t)next();
        size_t length =
            gw_record_seal(&a, cases[i].from, cases[i].type, body, n, wire, sizeof wire);
        CHECK(length == (cases[i].good ? GW_PREFIX + 1 + n + CRYPTO_TAG : 0));
        CHECK(a.n == (cases[i].good ? 1 : 0));
        if (!cases[i].good) {
            // The same from a peer that does not check: opened, and refused.
            if (n + 1 > GW_FRAME_MAX - CRYPTO_TAG)
                continue;
            wire[GW_PREFIX] = cases[i].type;
            memcpy(wire + GW_PREFIX + 1, body, n);
            CHECK(noise_seal(&a, wire + GW_PREFIX, wire + GW_PREFIX, n + 1));
            enum gw_type type;
            CHECK(!open(&b, cases[i].from, n + 1 + CRYPTO_TAG, &type, &got));
            continue;
        }
        CHECK(wire[0] == (length - 2) >> 8 && wire[1] == (uint8_t)(length - 2));
        enum gw_type type;
        CHECK(open(&b, cases[i].from, length - GW_PREFIX, &type, &got));
        CHECK(type == cases[i].type && got == n && !memcmp(wire + GW_PREFIX + 1, body, n));
    }

    struct noise_cipher a = {.key = {1}}, b = {.key = {1}};
    enum gw_type type;
    size_t got;
    // Too small a buffer.
    CHECK(!gw_record_seal(&a, GW_HOST, GW_DATA, "abc", 3, wire, GW_PREFIX + 3 + CRYPTO_TAG));
    // Every byte flipped, and every shorter length.
    size_t length = gw_record_seal(&a, GW_HOST, GW_DATA, "abc", 3, wire, sizeof wire);
    uint8_t kept[64];
    CHECK(length && length <= sizeof kept);
    memcpy(kept, wire, length);
    for (size_t at = GW_PREFIX; at < length; at++) {
        wire[at] ^= 1;
        CHECK(!open(&b, GW_HOST, length - GW_PREFIX, &type, &got));
        memcpy(wire, kept, length);
    }
    for (size_t cut = 0; cut < length - GW_PREFIX; cut++) {
        CHECK(!open(&b, GW_HOST, cut, &type, &got));
        memcpy(wire, kept, length);
    }
    CHECK(open(&b, GW_HOST, length - GW_PREFIX, &type, &got));
    // Replayed.
    memcpy(wire, kept, length);
    CHECK(!open(&b, GW_HOST, length - GW_PREFIX, &type, &got));

    // The records run out at 2^32 each way.
    a.n = b.n = GW_RECORDS_MAX - 1;
    length = gw_record_seal(&a, GW_HOST, GW_PING, nullptr, 0, wire, sizeof wire);
    CHECK(length && open(&b, GW_HOST, length - GW_PREFIX, &type, &got));
    CHECK(!gw_record_seal(&a, GW_HOST, GW_PING, nullptr, 0, wire, sizeof wire));
    CHECK(!open(&b, GW_HOST, GW_SEALED_MIN, &type, &got));
}

static void test_bodies(void)
{
    static uint8_t out[GW_REQUEST_MAX + 8];
    struct gw_request r;
    static const char *const words[] = {"trust", "", "admin"};
    size_t n = gw_request_build(out, sizeof out, words, 3);
    CHECK(n == 13 && !memcmp(out, "trust\0\0admin", 13));
    CHECK(gw_request_parse(&r, out, n) && r.count == 3);
    CHECK(!strcmp(r.word[0], "trust") && !r.word[1][0] && !strcmp(r.word[2], "admin"));
    CHECK(!gw_request_build(out, 12, words, 3));
    CHECK(!gw_request_build(out, sizeof out, words, 0));
    CHECK(!gw_request_build(out, sizeof out, words + 1, 2)); // an empty operation

    CHECK(!gw_request_parse(&r, out, 0));
    CHECK(!gw_request_parse(&r, (const uint8_t *)"status", 6)); // no NUL
    CHECK(!gw_request_parse(&r, (const uint8_t *)"", 1));

    const char *many[GW_WORDS_MAX + 1];
    for (int i = 0; i <= GW_WORDS_MAX; i++)
        many[i] = "w";
    n = gw_request_build(out, sizeof out, many, GW_WORDS_MAX);
    CHECK(n && gw_request_parse(&r, out, n) && r.count == GW_WORDS_MAX);
    CHECK(!gw_request_build(out, sizeof out, many, GW_WORDS_MAX + 1));
    out[n] = 'w';
    out[n + 1] = 0;
    CHECK(!gw_request_parse(&r, out, n + 2) && !r.count);

    static char long_word[GW_REQUEST_MAX + 1];
    memset(long_word, 'x', GW_REQUEST_MAX - 1);
    const char *one[] = {long_word};
    CHECK(gw_request_build(out, sizeof out, one, 1) == GW_REQUEST_MAX);
    CHECK(gw_request_parse(&r, out, GW_REQUEST_MAX));
    long_word[GW_REQUEST_MAX - 1] = 'x';
    CHECK(!gw_request_build(out, sizeof out, one, 1));

    for (int round = 0; round < 3000; round++) {
        uint8_t random[80];
        size_t length = next() % (sizeof random + 1);
        for (size_t i = 0; i < length; i++)
            random[i] = (uint8_t)(next() % 4);
        if (gw_request_parse(&r, random, length)) {
            CHECK(r.count >= 1 && r.count <= GW_WORDS_MAX);
            const char *last = r.word[r.count - 1];
            CHECK(last + strlen(last) + 1 == (const char *)random + length);
        }
    }

    n = gw_reply_build(out, sizeof out, 0x01020304, "no", 2);
    CHECK(n == 6 && !memcmp(out, "\1\2\3\4no", 6) && gw_status(out) == 0x01020304);
    CHECK(gw_reply_build(out, 4, 7, nullptr, 0) == 4 && gw_status(out) == 7);
    CHECK(!gw_reply_build(out, 3, 7, nullptr, 0));
    CHECK(!gw_reply_build(out, 5, 7, "no", 2));
}

#define K1 "0101010101010101010101010101010101010101010101010101010101010101"
#define K2 "0202020202020202020202020202020202020202020202020202020202020202"
#define KA "ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB"

static void parse(struct gw_trust *t, const char *text)
{
    gw_trust_parse(t, text, strlen(text));
}

static void test_trust_text(void)
{
    struct gw_trust t;
    uint8_t k1[32], k2[32];
    memset(k1, 1, 32);
    memset(k2, 2, 32);

    parse(&t, "key=" K1 " role=admin name=a.host-1\nkey=" K2 " role=terminal name=b\n");
    CHECK(t.count == 2 && !t.skipped);
    const struct gw_trust_entry *e = gw_trust_find(&t, k1);
    CHECK(e && e->roles == GW_ROLE_ADMIN && !strcmp(e->name, "a.host-1"));
    e = gw_trust_find(&t, k2);
    CHECK(e && e->roles == GW_ROLE_TERMINAL);

    static char out[GW_TRUST_TEXT_MAX];
    size_t n;
    CHECK(gw_trust_format(&t, out, sizeof out, &n));
    static const char expected[] =
        "key=" K1 " role=admin name=a.host-1\nkey=" K2 " role=terminal name=b\n";
    CHECK(n == sizeof expected - 1 && !memcmp(out, expected, n));
    for (size_t capacity = 0; capacity < n; capacity++) {
        size_t unused;
        CHECK(!gw_trust_format(&t, out, capacity, &unused));
    }

    // Both roles, upper-case hex, empty lines, no last newline.
    parse(&t, "\n\nkey=" KA " role=admin,terminal name=c");
    CHECK(t.count == 1 && !t.skipped);
    CHECK(t.entry[0].roles == (GW_ROLE_ADMIN | GW_ROLE_TERMINAL) && t.entry[0].key[0] == 0xab);
    CHECK(gw_trust_format(&t, out, sizeof out, &n) && n > 80);
    CHECK(!memcmp(out + 4, "abab", 4) && !memcmp(out + 68, " role=terminal,admin ", 21));

    static const char *const bad[] = {
        "key=" K1 " role=admin name=",
        "key=" K1 " role=admin name=A",
        "key=" K1 " role=admin name=a b",
        "key=" K1 " role=admin name=a ",
        "key=" K1 " role=admin name=a\r",
        "key=" K1 " role=admin name=abcdefghijklmnopqrstuvwxyz0123456",
        "key=" K1 " role= name=a",
        "key=" K1 " role=root name=a",
        "key=" K1 " role=server,server name=a",
        "key=" K1 " role=admin, name=a",
        "key=" K1 " role=admin,admin name=a",
        "key=" K1 "  role=admin name=a",
        "key=" K1 "0 role=admin name=a",
        "key=01 role=admin name=a",
        "role=admin key=" K1 " name=a",
        "key=" K1 " role=admin",
        " key=" K1 " role=admin name=a",
        "# a comment",
    };
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        parse(&t, bad[i]);
        CHECK(!t.count && t.skipped == 1 && t.first_skipped == 1);
    }

    // A bad line costs only itself; a key twice costs both.
    parse(&t, "key=" K2 " role=terminal name=b\njunk\nkey=" K1 " role=admin name=a\n");
    CHECK(t.count == 2 && t.skipped == 1 && t.first_skipped == 2);
    parse(&t, "key=" K1 " role=admin name=a\nkey=" K2 " role=terminal name=b\nkey=" K1
              " role=terminal name=c\n");
    CHECK(t.count == 1 && t.skipped == 2 && t.first_skipped == 1);
    CHECK(!gw_trust_find(&t, k1) && gw_trust_find(&t, k2));
    parse(&t, "");
    CHECK(!t.count && !t.skipped);

    // Thirty-four keys, and the first again at the end. That one counts against
    // the first line, which leaves thirty-three: the last of them is left out.
    static char text[GW_TRUST_TEXT_MAX];
    size_t at = 0;
    struct gw_trust_entry one = {.roles = GW_ROLE_ADMIN, .name = "n"};
    for (int i = 0; i <= GW_TRUST_MAX + 2; i++) {
        struct gw_trust single = {.count = 1};
        single.entry[0] = one;
        single.entry[0].key[0] = (uint8_t)(i == GW_TRUST_MAX + 2 ? 0 : i);
        size_t length;
        CHECK(gw_trust_format(&single, text + at, sizeof text - at, &length));
        at += length;
    }
    gw_trust_parse(&t, text, at);
    CHECK(t.count == GW_TRUST_MAX && t.skipped == 3 && t.first_skipped == 1);
    CHECK(t.entry[0].key[0] == 1);

    static char huge[GW_TRUST_TEXT_MAX + 1];
    memset(huge, '\n', sizeof huge);
    memcpy(huge, expected, sizeof expected - 1);
    gw_trust_parse(&t, huge, sizeof huge - 1);
    CHECK(t.count == 2);
    gw_trust_parse(&t, huge, sizeof huge);
    CHECK(!t.count && t.skipped);

    // Damage: every byte of a good list, and random text.
    for (size_t i = 0; i < sizeof expected - 1; i++) {
        memcpy(text, expected, sizeof expected - 1);
        text[i] = (char)next();
        gw_trust_parse(&t, text, sizeof expected - 1);
        CHECK(t.count <= 3);
    }
    for (size_t cut = 0; cut < sizeof expected - 1; cut++) {
        gw_trust_parse(&t, expected, cut);
        CHECK(t.count <= 2);
    }
}

static void test_trust_changes(void)
{
    struct gw_trust t = {};
    uint8_t k1[32] = {1}, k2[32] = {2}, k[32] = {};
    unsigned lost;
    CHECK(gw_trust_set(&t, k1, GW_ROLE_ADMIN, "a", &lost) == GW_TRUST_OK && !lost);
    CHECK(gw_trust_set(&t, k2, GW_ROLE_TERMINAL, "b", nullptr) == GW_TRUST_OK);

    // The last admin stays.
    CHECK(gw_trust_remove(&t, k1) == GW_TRUST_LAST_ADMIN);
    CHECK(gw_trust_set(&t, k1, GW_ROLE_TERMINAL, "a", &lost) == GW_TRUST_LAST_ADMIN && !lost);
    CHECK(t.count == 2 && gw_trust_find(&t, k1)->roles == GW_ROLE_ADMIN);
    // The name passed back as it is.
    CHECK(gw_trust_set(&t, k1, GW_ROLE_ADMIN, gw_trust_find(&t, k1)->name, &lost) == GW_TRUST_OK);
    CHECK(!strcmp(gw_trust_find(&t, k1)->name, "a"));
    CHECK(gw_trust_set(&t, k1, GW_ROLE_ADMIN, "renamed", &lost) == GW_TRUST_OK && !lost);
    CHECK(!strcmp(gw_trust_find(&t, k1)->name, "renamed"));
    CHECK(gw_trust_set(&t, k1, GW_ROLE_ADMIN | GW_ROLE_TERMINAL, "a", &lost) == GW_TRUST_OK);
    CHECK(!lost);

    CHECK(gw_trust_set(&t, k2, GW_ROLE_ADMIN, "b", &lost) == GW_TRUST_OK && !lost);
    CHECK(gw_trust_set(&t, k1, GW_ROLE_TERMINAL, "a", &lost) == GW_TRUST_OK);
    CHECK(lost == GW_ROLE_ADMIN);
    CHECK(gw_trust_remove(&t, k1) == GW_TRUST_OK && t.count == 1);
    CHECK(gw_trust_remove(&t, k1) == GW_TRUST_UNKNOWN);
    CHECK(gw_trust_remove(&t, k2) == GW_TRUST_LAST_ADMIN);

    CHECK(gw_trust_set(&t, k1, 0, "a", nullptr) == GW_TRUST_BAD);
    CHECK(gw_trust_set(&t, k1, 8, "a", nullptr) == GW_TRUST_BAD);
    CHECK(gw_trust_set(&t, k1, GW_ROLE_ADMIN, "", nullptr) == GW_TRUST_BAD);
    CHECK(gw_trust_set(&t, k1, GW_ROLE_ADMIN, "a name", nullptr) == GW_TRUST_BAD);
    CHECK(t.count == 1);

    for (int i = 0; t.count < GW_TRUST_MAX; i++) {
        k[1] = (uint8_t)i;
        CHECK(gw_trust_set(&t, k, GW_ROLE_TERMINAL, "x", nullptr) == GW_TRUST_OK);
    }
    k[1] = 200;
    CHECK(gw_trust_set(&t, k, GW_ROLE_TERMINAL, "x", nullptr) == GW_TRUST_FULL);
    CHECK(gw_trust_set(&t, k2, GW_ROLE_ADMIN, "still", nullptr) == GW_TRUST_OK);

    // A full list of the longest lines fits the text bound and reads back.
    for (unsigned i = 0; i < t.count; i++) {
        t.entry[i].roles = GW_ROLE_ADMIN | GW_ROLE_TERMINAL;
        memset(t.entry[i].name, 'z', GW_NAME_MAX);
        t.entry[i].name[GW_NAME_MAX] = 0;
    }
    static char out[GW_TRUST_TEXT_MAX];
    size_t n;
    struct gw_trust back;
    CHECK(gw_trust_format(&t, out, sizeof out, &n));
    gw_trust_parse(&back, out, n);
    CHECK(back.count == GW_TRUST_MAX && !back.skipped);
    CHECK(!memcmp(back.entry, t.entry, sizeof back.entry));

    CHECK(gw_role_allows(GW_ROLE_TERMINAL, GW_ROLE_TERMINAL));
    CHECK(!gw_role_allows(GW_ROLE_TERMINAL, GW_ROLE_ADMIN));
    CHECK(gw_role_allows(GW_ROLE_ADMIN, GW_ROLE_TERMINAL));
    CHECK(gw_role_allows(GW_ROLE_ADMIN, GW_ROLE_ADMIN));
    CHECK(!gw_role_allows(0, GW_ROLE_TERMINAL));
    // A server is let do nothing here.
    CHECK(!gw_role_allows(GW_ROLE_SERVER, GW_ROLE_TERMINAL));
    CHECK(!gw_role_allows(GW_ROLE_SERVER, GW_ROLE_ADMIN));
    static struct gw_trust peer;
    static const char line[] = "key=" K1 " role=admin,server name=peer\n";
    gw_trust_parse(&peer, line, sizeof line - 1);
    CHECK(peer.count == 1 && peer.entry[0].roles == (GW_ROLE_ADMIN | GW_ROLE_SERVER));
    char text[256];
    size_t made = 0;
    CHECK(gw_trust_format(&peer, text, sizeof text, &made) && made == sizeof line - 1 &&
          !memcmp(text, line, made));
}

// A whole connection, as M05-1 §3.1 has it, through the framing.
static void test_session(void)
{
    static const uint8_t host[32] = {8}, node[32] = {16}, e1[32] = {24}, e2[32] = {32};
    uint8_t node_public[32], one[NOISE_MESSAGE1], two[NOISE_MESSAGE2];
    crypto_x25519_public(node_public, node);
    struct noise h, n;
    noise_initiator(&h, GW_PROLOGUE, GW_PROLOGUE_LENGTH, host, node_public);
    noise_responder(&n, GW_PROLOGUE, GW_PROLOGUE_LENGTH, node);

    CHECK(noise_write1(&h, e1, nullptr, 0, one));
    gw_put_prefix(wire, sizeof one);
    memcpy(wire + GW_PREFIX, one, sizeof one);
    struct gw_reader r;
    gw_reader_init(&r, buffer, sizeof buffer);
    gw_reader_limit(&r, NOISE_MESSAGE1, NOISE_MESSAGE1);
    const uint8_t *data = wire;
    size_t left = GW_PREFIX + sizeof one, length, got;
    CHECK(gw_reader_push(&r, &data, &left, &length) == GW_MESSAGE);
    CHECK(noise_read1(&n, buffer, length, nullptr, 0, &got) && got == 0);
    CHECK(noise_write2(&n, e2, nullptr, 0, two));
    CHECK(noise_read2(&h, two, sizeof two, nullptr, 0, &got));
    struct noise_transport ht, nt;
    CHECK(noise_split(&h, &ht) && noise_split(&n, &nt));

    static const char *const words[] = {"status"};
    uint8_t request[32];
    size_t m = gw_request_build(request, sizeof request, words, 1);
    size_t sent = gw_record_seal(&ht.send, GW_HOST, GW_REQUEST, request, m, wire, sizeof wire);
    gw_reader_limit(&r, GW_SEALED_MIN, GW_FRAME_MAX);
    data = wire;
    left = sent;
    CHECK(gw_reader_push(&r, &data, &left, &length) == GW_MESSAGE);
    enum gw_type type;
    const uint8_t *at;
    CHECK(gw_record_open(&nt.receive, GW_HOST, buffer, length, &type, &at, &got));
    struct gw_request parsed;
    CHECK(type == GW_REQUEST && gw_request_parse(&parsed, at, got));
    CHECK(parsed.count == 1 && !strcmp(parsed.word[0], "status"));
}

int main(void)
{
    test_reader();
    test_records();
    test_bodies();
    test_trust_text();
    test_trust_changes();
    test_session();
    return TEST_RESULT();
}
