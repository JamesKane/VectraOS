// SPDX-License-Identifier: BSD-2-Clause
// The remote loop's wire (M05-1 §3). Over TCP, every message is a 2-byte
// big-endian length and that many bytes: the two handshake messages of
// lib/noise, then records. A record is one type byte and a body, sealed.
// Numbers in bodies are big-endian. No I/O.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <noise/noise.h>

#define GW_PORT 17019
#define GW_PROLOGUE "vectra gate 1"
#define GW_PROLOGUE_LENGTH (sizeof GW_PROLOGUE - 1)

#define GW_PREFIX 2                                 // the length before each message
#define GW_FRAME_MAX 65535                          // of a message, without it
#define GW_SEALED_MIN (1 + CRYPTO_TAG)              // a record: at least a type
#define GW_BODY_MAX (GW_FRAME_MAX - 1 - CRYPTO_TAG) // of one record
#define GW_RECORDS_MAX (UINT64_C(1) << 32)          // each way, then close (§1.1 S2)

#define GW_REQUEST_MAX 4096 // the body of a request
#define GW_WORDS_MAX 32     // the operation and its arguments together

// Framing. Takes a byte stream apart into messages in a buffer the caller owns.
struct gw_reader {
    uint8_t *buffer;
    size_t capacity, min, max;
    size_t have, length; // of the message
    uint8_t prefix[GW_PREFIX];
    uint8_t prefix_have;
    bool bad;
};

enum gw_read {
    GW_MORE,    // all of the input is used
    GW_MESSAGE, // one is whole, in the buffer
    GW_BAD,     // a length out of bounds: the connection is over
};

// Nothing is accepted until gw_reader_limit says what may come.
void gw_reader_init(struct gw_reader *r, uint8_t *buffer, size_t capacity);
// The lengths the next messages may have: 96 and 96 for message 1, then
// GW_SEALED_MIN and GW_FRAME_MAX for records. max is cut to the capacity. Call
// it between messages only.
void gw_reader_limit(struct gw_reader *r, size_t min, size_t max);
// Takes from *data, moving it on, up to the end of one message. A message stays
// in the buffer until the next call. A length is checked before any byte of its
// message is taken; after GW_BAD every call returns GW_BAD.
enum gw_read gw_reader_push(struct gw_reader *r, const uint8_t **data, size_t *n, size_t *length);
// Writes the prefix for a message of this length, at most GW_FRAME_MAX.
void gw_put_prefix(uint8_t prefix[GW_PREFIX], size_t length);

// Records.
enum gw_type : uint8_t {
    GW_REQUEST = 1, // host, first and once
    GW_REPLY,       // node, once
    GW_DATA,
    GW_END,  // empty: the data is whole
    GW_EXIT, // node: a program's status
    GW_PING, // empty
    GW_PONG, // empty
};

enum gw_side : uint8_t { GW_HOST, GW_NODE };

// Writes a whole message, prefix and sealed record, to out, and returns its
// length: GW_PREFIX + 1 + n + CRYPTO_TAG. 0, and nothing sealed, when the type
// or body is not allowed from `from`, out is too small, or the records are spent.
// body may already be at out + GW_PREFIX + 1, and may not overlap out otherwise.
size_t gw_record_seal(struct noise_cipher *c, enum gw_side from, enum gw_type type,
                      const void *body, size_t n, uint8_t *out, size_t capacity);
// Opens in place a message of `length` bytes that `from` sent, without its
// prefix. False when it does not open, its type or body is not allowed from
// that side, or the records are spent: close the connection with no reply.
// *body points into sealed. That a request comes first and once, and a reply
// once, is for the caller: it knows what came before.
[[nodiscard]] bool gw_record_open(struct noise_cipher *c, enum gw_side from, uint8_t *sealed,
                                  size_t length, enum gw_type *type, const uint8_t **body,
                                  size_t *body_length);

// A request body: the operation and its arguments, each NUL-terminated.
struct gw_request {
    unsigned count; // word[0] is the operation, which is not empty
    const char *word[GW_WORDS_MAX];
};

// The words point into body. False for a body that is empty, over
// GW_REQUEST_MAX, of more than GW_WORDS_MAX words, not ending in NUL, or whose
// first word is empty.
[[nodiscard]] bool gw_request_parse(struct gw_request *r, const uint8_t *body, size_t n);
// Returns the body's length, or 0 when the words do not make a request that
// parses or it does not fit.
size_t gw_request_build(uint8_t *out, size_t capacity, const char *const *words, unsigned count);

// A reply is a status, then text, which is not NUL-terminated. An exit is a
// status alone.
#define GW_STATUS 4
// Returns the body's length, or 0 when it does not fit.
size_t gw_reply_build(uint8_t *out, size_t capacity, uint32_t status, const void *text, size_t n);
void gw_put_status(uint8_t out[GW_STATUS], uint32_t status);
// From a reply or exit body that gw_record_open accepted.
uint32_t gw_status(const uint8_t *body);

// The trust list: lines `key=<64 hex> role=<roles> name=<name>`, where roles is
// any of "terminal", "admin" and "server" with commas. admin includes terminal.
// "server" is a node this one may import from, by that name: it lets the key do
// nothing here (services §3.3).
#define GW_ROLE_TERMINAL 1u
#define GW_ROLE_ADMIN 2u
#define GW_ROLE_SERVER 4u
#define GW_TRUST_MAX 32
#define GW_NAME_MAX 32
#define GW_TRUST_TEXT_MAX 8192 // the longest text read; 32 entries take under 5 KiB

struct gw_trust_entry {
    uint8_t key[NOISE_KEY];
    uint8_t roles;
    char name[GW_NAME_MAX + 1];
};

struct gw_trust {
    unsigned count;
    struct gw_trust_entry entry[GW_TRUST_MAX];
    // Of the parse: lines that gave no entry, for whatever reason, and the
    // number of the first, from 1. A text over GW_TRUST_TEXT_MAX counts as one.
    unsigned skipped, first_skipped;
};

// Empty lines are passed over. A line that does not parse is skipped. A key on
// two lines that parse is in neither. Entries past GW_TRUST_MAX are skipped.
void gw_trust_parse(struct gw_trust *t, const char *text, size_t n);
// The whole list as text, not NUL-terminated. False when it does not fit;
// GW_TRUST_TEXT_MAX always does.
[[nodiscard]] bool gw_trust_format(const struct gw_trust *t, char *out, size_t capacity,
                                   size_t *length);
const struct gw_trust_entry *gw_trust_find(const struct gw_trust *t, const uint8_t key[NOISE_KEY]);
// Whether these roles may do what needs `role`, terminal or admin.
bool gw_role_allows(unsigned roles, unsigned role);

enum gw_trust_result {
    GW_TRUST_OK,
    GW_TRUST_BAD,        // the roles or the name
    GW_TRUST_FULL,       // a new key, and no room
    GW_TRUST_UNKNOWN,    // no such key
    GW_TRUST_LAST_ADMIN, // it would leave no admin
};

// `trust`: adds the key, or changes its roles and name. *lost, when not null, is
// set to the roles it had and has no longer: not 0 means close its connections.
enum gw_trust_result gw_trust_set(struct gw_trust *t, const uint8_t key[NOISE_KEY], unsigned roles,
                                  const char *name, unsigned *lost);
// `untrust`.
enum gw_trust_result gw_trust_remove(struct gw_trust *t, const uint8_t key[NOISE_KEY]);

// The words of `trust` and of the text. Hex of either case; written in lower.
[[nodiscard]] bool gw_key_parse(const char *s, size_t n, uint8_t key[NOISE_KEY]);
void gw_key_format(const uint8_t key[NOISE_KEY], char out[2 * NOISE_KEY]);
// 0 when s is not roles.
unsigned gw_roles_parse(const char *s, size_t n);
bool gw_name_valid(const char *s, size_t n);
