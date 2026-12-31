// SPDX-License-Identifier: BSD-2-Clause
// Noise IK: the symmetric state of the specification §5 and the two messages.
#include <noise/noise.h>
#include <rt/string.h>

static const char name[] = "Noise_IK_25519_ChaChaPoly_SHA256";
static_assert(sizeof name - 1 == NOISE_HASH); // so h starts as the name itself

static void mix_hash(uint8_t h[NOISE_HASH], const void *data, size_t n)
{
    struct sha256 s;
    sha256_init(&s);
    sha256_update(&s, h, NOISE_HASH);
    sha256_update(&s, data, n);
    sha256_final(&s, h);
    crypto_wipe(&s, sizeof s);
}

// The specification's HKDF with two outputs is RFC 5869's with the chaining key
// as salt and no info.
static void two_keys(const uint8_t ck[NOISE_HASH], const void *ikm, size_t n,
                     uint8_t out[2 * NOISE_KEY])
{
    uint8_t prk[NOISE_HASH];
    crypto_hkdf_extract(prk, ck, NOISE_HASH, ikm, n);
    bool ok = crypto_hkdf_expand(out, 2 * NOISE_KEY, prk, nullptr, 0);
    (void)ok; // 64 bytes is well within HKDF's bound
    crypto_wipe(prk, sizeof prk);
}

static void mix_key(struct noise *hs, const uint8_t ikm[NOISE_KEY])
{
    uint8_t out[2 * NOISE_KEY];
    two_keys(hs->ck, ikm, NOISE_KEY, out);
    memcpy(hs->ck, out, NOISE_HASH);
    memcpy(hs->k, out + NOISE_KEY, NOISE_KEY);
    hs->n = 0;
    crypto_wipe(out, sizeof out);
}

// DH and mix_key. False when the shared secret is all zero.
static bool mix_dh(struct noise *hs, const uint8_t private_key[NOISE_KEY],
                   const uint8_t public_key[NOISE_KEY])
{
    uint8_t shared[NOISE_KEY];
    bool ok = crypto_x25519(shared, private_key, public_key);
    if (ok)
        mix_key(hs, shared);
    crypto_wipe(shared, sizeof shared);
    return ok;
}

// ChaChaPoly's nonce: four zero bytes, then n, little end first.
static void nonce_of(uint8_t nonce[CRYPTO_NONCE], uint64_t n)
{
    memset(nonce, 0, 4);
    for (int i = 0; i < 8; i++)
        nonce[4 + i] = (uint8_t)(n >> 8 * i);
}

// Returns the bytes written. In IK every static key and payload comes after a
// key, so there is no unkeyed case.
static size_t encrypt_and_hash(struct noise *hs, uint8_t *out, const void *plain, size_t n)
{
    uint8_t nonce[CRYPTO_NONCE];
    nonce_of(nonce, hs->n++);
    crypto_aead_seal(out, hs->k, nonce, hs->h, NOISE_HASH, plain, n);
    mix_hash(hs->h, out, n + CRYPTO_TAG);
    return n + CRYPTO_TAG;
}

// length is at least CRYPTO_TAG.
static bool decrypt_and_hash(struct noise *hs, uint8_t *out, const uint8_t *sealed, size_t length)
{
    uint8_t nonce[CRYPTO_NONCE];
    nonce_of(nonce, hs->n++);
    // h takes in the ciphertext, which `out` may then overwrite.
    uint8_t after[NOISE_HASH];
    memcpy(after, hs->h, NOISE_HASH);
    mix_hash(after, sealed, length);
    if (!crypto_aead_open(out, hs->k, nonce, hs->h, NOISE_HASH, sealed, length))
        return false;
    memcpy(hs->h, after, NOISE_HASH);
    return true;
}

static void start(struct noise *hs, enum noise_state state, const void *prologue,
                  size_t prologue_length, const uint8_t static_key[NOISE_KEY])
{
    *hs = (struct noise){.state = state};
    memcpy(hs->h, name, NOISE_HASH);
    memcpy(hs->ck, name, NOISE_HASH);
    mix_hash(hs->h, prologue, prologue_length);
    memcpy(hs->s, static_key, NOISE_KEY);
    crypto_x25519_public(hs->s_public, static_key);
}

void noise_initiator(struct noise *hs, const void *prologue, size_t prologue_length,
                     const uint8_t static_key[NOISE_KEY], const uint8_t remote_static[NOISE_KEY])
{
    start(hs, NOISE_WRITE1, prologue, prologue_length, static_key);
    memcpy(hs->rs, remote_static, NOISE_KEY);
    mix_hash(hs->h, hs->rs, NOISE_KEY);
}

void noise_responder(struct noise *hs, const void *prologue, size_t prologue_length,
                     const uint8_t static_key[NOISE_KEY])
{
    start(hs, NOISE_READ1, prologue, prologue_length, static_key);
    mix_hash(hs->h, hs->s_public, NOISE_KEY);
}

void noise_wipe(struct noise *hs)
{
    crypto_wipe(hs, sizeof *hs);
    hs->state = NOISE_DEAD;
}

static bool fail(struct noise *hs)
{
    noise_wipe(hs);
    return false;
}

// e: the ephemeral public key goes out and into the hash.
static void write_ephemeral(struct noise *hs, const uint8_t ephemeral[NOISE_KEY], uint8_t *out)
{
    memcpy(hs->e, ephemeral, NOISE_KEY);
    crypto_x25519_public(out, hs->e);
    mix_hash(hs->h, out, NOISE_KEY);
}

bool noise_write1(struct noise *hs, const uint8_t ephemeral[NOISE_KEY], const void *payload,
                  size_t payload_length, uint8_t *out)
{
    if (hs->state != NOISE_WRITE1)
        return false;
    if (payload_length > NOISE_MESSAGE_MAX - NOISE_MESSAGE1)
        return fail(hs);
    write_ephemeral(hs, ephemeral, out);
    out += NOISE_KEY;
    if (!mix_dh(hs, hs->e, hs->rs)) // es
        return fail(hs);
    out += encrypt_and_hash(hs, out, hs->s_public, NOISE_KEY); // s
    if (!mix_dh(hs, hs->s, hs->rs))                            // ss
        return fail(hs);
    encrypt_and_hash(hs, out, payload, payload_length);
    hs->state = NOISE_READ2;
    return true;
}

bool noise_read1(struct noise *hs, const uint8_t *message, size_t length, uint8_t *payload,
                 size_t capacity, size_t *payload_length)
{
    if (hs->state != NOISE_READ1)
        return false;
    if (length < NOISE_MESSAGE1 || length > NOISE_MESSAGE_MAX ||
        length - NOISE_MESSAGE1 > capacity)
        return fail(hs);
    memcpy(hs->re, message, NOISE_KEY);
    mix_hash(hs->h, hs->re, NOISE_KEY);
    message += NOISE_KEY;
    if (!mix_dh(hs, hs->s, hs->re)) // es
        return fail(hs);
    if (!decrypt_and_hash(hs, hs->rs, message, NOISE_KEY + CRYPTO_TAG)) // s
        return fail(hs);
    message += NOISE_KEY + CRYPTO_TAG;
    if (!mix_dh(hs, hs->s, hs->rs)) // ss
        return fail(hs);
    size_t rest = length - (NOISE_MESSAGE1 - CRYPTO_TAG);
    if (!decrypt_and_hash(hs, payload, message, rest))
        return fail(hs);
    *payload_length = rest - CRYPTO_TAG;
    hs->state = NOISE_WRITE2;
    return true;
}

bool noise_write2(struct noise *hs, const uint8_t ephemeral[NOISE_KEY], const void *payload,
                  size_t payload_length, uint8_t *out)
{
    if (hs->state != NOISE_WRITE2)
        return false;
    if (payload_length > NOISE_MESSAGE_MAX - NOISE_MESSAGE2)
        return fail(hs);
    write_ephemeral(hs, ephemeral, out);
    out += NOISE_KEY;
    if (!mix_dh(hs, hs->e, hs->re)) // ee
        return fail(hs);
    if (!mix_dh(hs, hs->e, hs->rs)) // se
        return fail(hs);
    encrypt_and_hash(hs, out, payload, payload_length);
    hs->state = NOISE_SPLIT_RESPONDER;
    return true;
}

bool noise_read2(struct noise *hs, const uint8_t *message, size_t length, uint8_t *payload,
                 size_t capacity, size_t *payload_length)
{
    if (hs->state != NOISE_READ2)
        return false;
    if (length < NOISE_MESSAGE2 || length > NOISE_MESSAGE_MAX ||
        length - NOISE_MESSAGE2 > capacity)
        return fail(hs);
    memcpy(hs->re, message, NOISE_KEY);
    mix_hash(hs->h, hs->re, NOISE_KEY);
    message += NOISE_KEY;
    if (!mix_dh(hs, hs->e, hs->re)) // ee
        return fail(hs);
    if (!mix_dh(hs, hs->s, hs->re)) // se
        return fail(hs);
    size_t rest = length - NOISE_KEY;
    if (!decrypt_and_hash(hs, payload, message, rest))
        return fail(hs);
    *payload_length = rest - CRYPTO_TAG;
    hs->state = NOISE_SPLIT_INITIATOR;
    return true;
}

const uint8_t *noise_remote_static(const struct noise *hs)
{
    bool known = hs->state == NOISE_WRITE2 || hs->state == NOISE_SPLIT_RESPONDER;
    return known ? hs->rs : nullptr;
}

bool noise_split(struct noise *hs, struct noise_transport *t)
{
    bool initiator = hs->state == NOISE_SPLIT_INITIATOR;
    if (!initiator && hs->state != NOISE_SPLIT_RESPONDER)
        return false;
    // The first key seals what the initiator sends.
    uint8_t out[2 * NOISE_KEY];
    two_keys(hs->ck, nullptr, 0, out);
    *t = (struct noise_transport){};
    memcpy(t->send.key, out + (initiator ? 0 : NOISE_KEY), NOISE_KEY);
    memcpy(t->receive.key, out + (initiator ? NOISE_KEY : 0), NOISE_KEY);
    memcpy(t->hash, hs->h, NOISE_HASH);
    crypto_wipe(out, sizeof out);
    noise_wipe(hs);
    return true;
}

bool noise_seal(struct noise_cipher *c, uint8_t *out, const void *plain, size_t n)
{
    // The last nonce is reserved (§5.1).
    if (n > NOISE_MESSAGE_MAX - CRYPTO_TAG || c->n == UINT64_MAX)
        return false;
    uint8_t nonce[CRYPTO_NONCE];
    nonce_of(nonce, c->n++);
    crypto_aead_seal(out, c->key, nonce, nullptr, 0, plain, n);
    return true;
}

bool noise_open(struct noise_cipher *c, uint8_t *out, const uint8_t *sealed, size_t length)
{
    if (length > NOISE_MESSAGE_MAX || c->n == UINT64_MAX)
        return false;
    uint8_t nonce[CRYPTO_NONCE];
    nonce_of(nonce, c->n);
    if (!crypto_aead_open(out, c->key, nonce, nullptr, 0, sealed, length))
        return false;
    c->n++;
    return true;
}
