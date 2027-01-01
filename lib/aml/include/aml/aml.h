// SPDX-License-Identifier: BSD-2-Clause
// An AML interpreter for the part of ACPI that describes devices (M06-1). Pure:
// no system calls, no memory but the two arenas it is handed, and no way to
// write to hardware. The tables are untrusted.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum aml_error : uint8_t {
    AML_OK,
    AML_MISSING,     // a name that does not exist
    AML_DENIED,      // an operation region access that is not allowed
    AML_UNSUPPORTED, // outside the subset (§3.2)
    AML_MALFORMED,
    AML_LIMIT,
};

#define AML_NODES_MAX 8192
#define AML_SPACE_DEPTH 32   // of the namespace
#define AML_NESTING 48       // of terms, through calls
#define AML_VALUE_NESTING 16 // packages in packages
#define AML_CALLS 16
#define AML_STEPS_EVAL 1000000u
#define AML_STEPS_RUN 16000000u
#define AML_BYTES_MAX 65536u // a buffer or string
#define AML_ELEMENTS_MAX 4096u
#define AML_SLEEP_US_MAX 100000u
#define AML_LOG_LINES 64
#define AML_LOG_LINE 120

enum aml_type : uint8_t {
    AML_NONE,
    AML_INTEGER,
    AML_STRING, // length bytes, not counting a terminating zero
    AML_BUFFER,
    AML_PACKAGE, // length elements
    AML_REFERENCE,
    AML_PATH,   // a name in a package, looked up only when asked (§4.1)
    AML_OBJECT, // a node that is no data: a device, a method, a mutex
};

struct aml;
struct aml_node;

struct aml_value {
    enum aml_type type;
    // Of a reference: 0 for a persistent object, else the call that owns it.
    uint8_t frame;
    uint8_t ref; // of a reference: what it points at
    uint32_t length;
    union {
        uint64_t integer;
        uint8_t *bytes;
        struct aml_value *elements;
        struct aml_value *target;
        struct aml_node *node;
        const struct aml_path *path;
    } u;
};

struct aml_host {
    // Read width bytes (1, 2, 4, 8) of an operation region. False: not allowed.
    // Null: every region read is AML_DENIED.
    bool (*read)(void *ctx, uint8_t space, uint64_t address, unsigned width, uint64_t *out);
    void (*sleep_us)(void *ctx, uint32_t us); // may be null
    void (*log)(void *ctx, const char *line); // may be null
    void *ctx;
};

// The interpreter, made inside arena. scratch holds an evaluation's
// temporaries and is reset by each one. Null: the arenas are too small.
struct aml *aml_new(const struct aml_host *host, void *arena, size_t arena_size, void *scratch,
                    size_t scratch_size);
// A DSDT or SSDT, header included, the DSDT first. It must stay readable and
// unchanged for as long as the interpreter is used. A term that cannot be run
// is skipped where its length says where it ends (§4.1), and the load goes on:
// aml_skipped_under says where. The error is what stopped the table.
enum aml_error aml_load(struct aml *a, const uint8_t *table, size_t length);
// The first error a term was skipped for, or AML_OK.
enum aml_error aml_first_skip(const struct aml *a);

struct aml_node *aml_root(struct aml *a);
struct aml_node *aml_child(struct aml_node *n, struct aml_node *after);
struct aml_node *aml_parent(struct aml_node *n);
// path: "\_SB.PCI0", or relative to scope ("_STA" is a child of scope: no
// search of the scopes above).
struct aml_node *aml_find(struct aml *a, struct aml_node *scope, const char *path);
// The name as the interpreter's search rules find it from scope, for a
// reference in a package. Null if nothing has it.
struct aml_node *aml_resolve(struct aml *a, const struct aml_value *path);
void aml_name(const struct aml_node *n, char out[5]);
// "\_SB.PCI0". False if it does not fit.
bool aml_node_path(const struct aml_node *n, char *out, size_t size);
bool aml_is_device(const struct aml_node *n);
// Something was skipped or given up on inside n, or in a scope above it.
bool aml_skipped_under(const struct aml *a, const struct aml_node *n);

// Evaluates an object: a method is called with args, a name or field is read.
// out is valid until the next evaluation.
enum aml_error aml_eval(struct aml *a, struct aml_node *n, const struct aml_value *args,
                        unsigned nargs, struct aml_value *out);
