// SPDX-License-Identifier: BSD-2-Clause
// The auth session of factotum for noise-ik (M05-1 §3.3). On the tree it is one
// open of /auth: each call is one write, and what a call gives is read from the
// same open.
//
// As responder, ROLE "server":
//   write "start PROTO server " then the prologue's bytes
//   write "step " then message 1          read: the host's public key
//   write "accept"                        read: message 2, the send key, the
//                                         receive key, the handshake hash
// As initiator, ROLE "client":
//   write "start PROTO client " then the peer's public key and the prologue
//   write "step "                         read: message 1
//   write "step " then message 2          read: the send key, the receive key,
//                                         the handshake hash
//
// The order is as shown, once each. A call out of order, or one that
// fails, ends the session: it is wiped, and every later call fails. No I/O and
// no randomness: accept is given a fresh ephemeral private key.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <noise/noise.h>

#define AUTHIK_PROTOCOL "noise-ik"
#define AUTHIK_ACCEPT (NOISE_MESSAGE2 + 2 * NOISE_KEY + NOISE_HASH)
#define AUTHIK_PROLOGUE_MAX 64
#define AUTHIK_KEYS (2 * NOISE_KEY + NOISE_HASH) // of a client's last step
#define AUTHIK_WRITE_MAX (32 + NOISE_MESSAGE1)

enum authik_state : uint8_t {
    AUTHIK_NEW,
    AUTHIK_STARTED,
    AUTHIK_STEPPED,
    AUTHIK_OVER, // accepted or failed
    AUTHIK_CLIENT_STARTED,
    AUTHIK_CLIENT_SENT, // message 1 is out
};

enum authik_result : uint8_t {
    AUTHIK_OK,
    AUTHIK_DENIED,  // no grant word allows this protocol and role
    AUTHIK_INVALID, // not a call, or not now
    AUTHIK_NO_KEY,  // there is no node key
    AUTHIK_FAILED,  // the handshake does not open
};

struct authik {
    enum authik_state state;
    struct noise handshake;
    // What the last call gave.
    uint8_t out[AUTHIK_ACCEPT];
    uint32_t length;
};

// Whether the session's caller was granted this word.
typedef bool authik_granted_fn(void *ctx, const char *word);

// One write. key is the node's, or null if there is none; ephemeral is 32 fresh
// random bytes, needed by one call alone (authik_wants_ephemeral).
enum authik_result authik_write(struct authik *a, const uint8_t key[NOISE_KEY],
                                authik_granted_fn *granted, void *ctx,
                                const uint8_t ephemeral[NOISE_KEY], const uint8_t *data, size_t n);
bool authik_wants_ephemeral(const struct authik *a, const uint8_t *data, size_t n);
void authik_wipe(struct authik *a);

// The client's side of the writes. Each returns the bytes put in out, which has
// AUTHIK_WRITE_MAX; 0: the argument is too long.
size_t authik_build_start(uint8_t out[AUTHIK_WRITE_MAX], const char *role, const void *prologue,
                          size_t length);
size_t authik_build_step(uint8_t out[AUTHIK_WRITE_MAX], const uint8_t message1[NOISE_MESSAGE1]);
size_t authik_build_accept(uint8_t out[AUTHIK_WRITE_MAX]);
// The initiator's writes; as above. step with no message asks for message 1.
size_t authik_build_dial(uint8_t out[AUTHIK_WRITE_MAX], const uint8_t peer[NOISE_KEY],
                         const void *prologue, size_t length);
size_t authik_build_first(uint8_t out[AUTHIK_WRITE_MAX]);
size_t authik_build_answer(uint8_t out[AUTHIK_WRITE_MAX], const uint8_t message2[NOISE_MESSAGE2]);
// What the last step gave, as transport keys with fresh counters.
void authik_take_keys(const uint8_t got[AUTHIK_KEYS], struct noise_transport *keys);
// What accept gave, as message 2 and the transport keys with fresh counters.
void authik_take_accept(const uint8_t got[AUTHIK_ACCEPT], uint8_t message2[NOISE_MESSAGE2],
                        struct noise_transport *keys);
