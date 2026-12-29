// SPDX-License-Identifier: BSD-2-Clause
// What the parser makes and the writers read.
#pragma once
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <idl/idl.h>
#include <sha256/sha256.h>

enum type_kind {
    T_BOOL,
    T_INT,
    T_STRING,
    T_BYTES,
    T_HANDLE,
    T_ENUM,
    T_BITS,
    T_STRUCT,
    T_UNION,
    T_VECTOR,
};

enum { NAME = 128, DEPTH = 16 };

struct decl;

struct type {
    enum type_kind kind;
    bool optional;
    bool sign;            // T_INT
    uint32_t bytes;       // T_INT
    struct decl *decl;    // T_ENUM, T_BITS, T_STRUCT, T_UNION
    struct type *element; // T_VECTOR
};

struct member {
    const char *name;
    struct type *type; // a field's; a union case's struct, or null
    uint64_t value;    // of an enum or bits
};

struct decl {
    enum type_kind kind; // T_ENUM, T_BITS, T_STRUCT or T_UNION
    const char *name;    // as written
    const char *c;       // the C name, without "struct" or "enum"
    struct member *member;
    size_t count;
    struct type base; // of an enum or bits
    uint32_t size, align, handles, depth;
    bool imported;
    const char *doc;
    struct decl *next; // in the order declared
};

enum method_kind { M_CALL, M_ONEWAY, M_EVENT };

struct method {
    enum method_kind kind;
    const char *name, *origin; // "library.Protocol.method"
    uint64_t ordinal;
    struct decl *request, *reply, *errors; // null: none
    const char *doc;
};

struct protocol {
    const char *name, *prefix, *full; // "Node", "node", "node.Node"
    struct method *method;
    size_t count;
    bool imported;
    const char *doc;
    struct protocol *next;
};

struct constant {
    const char *name, *c;
    uint64_t value;
    bool imported;
    struct constant *next;
};

struct import {
    const char *name; // "module/file"
    bool direct;
    struct import *next;
};

struct unit {
    const struct idl_options *options;
    const char *library; // as written
    const char *prefix;  // for C
    const char *doc;
    struct decl *decls, **last_decl;
    struct protocol *protocols, **last_protocol;
    struct constant *constants, **last_constant;
    struct import *imports, **last_import;
    char **names; // C names taken
    size_t names_count, names_capacity;
    void **blocks; // every allocation, freed at the end
    size_t blocks_count, blocks_capacity;
    jmp_buf fail;
    char *error;
    const char *path; // of the file being read
    unsigned line;
    unsigned imports_deep;
};

[[noreturn]] void idl_fail(struct unit *u, const char *format, ...)
    __attribute__((format(printf, 2, 3)));
void *idl_alloc(struct unit *u, size_t size);
char *idl_format(struct unit *u, const char *format, ...) __attribute__((format(printf, 2, 3)));
void idl_parse(struct unit *u, const char *source, size_t length, bool imported);

// A growing text.
struct text {
    char *data;
    size_t length, capacity;
};
void idl_print(struct unit *u, struct text *t, const char *format, ...)
    __attribute__((format(printf, 3, 4)));

// A type as it is written in an interface file.
void idl_spell(struct unit *u, struct text *t, const struct type *type);
void idl_manual(struct unit *u, struct text *out);
