// SPDX-License-Identifier: BSD-2-Clause
// The handshake Noise_IK_25519_ChaChaPoly_SHA256 (the Noise Protocol Framework,
// revision 34) and the two transport keys it ends in. IK:
//
//     <- s
//     -> e, es, s, ss
//     <- e, ee, se
//
// No I/O and no randomness: the caller passes each ephemeral private key, 32
// fresh random bytes used for one handshake and then wiped.
//
// The calls go in order: an initiator writes 1, reads 2 and splits; a responder
// reads 1, writes 2 and splits. A call out of order returns false and changes
// nothing. Any other failure ends the handshake: it is wiped, and every later
// call returns false. `out` then holds nothing of use.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <crypto/crypto.h>

#define NOISE_KEY CRYPTO_KEY
#define NOISE_HASH CRYPTO_KEY
#define NOISE_MESSAGE_MAX 65535
// The length of each message with an empty payload, which is all a payload adds
// to it.
#define NOISE_MESSAGE1 96
#define NOISE_MESSAGE2 48

enum noise_state : uint8_t {
    NOISE_DEAD, // failed, split or wiped
    NOISE_WRITE1,
    NOISE_READ2,
    NOISE_READ1,
    NOISE_WRITE2,
    NOISE_SPLIT_INITIATOR,
    NOISE_SPLIT_RESPONDER,
};

struct noise {
    enum noise_state state;
    uint64_t n;
    uint8_t h[NOISE_HASH], ck[NOISE_HASH], k[NOISE_KEY];
    uint8_t s[NOISE_KEY], s_public[NOISE_KEY], e[NOISE_KEY];
    uint8_t rs[NOISE_KEY], re[NOISE_KEY];
};

// One direction of an open connection. n is the next nonce.
struct noise_cipher {
    uint8_t key[NOISE_KEY];
    uint64_t n;
};

struct noise_transport {
    struct noise_cipher send, receive;
    uint8_t hash[NOISE_HASH]; // the handshake hash: both ends have the same
};

void noise_initiator(struct noise *hs, const void *prologue, size_t prologue_length,
                     const uint8_t static_key[NOISE_KEY], const uint8_t remote_static[NOISE_KEY]);
void noise_responder(struct noise *hs, const void *prologue, size_t prologue_length,
                     const uint8_t static_key[NOISE_KEY]);

// out gets NOISE_MESSAGE1 + payload_length bytes. Message 1 can be replayed:
// what its payload says must be safe to act on twice.
[[nodiscard]] bool noise_write1(struct noise *hs, const uint8_t ephemeral[NOISE_KEY],
                                const void *payload, size_t payload_length, uint8_t *out);
// A message whose payload would be longer than `capacity` is refused, so a
// capacity of 0 takes NOISE_MESSAGE1 bytes exactly.
[[nodiscard]] bool noise_read1(struct noise *hs, const uint8_t *message, size_t length,
                               uint8_t *payload, size_t capacity, size_t *payload_length);
// out gets NOISE_MESSAGE2 + payload_length bytes.
[[nodiscard]] bool noise_write2(struct noise *hs, const uint8_t ephemeral[NOISE_KEY],
                                const void *payload, size_t payload_length, uint8_t *out);
[[nodiscard]] bool noise_read2(struct noise *hs, const uint8_t *message, size_t length,
                               uint8_t *payload, size_t capacity, size_t *payload_length);

// The initiator's static public key, once a responder has read message 1; null
// otherwise. Message 1 proves the sender holds it or once did: only a first
// record that opens proves it holds it now.
const uint8_t *noise_remote_static(const struct noise *hs);

// The transport keys, after message 2. Wipes hs.
[[nodiscard]] bool noise_split(struct noise *hs, struct noise_transport *t);
// Forgets a handshake that will not be finished.
void noise_wipe(struct noise *hs);

// out gets n + CRYPTO_TAG bytes and may be plain. n is at most
// NOISE_MESSAGE_MAX - CRYPTO_TAG. False when it is more or the nonces are spent.
[[nodiscard]] bool noise_seal(struct noise_cipher *c, uint8_t *out, const void *plain, size_t n);
// out gets length - CRYPTO_TAG bytes and may be sealed. False when the message
// does not open: out is untouched and the nonce is not used up.
[[nodiscard]] bool noise_open(struct noise_cipher *c, uint8_t *out, const uint8_t *sealed,
                              size_t length);
