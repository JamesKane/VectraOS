// SPDX-License-Identifier: BSD-2-Clause
// libFuzzer target for lib/noise (M05-1 §7): the input as a handshake or
// transport message, and as damage done to a good one, which must then be
// refused. tools/fuzz-gatewire.sh.
#include <noise/noise.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(c)                                                                                   \
    do {                                                                                           \
        if (!(c))                                                                                  \
            abort();                                                                               \
    } while (0)

static const uint8_t host[NOISE_KEY] = {1}, node[NOISE_KEY] = {2}, e1[NOISE_KEY] = {3},
                     e2[NOISE_KEY] = {4};
static uint8_t node_public[NOISE_KEY], message1[NOISE_MESSAGE1], message2[NOISE_MESSAGE2];
static struct noise waiting; // an initiator that has written message 1
static struct noise_transport keys;

static void setup(void)
{
    crypto_x25519_public(node_public, node);
    struct noise h, r;
    uint8_t none[1];
    size_t got;
    noise_initiator(&h, "p", 1, host, node_public);
    noise_responder(&r, "p", 1, node);
    CHECK(noise_write1(&h, e1, nullptr, 0, message1));
    waiting = h;
    CHECK(noise_read1(&r, message1, sizeof message1, none, 0, &got));
    CHECK(noise_write2(&r, e2, nullptr, 0, message2));
    CHECK(noise_split(&r, &keys));
}

// XORs the input into a copy. True if that changed anything.
static bool damage(uint8_t *out, const uint8_t *good, size_t size, const uint8_t *data, size_t n)
{
    bool changed = false;
    for (size_t i = 0; i < size; i++) {
        uint8_t x = i < n ? data[i] : 0;
        out[i] = good[i] ^ x;
        changed = changed || x;
    }
    return changed;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t n)
{
    static bool ready;
    if (!ready) {
        setup();
        ready = true;
    }
    if (!n || n > 1024)
        return 0;
    unsigned part = data[0] % 5;
    data++, n--;
    uint8_t *in = malloc(n ? n : 1), payload[1024], damaged[NOISE_MESSAGE1];
    CHECK(in);
    memcpy(in, data, n);
    size_t got = 0;
    struct noise hs;
    if (part == 0) {
        noise_responder(&hs, "p", 1, node);
        // Nobody without the host's key made one that opens.
        bool same = n == sizeof message1 && !memcmp(in, message1, n);
        CHECK(noise_read1(&hs, in, n, payload, sizeof payload, &got) == same);
        CHECK(same || (hs.state == NOISE_DEAD && !noise_remote_static(&hs)));
    } else if (part == 1) {
        noise_responder(&hs, "p", 1, node);
        bool changed = damage(damaged, message1, sizeof message1, in, n);
        CHECK(noise_read1(&hs, damaged, sizeof message1, payload, 0, &got) == !changed);
    } else if (part == 2) {
        hs = waiting;
        bool same = n == sizeof message2 && !memcmp(in, message2, n);
        CHECK(noise_read2(&hs, in, n, payload, sizeof payload, &got) == same);
    } else if (part == 3) {
        hs = waiting;
        bool changed = damage(damaged, message2, sizeof message2, in, n);
        CHECK(noise_read2(&hs, damaged, sizeof message2, payload, 0, &got) == !changed);
    } else {
        struct noise_cipher c = keys.receive;
        CHECK(!noise_open(&c, payload, in, n) && c.n == keys.receive.n);
    }
    free(in);
    return 0;
}
