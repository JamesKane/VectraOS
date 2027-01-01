// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <authik/authik.h>

// A client's start, the longest write but for the server's step.
static_assert(22 + NOISE_KEY + AUTHIK_PROLOGUE_MAX <= AUTHIK_WRITE_MAX);

void authik_wipe(struct authik *a)
{
    noise_wipe(&a->handshake);
    crypto_wipe(a->out, sizeof a->out);
    a->length = 0;
    a->state = AUTHIK_OVER;
}

static bool begins(const uint8_t *data, size_t n, const char *word)
{
    size_t k = strlen(word);
    return n >= k && !memcmp(data, word, k);
}

bool authik_wants_ephemeral(const struct authik *a, const uint8_t *data, size_t n)
{
    if (a->state == AUTHIK_CLIENT_STARTED)
        return n == 5 && begins(data, n, "step ");
    return a->state == AUTHIK_STEPPED && n == 6 && begins(data, n, "accept");
}

static enum authik_result fail(struct authik *a, enum authik_result why)
{
    authik_wipe(a);
    return why;
}

// The next word, up to a space, which must be there.
static bool word(const uint8_t **data, size_t *n, char out[16])
{
    size_t k = 0;
    while (k < *n && (*data)[k] != ' ' && k < 15) {
        out[k] = (char)(*data)[k];
        k++;
    }
    if (!k || k >= *n || (*data)[k] != ' ')
        return false;
    out[k] = '\0';
    *data += k + 1;
    *n -= k + 1;
    return true;
}

// "proto=NAME" or "role=NAME".
static bool allowed(authik_granted_fn *granted, void *ctx, const char *key, const char *value)
{
    char text[24];
    size_t k = strlen(key), v = strlen(value);
    if (k + v >= sizeof text)
        return false;
    memcpy(text, key, k);
    memcpy(text + k, value, v + 1);
    return granted(ctx, text);
}

static enum authik_result start(struct authik *a, const uint8_t *key, authik_granted_fn *granted,
                                void *ctx, const uint8_t *data, size_t n)
{
    char protocol[16], role[16];
    if (!word(&data, &n, protocol) || !word(&data, &n, role) || n > NOISE_KEY + AUTHIK_PROLOGUE_MAX)
        return fail(a, AUTHIK_INVALID);
    // The words are judged first: a caller with none learns nothing else.
    if (!allowed(granted, ctx, "proto=", protocol) || !allowed(granted, ctx, "role=", role))
        return fail(a, AUTHIK_DENIED);
    bool client = !strcmp(role, "client");
    if (strcmp(protocol, AUTHIK_PROTOCOL) != 0 || (!client && strcmp(role, "server") != 0))
        return fail(a, AUTHIK_INVALID);
    if (!key)
        return fail(a, AUTHIK_NO_KEY);
    if (client) {
        if (n < NOISE_KEY)
            return fail(a, AUTHIK_INVALID);
        noise_initiator(&a->handshake, data + NOISE_KEY, n - NOISE_KEY, key, data);
        a->state = AUTHIK_CLIENT_STARTED;
        return AUTHIK_OK;
    }
    if (n > AUTHIK_PROLOGUE_MAX)
        return fail(a, AUTHIK_INVALID);
    noise_responder(&a->handshake, data, n, key);
    a->state = AUTHIK_STARTED;
    return AUTHIK_OK;
}

static enum authik_result step(struct authik *a, const uint8_t *data, size_t n)
{
    size_t payload = 0;
    if (n != NOISE_MESSAGE1 || !noise_read1(&a->handshake, data, n, nullptr, 0, &payload))
        return fail(a, AUTHIK_FAILED);
    const uint8_t *remote = noise_remote_static(&a->handshake);
    if (!remote)
        return fail(a, AUTHIK_FAILED);
    memcpy(a->out, remote, NOISE_KEY);
    a->length = NOISE_KEY;
    a->state = AUTHIK_STEPPED;
    return AUTHIK_OK;
}

static enum authik_result accept(struct authik *a, const uint8_t *ephemeral)
{
    struct noise_transport keys;
    uint8_t message2[NOISE_MESSAGE2];
    if (!ephemeral || !noise_write2(&a->handshake, ephemeral, nullptr, 0, message2) ||
        !noise_split(&a->handshake, &keys))
        return fail(a, AUTHIK_FAILED);
    memcpy(a->out, message2, NOISE_MESSAGE2);
    memcpy(a->out + NOISE_MESSAGE2, keys.send.key, NOISE_KEY);
    memcpy(a->out + NOISE_MESSAGE2 + NOISE_KEY, keys.receive.key, NOISE_KEY);
    memcpy(a->out + NOISE_MESSAGE2 + 2 * NOISE_KEY, keys.hash, NOISE_HASH);
    crypto_wipe(&keys, sizeof keys);
    a->length = AUTHIK_ACCEPT;
    a->state = AUTHIK_OVER;
    noise_wipe(&a->handshake);
    return AUTHIK_OK;
}

// The initiator's message 1.
static enum authik_result first(struct authik *a, const uint8_t *ephemeral)
{
    if (!ephemeral || !noise_write1(&a->handshake, ephemeral, nullptr, 0, a->out))
        return fail(a, AUTHIK_FAILED);
    a->length = NOISE_MESSAGE1;
    a->state = AUTHIK_CLIENT_SENT;
    return AUTHIK_OK;
}

// The responder's message 2, which proves it holds the key that was named.
static enum authik_result answered(struct authik *a, const uint8_t *data, size_t n)
{
    struct noise_transport keys;
    size_t payload = 0;
    if (n != NOISE_MESSAGE2 || !noise_read2(&a->handshake, data, n, nullptr, 0, &payload) ||
        !noise_split(&a->handshake, &keys))
        return fail(a, AUTHIK_FAILED);
    memcpy(a->out, keys.send.key, NOISE_KEY);
    memcpy(a->out + NOISE_KEY, keys.receive.key, NOISE_KEY);
    memcpy(a->out + 2 * NOISE_KEY, keys.hash, NOISE_HASH);
    crypto_wipe(&keys, sizeof keys);
    a->length = AUTHIK_KEYS;
    a->state = AUTHIK_OVER;
    noise_wipe(&a->handshake);
    return AUTHIK_OK;
}

enum authik_result authik_write(struct authik *a, const uint8_t key[NOISE_KEY],
                                authik_granted_fn *granted, void *ctx,
                                const uint8_t ephemeral[NOISE_KEY], const uint8_t *data, size_t n)
{
    if (a->state == AUTHIK_NEW && begins(data, n, "start "))
        return start(a, key, granted, ctx, data + 6, n - 6);
    if (a->state == AUTHIK_STARTED && begins(data, n, "step "))
        return step(a, data + 5, n - 5);
    if (authik_wants_ephemeral(a, data, n))
        return a->state == AUTHIK_STEPPED ? accept(a, ephemeral) : first(a, ephemeral);
    if (a->state == AUTHIK_CLIENT_SENT && begins(data, n, "step "))
        return answered(a, data + 5, n - 5);
    return fail(a, AUTHIK_INVALID);
}

size_t authik_build_start(uint8_t out[AUTHIK_WRITE_MAX], const char *role, const void *prologue,
                          size_t length)
{
    static const char head[] = "start " AUTHIK_PROTOCOL " ";
    size_t h = sizeof head - 1, r = strlen(role);
    if (r > 15 || length > AUTHIK_PROLOGUE_MAX)
        return 0;
    memcpy(out, head, h);
    memcpy(out + h, role, r);
    out[h + r] = ' ';
    memcpy(out + h + r + 1, prologue, length);
    return h + r + 1 + length;
}

size_t authik_build_step(uint8_t out[AUTHIK_WRITE_MAX], const uint8_t message1[NOISE_MESSAGE1])
{
    memcpy(out, "step ", 5);
    memcpy(out + 5, message1, NOISE_MESSAGE1);
    return 5 + NOISE_MESSAGE1;
}

size_t authik_build_accept(uint8_t out[AUTHIK_WRITE_MAX])
{
    memcpy(out, "accept", 6);
    return 6;
}

void authik_take_accept(const uint8_t got[AUTHIK_ACCEPT], uint8_t message2[NOISE_MESSAGE2],
                        struct noise_transport *keys)
{
    memcpy(message2, got, NOISE_MESSAGE2);
    *keys = (struct noise_transport){};
    memcpy(keys->send.key, got + NOISE_MESSAGE2, NOISE_KEY);
    memcpy(keys->receive.key, got + NOISE_MESSAGE2 + NOISE_KEY, NOISE_KEY);
    memcpy(keys->hash, got + NOISE_MESSAGE2 + 2 * NOISE_KEY, NOISE_HASH);
}

size_t authik_build_dial(uint8_t out[AUTHIK_WRITE_MAX], const uint8_t peer[NOISE_KEY],
                         const void *prologue, size_t length)
{
    static const char head[] = "start " AUTHIK_PROTOCOL " client ";
    size_t h = sizeof head - 1;
    if (length > AUTHIK_PROLOGUE_MAX)
        return 0;
    memcpy(out, head, h);
    memcpy(out + h, peer, NOISE_KEY);
    memcpy(out + h + NOISE_KEY, prologue, length);
    return h + NOISE_KEY + length;
}

size_t authik_build_first(uint8_t out[AUTHIK_WRITE_MAX])
{
    memcpy(out, "step ", 5);
    return 5;
}

size_t authik_build_answer(uint8_t out[AUTHIK_WRITE_MAX], const uint8_t message2[NOISE_MESSAGE2])
{
    memcpy(out, "step ", 5);
    memcpy(out + 5, message2, NOISE_MESSAGE2);
    return 5 + NOISE_MESSAGE2;
}

void authik_take_keys(const uint8_t got[AUTHIK_KEYS], struct noise_transport *keys)
{
    *keys = (struct noise_transport){};
    memcpy(keys->send.key, got, NOISE_KEY);
    memcpy(keys->receive.key, got + NOISE_KEY, NOISE_KEY);
    memcpy(keys->hash, got + 2 * NOISE_KEY, NOISE_HASH);
}
