// SPDX-License-Identifier: BSD-2-Clause
// A host's handshake answered through factotum's calls.
#include <rt/test.h>
#include <string.h>
#include <authik/authik.h>

#define PROLOGUE "vectra gate 1"

static const uint8_t node_key[32] = {8}, host_key[32] = {16}, e1[32] = {24}, e2[32] = {32};

// The words of a grant, as one string of them each with its NUL; ctx null: none.
static bool granted(void *ctx, const char *word)
{
    for (const char *at = ctx; at && *at; at += strlen(at) + 1) {
        if (!strcmp(at, word))
            return true;
    }
    return false;
}

static char both[] = "proto=noise-ik\0role=server\0";
static char client_only[] = "proto=noise-ik\0role=client\0";

static enum authik_result send(struct authik *a, const uint8_t *key, char *words,
                               const uint8_t *data, size_t n)
{
    return authik_write(a, key, granted, words, e2, data, n);
}

static void message1(struct noise *host, uint8_t m1[NOISE_MESSAGE1])
{
    uint8_t node_public[32];
    crypto_x25519_public(node_public, node_key);
    noise_initiator(host, PROLOGUE, sizeof PROLOGUE - 1, host_key, node_public);
    CHECK(noise_write1(host, e1, nullptr, 0, m1));
}

static void test_whole(void)
{
    struct noise host;
    uint8_t m1[NOISE_MESSAGE1], call[AUTHIK_WRITE_MAX], m2[NOISE_MESSAGE2], public[32];
    struct authik a = {};
    message1(&host, m1);
    size_t n = authik_build_start(call, "server", PROLOGUE, sizeof PROLOGUE - 1);
    CHECK(n && send(&a, node_key, both, call, n) == AUTHIK_OK && !a.length);
    n = authik_build_step(call, m1);
    CHECK(send(&a, node_key, both, call, n) == AUTHIK_OK && a.length == 32);
    crypto_x25519_public(public, host_key);
    CHECK(!memcmp(a.out, public, 32));
    n = authik_build_accept(call);
    CHECK(authik_wants_ephemeral(&a, call, n));
    CHECK(send(&a, node_key, both, call, n) == AUTHIK_OK && a.length == AUTHIK_ACCEPT);

    struct noise_transport mine, theirs;
    authik_take_accept(a.out, m2, &theirs);
    size_t payload = 0;
    CHECK(noise_read2(&host, m2, sizeof m2, nullptr, 0, &payload) && noise_split(&host, &mine));
    CHECK(!memcmp(mine.send.key, theirs.receive.key, 32));
    CHECK(!memcmp(mine.receive.key, theirs.send.key, 32));
    CHECK(!memcmp(mine.hash, theirs.hash, 32));
    // Once: nothing more is answered.
    CHECK(send(&a, node_key, both, call, n) == AUTHIK_INVALID && !a.length);
}

// The initiator's side, against a responder made here.
static void test_client(void)
{
    struct noise node;
    uint8_t node_public[32], host_public[32], call[AUTHIK_WRITE_MAX], m2[NOISE_MESSAGE2];
    crypto_x25519_public(node_public, node_key);
    crypto_x25519_public(host_public, host_key);
    struct authik a = {};
    // A grant for the other role does not allow this one.
    size_t n = authik_build_dial(call, node_public, PROLOGUE, sizeof PROLOGUE - 1);
    CHECK(send(&a, host_key, both, call, n) == AUTHIK_DENIED);
    a = (struct authik){};
    CHECK(send(&a, host_key, client_only, call, n) == AUTHIK_OK && !a.length);
    n = authik_build_first(call);
    CHECK(authik_wants_ephemeral(&a, call, n));
    CHECK(send(&a, host_key, client_only, call, n) == AUTHIK_OK && a.length == NOISE_MESSAGE1);
    noise_responder(&node, PROLOGUE, sizeof PROLOGUE - 1, node_key);
    size_t payload = 0;
    CHECK(noise_read1(&node, a.out, a.length, nullptr, 0, &payload));
    CHECK(!memcmp(noise_remote_static(&node), host_public, 32));
    struct noise_transport theirs, mine;
    CHECK(noise_write2(&node, e1, nullptr, 0, m2) && noise_split(&node, &theirs));
    struct authik spoiled = a;
    n = authik_build_answer(call, m2);
    CHECK(send(&a, host_key, client_only, call, n) == AUTHIK_OK && a.length == AUTHIK_KEYS);
    authik_take_keys(a.out, &mine);
    CHECK(!memcmp(mine.send.key, theirs.receive.key, 32));
    CHECK(!memcmp(mine.receive.key, theirs.send.key, 32));
    // A peer without the named key is not believed.
    call[10] ^= 1;
    CHECK(send(&spoiled, host_key, client_only, call, n) == AUTHIK_FAILED && !spoiled.length);
}

static void test_refusals(void)
{
    struct noise host;
    uint8_t m1[NOISE_MESSAGE1], call[AUTHIK_WRITE_MAX], start[AUTHIK_WRITE_MAX];
    message1(&host, m1);
    size_t s = authik_build_start(start, "server", PROLOGUE, sizeof PROLOGUE - 1);
    struct authik a = {};
    // No grant, no keys; a grant for the other role does not allow this one.
    CHECK(send(&a, node_key, nullptr, start, s) == AUTHIK_DENIED);
    CHECK(send(&a, node_key, both, start, s) == AUTHIK_INVALID);
    a = (struct authik){};
    CHECK(send(&a, node_key, client_only, start, s) == AUTHIK_DENIED);
    a = (struct authik){};
    CHECK(send(&a, nullptr, both, start, s) == AUTHIK_NO_KEY);
    // step before start, accept before step.
    a = (struct authik){};
    size_t n = authik_build_step(call, m1);
    CHECK(send(&a, node_key, both, call, n) == AUTHIK_INVALID);
    a = (struct authik){};
    CHECK(send(&a, node_key, both, start, s) == AUTHIK_OK);
    n = authik_build_accept(call);
    CHECK(send(&a, node_key, both, call, n) == AUTHIK_INVALID);
    // A message 1 with a byte wrong.
    a = (struct authik){};
    CHECK(send(&a, node_key, both, start, s) == AUTHIK_OK);
    m1[50] ^= 1;
    n = authik_build_step(call, m1);
    CHECK(send(&a, node_key, both, call, n) == AUTHIK_FAILED && !a.length);
    CHECK(!authik_build_start(call, "server", m1, sizeof m1));
}

int main(void)
{
    test_whole();
    test_client();
    test_refusals();
    return TEST_RESULT();
}
