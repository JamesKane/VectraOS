// SPDX-License-Identifier: BSD-2-Clause
// libFuzzer target for lib/gatewire (M05-1 §7): the framing reader over any
// chunking, records opened from any bytes and from any plaintext under a known
// key, request bodies, and the trust list's text. tools/fuzz-gatewire.sh.
#include <gatewire/gatewire.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(c)                                                                                   \
    do {                                                                                           \
        if (!(c))                                                                                  \
            abort();                                                                               \
    } while (0)

static void reader(const uint8_t *data, size_t n)
{
    if (n < 5)
        return;
    static uint8_t buffer[GW_FRAME_MAX];
    size_t capacity = 1 + ((size_t)data[0] << 8 | data[1]) % sizeof buffer;
    size_t min = data[2], max = (size_t)data[3] << 4, step = 1 + data[4];
    data += 5, n -= 5;
    struct gw_reader r;
    gw_reader_init(&r, buffer, capacity);
    gw_reader_limit(&r, min, max);
    bool bad = false;
    while (n) {
        size_t chunk = n < step ? n : step;
        const uint8_t *at = data;
        size_t left = chunk, length = 0;
        while (left) {
            enum gw_read got = gw_reader_push(&r, &at, &left, &length);
            CHECK(!bad || got == GW_BAD);
            if (got == GW_MESSAGE)
                CHECK(length >= min && length <= max && length <= capacity);
            if (got == GW_BAD) {
                bad = true;
                break;
            }
        }
        data += chunk, n -= chunk;
    }
}

static void records(const uint8_t *data, size_t n)
{
    static uint8_t plain[GW_FRAME_MAX], sealed[GW_FRAME_MAX + 64], out[GW_FRAME_MAX + 64];
    if (!n || n > 2048)
        return;
    enum gw_side from = data[0] & 1 ? GW_NODE : GW_HOST;
    data++, n--;
    struct noise_cipher send = {.key = {1}}, receive = send;
    enum gw_type type;
    const uint8_t *body;
    size_t length;
    // Bytes as they came: nothing of them opens.
    memcpy(sealed, data, n);
    CHECK(!gw_record_open(&receive, from, sealed, n, &type, &body, &length));
    CHECK(receive.n == 0);
    // Any plaintext under the right key: only an allowed one is taken.
    memcpy(plain, data, n);
    CHECK(noise_seal(&send, sealed, plain, n));
    memcpy(out, sealed, n + CRYPTO_TAG);
    if (gw_record_open(&receive, from, out, n + CRYPTO_TAG, &type, &body, &length)) {
        CHECK(n && type == plain[0] && length == n - 1);
        CHECK(!length || !memcmp(body, plain + 1, length));
        struct noise_cipher again = {.key = {1}};
        uint8_t message[2 + 2048 + 64];
        size_t m = gw_record_seal(&again, from, type, plain + 1, length, message, sizeof message);
        CHECK(m == GW_PREFIX + n + CRYPTO_TAG && !memcmp(message + GW_PREFIX, sealed, m - 2));
        if (type == GW_REPLY || type == GW_EXIT)
            (void)gw_status(body);
    }
}

static void request(const uint8_t *data, size_t n)
{
    // A copy of exactly n bytes, so that a read past the end is seen.
    uint8_t *body = malloc(n ? n : 1);
    CHECK(body);
    memcpy(body, data, n);
    struct gw_request r;
    if (gw_request_parse(&r, body, n)) {
        CHECK(r.count && r.count <= GW_WORDS_MAX && r.word[0][0]);
        static uint8_t built[GW_REQUEST_MAX];
        size_t m = gw_request_build(built, sizeof built, r.word, r.count);
        CHECK(m == n && !memcmp(built, body, n));
    }
    free(body);
}

static void trust(const uint8_t *data, size_t n)
{
    char *text = malloc(n ? n : 1);
    CHECK(text);
    memcpy(text, data, n);
    static struct gw_trust t, u;
    gw_trust_parse(&t, text, n);
    CHECK(t.count <= GW_TRUST_MAX);
    static char out[GW_TRUST_TEXT_MAX];
    size_t length = 0;
    CHECK(gw_trust_format(&t, out, sizeof out, &length));
    gw_trust_parse(&u, out, length);
    CHECK(u.count == t.count && !u.skipped);
    for (unsigned i = 0; i < t.count; i++) {
        const struct gw_trust_entry *e = gw_trust_find(&u, t.entry[i].key);
        CHECK(e && e->roles == t.entry[i].roles && !strcmp(e->name, t.entry[i].name));
    }
    free(text);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t n)
{
    if (!n)
        return 0;
    static void (*const part[])(const uint8_t *, size_t) = {reader, records, request, trust};
    part[data[0] % 4](data + 1, n - 1);
    return 0;
}
