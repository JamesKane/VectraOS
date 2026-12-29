// SPDX-License-Identifier: BSD-2-Clause
// The wire format (system §3.1, §3.2): one encoding for every message. The
// decoder is strict and works in place: it checks a private copy of a message and
// turns its markers into pointers, so the C types below are views into it. A
// generated interface (lib/idl) describes each body with the tables here.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <sys/sys.h>

// Views are decoded in place, so a pointer takes the room of a marker.
static_assert(sizeof(void *) == 8);

#define WIRE_MAX 65536u
#define WIRE_HANDLES 3
#define WIRE_HEADER 16u
#define WIRE_MARKER 1u
#define WIRE_FLAG_ERROR 2u // bit 1: replies only

enum wire_message_kind : uint8_t { WIRE_REQUEST = 1, WIRE_REPLY = 2, WIRE_EVENT = 3 };

struct wire_header {
    uint32_t txid; // 0 for events and one-way requests
    uint8_t kind, marker;
    uint16_t flags;
    uint64_t ordinal;
};
static_assert(sizeof(struct wire_header) == WIRE_HEADER);

// Why a message was refused, or could not be built.
enum wire_error {
    WIRE_OK,
    WIRE_BAD_SIZE,     // not 16 to 65,536 bytes in eights, or an object cut off
    WIRE_BAD_HEADER,   // marker, kind, flag, or an event with a txid or handles
    WIRE_BAD_PADDING,  // a byte that must be zero is not
    WIRE_BAD_MARKER,   // a presence marker, or absent where it may not be
    WIRE_BAD_COUNT,    // more than the message holds, or not 0 when absent
    WIRE_BAD_TAG,      // a union case that does not exist
    WIRE_BAD_VALUE,    // a bool, enum or bit set out of range
    WIRE_BAD_UTF8,     // a string that is not UTF-8
    WIRE_BAD_HANDLES,  // handles missing, or left over
    WIRE_BAD_TRAILING, // bytes left over
};

// ---- handles ----

// A handle field in a body: 0 is none, else 1 + its index in the message's set.
struct wire_handle {
    uint32_t slot;
};

// The handles that travel with one message. Each has one owner: what is not
// taken out is closed with the set.
struct wire_handles {
    struct handle handle[WIRE_HANDLES];
    uint32_t count;
};

// Moves h into the set and returns the field that names it; a zero handle gives
// an absent field. A full set closes h and returns a field no encoder accepts.
struct wire_handle wire_put(struct wire_handles *set, struct handle h);
// Moves the named handle out: it is the caller's to close. Zero if absent.
struct handle wire_take(struct wire_handles *set, struct wire_handle field);
void wire_handles_close(struct wire_handles *set); // and empties the set

// ---- views ----

// Not NUL-terminated. data is null only when an optional one is absent.
struct wire_string {
    uint64_t count;
    const char *data;
};
struct wire_bytes {
    uint64_t count;
    const uint8_t *data;
};

// ---- type tables ----

enum wire_class : uint8_t {
    WIRE_T_INT,
    WIRE_T_BOOL,
    WIRE_T_ENUM,
    WIRE_T_BITS,
    WIRE_T_STRING,
    WIRE_T_BYTES,
    WIRE_T_VECTOR,
    WIRE_T_HANDLE,
    WIRE_T_STRUCT,
    WIRE_T_UNION, // { u64 tag from 1; a pointer to the case's struct }
    WIRE_T_BOXED, // an optional that is not a string, vector or handle: a pointer
};

struct wire_type;

struct wire_field {
    uint32_t offset;
    const struct wire_type *type;
};

struct wire_type {
    enum wire_class cls;
    bool optional;                     // string, bytes, vector, handle
    uint32_t size;                     // inline, in the message and in C
    uint32_t count;                    // fields, cases or values
    const struct wire_field *fields;   // struct, in offset order
    const struct wire_type *const *of; // union cases (null: empty); else of[0]
    const uint64_t *values;            // enum values; bits: values[0] is the mask
};

// The types every interface uses.
extern const struct wire_type wire_type_bool, wire_type_int8, wire_type_int16, wire_type_int32,
    wire_type_int64, wire_type_string, wire_type_string_optional, wire_type_bytes,
    wire_type_bytes_optional, wire_type_handle, wire_type_handle_optional;

// ---- messages ----

// A message and the buffer it is in. data must be 8-aligned.
struct wire_message {
    uint8_t *data;
    size_t size, capacity;
    struct wire_handles handles;
};

// Builds a message. body is a struct type, or null for an empty body; value is
// the C struct. Handle fields name handles in `from`, which may be null when
// there are none; those used move into the message. On failure every handle of
// both sets is closed.
enum wire_error wire_encode(struct wire_message *m, const struct wire_header *header,
                            const struct wire_type *body, const void *value,
                            struct wire_handles *from);
// An error reply: a status (negative) or the method's own error (positive).
enum wire_error wire_encode_error(struct wire_message *m, uint32_t txid, uint64_t ordinal,
                                  int32_t code);

// The bytes wire_encode would add to the header for this value, without
// encoding it (nothing is checked). For an element of a vector it is what the
// element takes of the message, its inline part rounded up to eight.
size_t wire_body_size(const struct wire_type *body, const void *value);

// Checks the size and the header.
enum wire_error wire_decode_header(const struct wire_message *m, struct wire_header *header);
// Checks the body against its type and makes it a view; *value points into the
// message, and is null for an empty body. The message must be a private copy:
// it is written to, and once only. After a failure its contents mean nothing.
enum wire_error wire_decode_body(struct wire_message *m, const struct wire_type *body,
                                 void **value);
// The code of an error reply (the header says it is one). `errors` is the
// method's error enum, or null.
enum wire_error wire_decode_error(const struct wire_message *m, const struct wire_type *errors,
                                  int32_t *code);

const char *wire_error_text(enum wire_error error);
