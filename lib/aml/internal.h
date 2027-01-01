// SPDX-License-Identifier: BSD-2-Clause
// Inside the interpreter: names and memory (space.c), values (value.c), the
// terms (exec.c).
#pragma once
#include <aml/aml.h>
#include <rt/string.h>

enum node_kind : uint8_t {
    NODE_SCOPE, // also a Scope on a name nothing has declared yet
    NODE_DEVICE,
    NODE_PROCESSOR,
    NODE_THERMAL,
    NODE_POWER,
    NODE_NAME,
    NODE_METHOD,
    NODE_MUTEX,
    NODE_EVENT,
    NODE_REGION,
    NODE_FIELD,
    NODE_BUFFER_FIELD,
    NODE_OSI, // the built-in method
};

enum field_kind : uint8_t {
    FIELD_PLAIN,
    FIELD_INDEX,
    FIELD_BANK,
};

struct aml_node {
    char name[4];
    struct aml_node *parent, *child, *last, *sibling;
    struct aml_node *created_next; // of the call that made it
    enum node_kind kind;
    uint8_t depth, frame; // of the namespace; the call that made it, 0 for load
    bool skipped;         // something inside was not loaded
    union {
        struct aml_value value; // NODE_NAME
        struct {
            const uint8_t *code, *end;
            uint8_t flags;
        } method;
        struct {
            uint8_t space;
            uint64_t base, length;
        } region;
        struct {
            struct aml_node *region;
            uint64_t bit;
            uint32_t width;
            uint8_t access; // bytes
            enum field_kind kind;
        } field;
        struct {
            uint8_t *bytes;
            uint64_t bit;
            uint32_t width;
        } buffer_field;
    } u;
};

// What a reference points at.
enum ref_kind : uint8_t {
    REF_VALUE, // a local, an argument, a package element
    REF_NODE,
    REF_BYTE, // of a buffer or string: u.bytes
};

struct aml_path {
    struct aml_node *scope; // where it was written
    uint8_t root, parents, count;
    uint8_t seg[];
};

struct arena {
    uint8_t *base;
    size_t size, used;
};

struct frame {
    struct aml_value local[8], arg[7];
    struct aml_node *scope;   // of the running method
    struct aml_node *created; // names to remove on the way out
    uint8_t depth;            // 0: a table's own terms
};

struct aml {
    struct aml_host host;
    struct arena keep, temp;
    struct aml_node *root;
    uint32_t nodes;
    uint32_t steps, run_steps, slept_us, log_lines;
    unsigned nesting, calls;
    unsigned width; // of an integer, in bytes: 4 or 8
    bool loading;
    enum aml_error first_skip;
    uint64_t timer;
};

// ---- space.c ----

void *arena_take(struct arena *r, size_t n);
struct aml_node *node_child(const struct aml_node *n, const char name[4]);
struct aml_node *node_add(struct aml *a, struct aml_node *parent, const char name[4],
                          enum node_kind kind, struct frame *f);
void node_remove(struct aml_node *n);
// A name as a table spells it.
struct name {
    bool root;
    uint8_t parents, count;
    const uint8_t *segs; // count of them, 4 bytes each
};

// The node a name names from scope: a lone segment is looked for in the scopes
// above too. Only the first count segments are followed.
struct aml_node *node_lookup(struct aml *a, struct aml_node *scope, const struct name *p,
                             unsigned count);

// ---- value.c ----

static inline struct aml_value integer(uint64_t v)
{
    return (struct aml_value){.type = AML_INTEGER, .u.integer = v};
}

uint64_t width_mask(const struct aml *a);
enum aml_error value_bytes(struct aml *a, struct arena *r, enum aml_type type, uint32_t length,
                           struct aml_value *out);
// A deep copy in r. Into the persistent arena, a reference to a call's object
// is refused (§2 rule 3).
enum aml_error value_copy(struct aml *a, struct arena *r, const struct aml_value *v,
                          struct aml_value *out, unsigned depth);
enum aml_error value_integer(struct aml *a, const struct aml_value *v, uint64_t *out);
enum aml_error value_convert(struct aml *a, const struct aml_value *v, enum aml_type type,
                             struct aml_value *out);
void bits_read(const uint8_t *from, uint64_t bit, uint32_t width, uint8_t *to);
void bits_write(uint8_t *to, uint64_t bit, uint32_t width, const uint8_t *from, uint32_t length);

// ---- exec.c ----

// What a node holds, as a value: a field is read, a method is not called.
enum aml_error node_value(struct aml *a, struct aml_node *n, struct aml_value *out);
enum aml_error exec_call(struct aml *a, struct aml_node *method, const struct aml_value *args,
                         unsigned nargs, struct aml_value *out);
enum aml_error exec_table(struct aml *a, const uint8_t *code, const uint8_t *end);
