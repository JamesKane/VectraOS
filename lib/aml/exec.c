// SPDX-License-Identifier: BSD-2-Clause
// Running terms (ACPI §20). The bytes are walked as they are run: a method's
// body is parsed only when it is called, a branch not taken is stepped over by
// its length, and every length is held to the term that encloses it.
#include "internal.h"

enum {
    OP_ZERO = 0x00,
    OP_ONE = 0x01,
    OP_ALIAS = 0x06,
    OP_NAME = 0x08,
    OP_BYTE = 0x0a,
    OP_WORD = 0x0b,
    OP_DWORD = 0x0c,
    OP_STRING = 0x0d,
    OP_QWORD = 0x0e,
    OP_SCOPE = 0x10,
    OP_BUFFER = 0x11,
    OP_PACKAGE = 0x12,
    OP_VAR_PACKAGE = 0x13,
    OP_METHOD = 0x14,
    OP_EXTERNAL = 0x15,
    OP_EXT = 0x5b,
    OP_LOCAL0 = 0x60,
    OP_ARG0 = 0x68,
    OP_STORE = 0x70,
    OP_REF_OF = 0x71,
    OP_ADD = 0x72,
    OP_CONCAT = 0x73,
    OP_SUBTRACT = 0x74,
    OP_INCREMENT = 0x75,
    OP_DECREMENT = 0x76,
    OP_MULTIPLY = 0x77,
    OP_DIVIDE = 0x78,
    OP_SHIFT_LEFT = 0x79,
    OP_SHIFT_RIGHT = 0x7a,
    OP_AND = 0x7b,
    OP_NAND = 0x7c,
    OP_OR = 0x7d,
    OP_NOR = 0x7e,
    OP_XOR = 0x7f,
    OP_NOT = 0x80,
    OP_FIND_LEFT = 0x81,
    OP_FIND_RIGHT = 0x82,
    OP_DEREF_OF = 0x83,
    OP_CONCAT_RES = 0x84,
    OP_MOD = 0x85,
    OP_NOTIFY = 0x86,
    OP_SIZE_OF = 0x87,
    OP_INDEX = 0x88,
    OP_MATCH = 0x89,
    OP_DWORD_FIELD = 0x8a,
    OP_WORD_FIELD = 0x8b,
    OP_BYTE_FIELD = 0x8c,
    OP_BIT_FIELD = 0x8d,
    OP_OBJECT_TYPE = 0x8e,
    OP_QWORD_FIELD = 0x8f,
    OP_LAND = 0x90,
    OP_LOR = 0x91,
    OP_LNOT = 0x92,
    OP_LEQUAL = 0x93,
    OP_LGREATER = 0x94,
    OP_LLESS = 0x95,
    OP_TO_BUFFER = 0x96,
    OP_TO_DECIMAL = 0x97,
    OP_TO_HEX = 0x98,
    OP_TO_INTEGER = 0x99,
    OP_TO_STRING = 0x9c,
    OP_COPY_OBJECT = 0x9d,
    OP_MID = 0x9e,
    OP_CONTINUE = 0x9f,
    OP_IF = 0xa0,
    OP_ELSE = 0xa1,
    OP_WHILE = 0xa2,
    OP_NOOP = 0xa3,
    OP_RETURN = 0xa4,
    OP_BREAK = 0xa5,
    OP_BREAK_POINT = 0xcc,
    OP_ONES = 0xff,

    // After OP_EXT.
    EXT_MUTEX = 0x01,
    EXT_EVENT = 0x02,
    EXT_COND_REF_OF = 0x12,
    EXT_CREATE_FIELD = 0x13,
    EXT_STALL = 0x21,
    EXT_SLEEP = 0x22,
    EXT_ACQUIRE = 0x23,
    EXT_SIGNAL = 0x24,
    EXT_WAIT = 0x25,
    EXT_RESET = 0x26,
    EXT_RELEASE = 0x27,
    EXT_FROM_BCD = 0x28,
    EXT_TO_BCD = 0x29,
    EXT_REVISION = 0x30,
    EXT_DEBUG = 0x31,
    EXT_TIMER = 0x33,
    EXT_REGION = 0x80,
    EXT_FIELD = 0x81,
    EXT_DEVICE = 0x82,
    EXT_PROCESSOR = 0x83,
    EXT_POWER = 0x84,
    EXT_THERMAL = 0x85,
    EXT_INDEX_FIELD = 0x86,
    EXT_BANK_FIELD = 0x87,
};

struct cur {
    const uint8_t *p, *end;
};

enum flow : uint8_t {
    FLOW_NONE,
    FLOW_BREAK,
    FLOW_CONTINUE,
    FLOW_RETURN,
};

struct ctx {
    struct aml *a;
    struct frame *f;
    enum flow flow;
    struct aml_value ret;
};

// A place a value may be stored.
enum target_kind : uint8_t {
    TARGET_NONE,
    TARGET_LOCAL,
    TARGET_ARG,
    TARGET_NODE,
    TARGET_REF,
    TARGET_DEBUG,
};

struct target {
    enum target_kind kind;
    struct aml_value *slot;
    struct aml_node *node;
    struct aml_value ref;
};

#define TRY(call)                                                                                  \
    do {                                                                                           \
        enum aml_error try_error_ = (call);                                                        \
        if (try_error_ != AML_OK)                                                                  \
            return try_error_;                                                                     \
    } while (0)

static enum aml_error term(struct ctx *x, struct cur *c, struct aml_value *out);
static enum aml_error term_list(struct ctx *x, struct cur *c);

// ---- the bytes ----

static enum aml_error take_byte(struct cur *c, uint8_t *out)
{
    if (c->p >= c->end)
        return AML_MALFORMED;
    *out = *c->p++;
    return AML_OK;
}

static enum aml_error take_le(struct cur *c, unsigned bytes, uint64_t *out)
{
    if ((size_t)(c->end - c->p) < bytes)
        return AML_MALFORMED;
    uint64_t v = 0;
    for (unsigned i = 0; i < bytes; i++)
        v |= (uint64_t)c->p[i] << 8 * i;
    c->p += bytes;
    *out = v;
    return AML_OK;
}

static enum aml_error length_value(struct cur *c, uint32_t *out)
{
    uint8_t lead, byte;
    TRY(take_byte(c, &lead));
    unsigned more = lead >> 6;
    uint32_t v = more ? lead & 0x0fu : lead & 0x3fu;
    for (unsigned i = 0; i < more; i++) {
        TRY(take_byte(c, &byte));
        v |= (uint32_t)byte << (4 + 8 * i);
    }
    *out = v;
    return AML_OK;
}

// A PkgLength: inner is what it encloses, and c moves past it.
static enum aml_error package(struct cur *c, struct cur *inner)
{
    const uint8_t *start = c->p;
    uint32_t length;
    TRY(length_value(c, &length));
    if (length < (size_t)(c->p - start) || length > (size_t)(c->end - start))
        return AML_MALFORMED;
    *inner = (struct cur){c->p, start + length};
    c->p = start + length;
    return AML_OK;
}

static bool lead_char(uint8_t b)
{
    return (b >= 'A' && b <= 'Z') || b == '_';
}

static bool starts_name(uint8_t b)
{
    return lead_char(b) || b == '\\' || b == '^' || b == 0x2e || b == 0x2f;
}

static enum aml_error name_string(struct cur *c, struct name *out)
{
    *out = (struct name){};
    uint8_t b;
    TRY(take_byte(c, &b));
    if (b == '\\') {
        out->root = true;
        TRY(take_byte(c, &b));
    }
    while (b == '^') {
        if (out->parents == AML_SPACE_DEPTH)
            return AML_LIMIT;
        out->parents++;
        TRY(take_byte(c, &b));
    }
    if (b == 0x2e) {
        out->count = 2;
    } else if (b == 0x2f) {
        TRY(take_byte(c, &b));
        out->count = b;
    } else if (b) {
        out->count = 1;
        c->p--;
    }
    if ((size_t)(c->end - c->p) < 4u * out->count)
        return AML_MALFORMED;
    out->segs = c->p;
    for (unsigned i = 0; i < 4u * out->count; i++) {
        uint8_t s = c->p[i];
        if (!lead_char(s) && !(i % 4 && s >= '0' && s <= '9'))
            return AML_MALFORMED;
    }
    c->p += 4u * out->count;
    return AML_OK;
}

// ---- declarations ----

// A new object of this name. *out is null where the name is taken and the first
// is kept (§4.1: only while a table's own terms load).
static enum aml_error declare(struct ctx *x, const struct name *name, enum node_kind kind,
                              struct aml_node **out)
{
    struct aml *a = x->a;
    *out = nullptr;
    if (!name->count)
        return AML_MALFORMED;
    struct aml_node *at = name->root ? a->root : x->f->scope;
    for (unsigned i = 0; i < name->parents; i++)
        if (!(at = at->parent))
            return AML_MALFORMED;
    // What a Scope or a name goes into may not be declared yet.
    for (unsigned i = 0; i + 1 < name->count; i++) {
        const char *seg = (const char *)name->segs + 4 * i;
        struct aml_node *next = node_child(at, seg);
        if (!next && !(next = node_add(a, at, seg, NODE_SCOPE, x->f)))
            return AML_LIMIT;
        at = next;
    }
    const char *last = (const char *)name->segs + 4 * (name->count - 1);
    if (node_child(at, last))
        return a->loading && !x->f->depth ? AML_OK : AML_MALFORMED;
    *out = node_add(a, at, last, kind, x->f);
    return *out ? AML_OK : AML_LIMIT;
}

// Where a Scope or a device's body goes: the object of that name, made if there
// is none.
static enum aml_error scope_of(struct ctx *x, const struct name *name, enum node_kind kind,
                               struct aml_node **out)
{
    struct aml_node *n =
        name->count ? node_lookup(x->a, x->f->scope, name, name->count) : x->a->root;
    if (!n) {
        TRY(declare(x, name, kind, &n));
        if (!n)
            return AML_MALFORMED;
    } else if (n->kind == NODE_SCOPE && kind != NODE_SCOPE) {
        n->kind = kind;
    }
    *out = n;
    return AML_OK;
}

static enum aml_error body(struct ctx *x, struct aml_node *scope, struct cur *c)
{
    struct aml_node *was = x->f->scope;
    x->f->scope = scope;
    enum aml_error error = term_list(x, c);
    x->f->scope = was;
    return error;
}

static struct arena *arena_of(struct aml *a, uint8_t frame)
{
    return frame ? &a->temp : &a->keep;
}

// The frame of what this call makes; a table's own temporaries are not kept
// either.
static uint8_t here(const struct ctx *x)
{
    return x->f->depth ? x->f->depth : 1;
}

// ---- operands ----

static enum aml_error value_of(struct ctx *x, struct cur *c, struct aml_value *out)
{
    TRY(term(x, c, out));
    return out->type == AML_NONE ? AML_UNSUPPORTED : AML_OK;
}

static enum aml_error number(struct ctx *x, struct cur *c, uint64_t *out)
{
    struct aml_value v;
    TRY(value_of(x, c, &v));
    return value_integer(x->a, &v, out);
}

// What a reference points at: one step (§6).
static enum aml_error deref(struct ctx *x, const struct aml_value *v, struct aml_value *out)
{
    if (v->type != AML_REFERENCE) {
        *out = *v;
        return AML_OK;
    }
    switch ((enum ref_kind)v->ref) {
    case REF_VALUE:
        *out = *v->u.target;
        return AML_OK;
    case REF_NODE:
        return node_value(x->a, v->u.node, out);
    case REF_BYTE:
        *out = integer(*v->u.bytes);
        return AML_OK;
    }
    return AML_MALFORMED;
}

// A SuperName or Target: named, not run.
static enum aml_error target_of(struct ctx *x, struct cur *c, struct target *t)
{
    *t = (struct target){};
    if (c->p >= c->end)
        return AML_MALFORMED;
    uint8_t b = *c->p;
    if (b == OP_ZERO) {
        c->p++;
        return AML_OK;
    }
    if (b >= OP_LOCAL0 && b < OP_LOCAL0 + 8) {
        c->p++;
        *t = (struct target){.kind = TARGET_LOCAL, .slot = &x->f->local[b - OP_LOCAL0]};
        return AML_OK;
    }
    if (b >= OP_ARG0 && b < OP_ARG0 + 7) {
        c->p++;
        *t = (struct target){.kind = TARGET_ARG, .slot = &x->f->arg[b - OP_ARG0]};
        return AML_OK;
    }
    if (b == OP_EXT && c->end - c->p >= 2 && c->p[1] == EXT_DEBUG) {
        c->p += 2;
        t->kind = TARGET_DEBUG;
        return AML_OK;
    }
    if (starts_name(b)) {
        struct name name;
        TRY(name_string(c, &name));
        struct aml_node *n = node_lookup(x->a, x->f->scope, &name, name.count);
        if (!n)
            return AML_MISSING;
        *t = (struct target){.kind = TARGET_NODE, .node = n};
        return AML_OK;
    }
    if (b != OP_DEREF_OF && b != OP_INDEX && b != OP_REF_OF)
        return AML_UNSUPPORTED;
    // DerefOf names what its operand refers to; Index and RefOf make the
    // reference themselves.
    if (b == OP_DEREF_OF)
        c->p++;
    struct aml_value v;
    TRY(term(x, c, &v));
    if (v.type != AML_REFERENCE)
        return AML_UNSUPPORTED;
    *t = (struct target){.kind = TARGET_REF, .ref = v};
    return AML_OK;
}

// ---- stores ----

static void debug(struct aml *a, const struct aml_value *v)
{
    if (!a->host.log || a->log_lines >= AML_LOG_LINES)
        return;
    a->log_lines++;
    char line[AML_LOG_LINE + 1];
    size_t n = 0;
    if (v->type == AML_STRING) {
        for (uint32_t i = 0; i < v->length && n < AML_LOG_LINE; i++)
            line[n++] = v->u.bytes[i] >= 0x20 && v->u.bytes[i] < 0x7f ? (char)v->u.bytes[i] : ' ';
    } else if (v->type == AML_INTEGER) {
        line[n++] = '0';
        line[n++] = 'x';
        for (int shift = 60; shift >= 0; shift -= 4)
            line[n++] = "0123456789abcdef"[v->u.integer >> shift & 15];
    } else {
        line[n++] = '?';
    }
    line[n] = 0;
    a->host.log(a->host.ctx, line);
}

// A store into a named object keeps that object's type (ACPI §19.3.5.8).
static enum aml_error store_node(struct ctx *x, struct aml_node *n, const struct aml_value *v)
{
    struct aml *a = x->a;
    if (n->kind == NODE_FIELD)
        return AML_DENIED;
    if (n->kind == NODE_BUFFER_FIELD) {
        struct aml_value bytes;
        uint8_t small[8];
        if (v->type == AML_INTEGER) {
            for (unsigned i = 0; i < 8; i++)
                small[i] = (uint8_t)(v->u.integer >> 8 * i);
            bytes = (struct aml_value){.type = AML_BUFFER, .length = a->width, .u.bytes = small};
        } else {
            TRY(value_convert(a, v, AML_BUFFER, &bytes));
        }
        bits_write(n->u.buffer_field.bytes, n->u.buffer_field.bit, n->u.buffer_field.width,
                   bytes.u.bytes, bytes.length);
        return AML_OK;
    }
    if (n->kind != NODE_NAME)
        return AML_UNSUPPORTED;
    struct aml_value *to = &n->u.value;
    struct aml_value made = *v;
    if (to->type == AML_INTEGER || to->type == AML_STRING || to->type == AML_BUFFER)
        TRY(value_convert(a, v, to->type, &made));
    if (to->type == AML_BUFFER && to->length) {
        // In place, at its own length: fields of it stay where they are.
        uint32_t copy = made.length < to->length ? made.length : to->length;
        memmove(to->u.bytes, made.u.bytes, copy);
        memset(to->u.bytes + copy, 0, to->length - copy);
        return AML_OK;
    }
    struct aml_value copied;
    TRY(value_copy(a, arena_of(a, n->frame), &made, &copied, 0));
    *to = copied;
    return AML_OK;
}

static enum aml_error store_ref(struct ctx *x, const struct aml_value *ref,
                                const struct aml_value *v)
{
    struct aml *a = x->a;
    switch ((enum ref_kind)ref->ref) {
    case REF_NODE:
        return store_node(x, ref->u.node, v);
    case REF_BYTE: {
        uint64_t n;
        TRY(value_integer(a, v, &n));
        *ref->u.bytes = (uint8_t)n;
        return AML_OK;
    }
    case REF_VALUE: {
        struct aml_value copied;
        TRY(value_copy(a, arena_of(a, ref->frame), v, &copied, 0));
        *ref->u.target = copied;
        return AML_OK;
    }
    }
    return AML_MALFORMED;
}

static enum aml_error store(struct ctx *x, const struct target *t, const struct aml_value *v)
{
    struct aml *a = x->a;
    switch (t->kind) {
    case TARGET_NONE:
        return AML_OK;
    case TARGET_DEBUG:
        debug(a, v);
        return AML_OK;
    case TARGET_NODE:
        return store_node(x, t->node, v);
    case TARGET_REF:
        return store_ref(x, &t->ref, v);
    case TARGET_ARG:
        // A reference passed in is written through.
        if (t->slot->type == AML_REFERENCE) {
            const struct aml_value ref = *t->slot;
            return store_ref(x, &ref, v);
        }
        [[fallthrough]];
    case TARGET_LOCAL: {
        struct aml_value copied;
        TRY(value_copy(a, &a->temp, v, &copied, 0));
        *t->slot = copied;
        return AML_OK;
    }
    }
    return AML_MALFORMED;
}

static enum aml_error store_to(struct ctx *x, struct cur *c, const struct aml_value *v)
{
    struct target t;
    TRY(target_of(x, c, &t));
    return store(x, &t, v);
}

static enum aml_error target_value(struct ctx *x, const struct target *t, struct aml_value *out)
{
    switch (t->kind) {
    case TARGET_LOCAL:
    case TARGET_ARG:
        *out = *t->slot;
        return AML_OK;
    case TARGET_NODE:
        return node_value(x->a, t->node, out);
    case TARGET_REF:
        return deref(x, &t->ref, out);
    default:
        return AML_UNSUPPORTED;
    }
}

// A reference to what a target names; a reference to one is its target's.
static enum aml_error reference_to(struct ctx *x, const struct target *t, struct aml_value *out)
{
    switch (t->kind) {
    case TARGET_LOCAL:
    case TARGET_ARG:
        if (t->slot->type == AML_REFERENCE)
            *out = *t->slot;
        else
            *out = (struct aml_value){
                .type = AML_REFERENCE, .ref = REF_VALUE, .frame = here(x), .u.target = t->slot};
        return AML_OK;
    case TARGET_NODE:
        *out = (struct aml_value){
            .type = AML_REFERENCE, .ref = REF_NODE, .frame = t->node->frame, .u.node = t->node};
        return AML_OK;
    case TARGET_REF:
        *out = t->ref;
        return AML_OK;
    default:
        return AML_UNSUPPORTED;
    }
}

// ---- operators ----

static enum aml_error arithmetic(struct ctx *x, struct cur *c, uint8_t op, struct aml_value *out)
{
    uint64_t a, b, r = 0;
    TRY(number(x, c, &a));
    TRY(number(x, c, &b));
    unsigned bits = 8 * x->a->width;
    switch (op) {
    case OP_ADD:
        r = a + b;
        break;
    case OP_SUBTRACT:
        r = a - b;
        break;
    case OP_MULTIPLY:
        r = a * b;
        break;
    case OP_SHIFT_LEFT:
        r = b < bits ? a << b : 0;
        break;
    case OP_SHIFT_RIGHT:
        r = b < bits ? a >> b : 0;
        break;
    case OP_AND:
        r = a & b;
        break;
    case OP_NAND:
        r = ~(a & b);
        break;
    case OP_OR:
        r = a | b;
        break;
    case OP_NOR:
        r = ~(a | b);
        break;
    case OP_XOR:
        r = a ^ b;
        break;
    case OP_MOD:
        if (!b)
            return AML_MALFORMED;
        r = a % b;
        break;
    default:
        return AML_UNSUPPORTED;
    }
    *out = integer(r & width_mask(x->a));
    return store_to(x, c, out);
}

// -1, 0 or 1: the second operand is taken as the first's type.
static enum aml_error compare(struct ctx *x, struct cur *c, int *out)
{
    struct aml_value a, b, converted;
    TRY(value_of(x, c, &a));
    TRY(value_of(x, c, &b));
    if (a.type != AML_INTEGER && a.type != AML_STRING && a.type != AML_BUFFER)
        return AML_UNSUPPORTED;
    TRY(value_convert(x->a, &b, a.type, &converted));
    if (a.type == AML_INTEGER) {
        *out = a.u.integer < converted.u.integer ? -1 : a.u.integer > converted.u.integer;
        return AML_OK;
    }
    uint32_t n = a.length < converted.length ? a.length : converted.length;
    int order = n ? memcmp(a.u.bytes, converted.u.bytes, n) : 0;
    if (!order)
        order = a.length < converted.length ? -1 : a.length > converted.length;
    *out = order < 0 ? -1 : order > 0;
    return AML_OK;
}

static enum aml_error concatenate(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct aml *a = x->a;
    struct aml_value left, right, second;
    TRY(value_of(x, c, &left));
    TRY(value_of(x, c, &right));
    if (left.type == AML_INTEGER) {
        struct aml_value first;
        TRY(value_convert(a, &left, AML_BUFFER, &first));
        uint64_t n;
        TRY(value_integer(a, &right, &n));
        const struct aml_value as = integer(n);
        TRY(value_convert(a, &as, AML_BUFFER, &second));
        left = first;
    } else if (left.type == AML_STRING || left.type == AML_BUFFER) {
        TRY(value_convert(a, &right, left.type, &second));
    } else {
        return AML_UNSUPPORTED;
    }
    TRY(value_bytes(a, &a->temp, left.type, left.length + second.length, out));
    memcpy(out->u.bytes, left.u.bytes, left.length);
    memcpy(out->u.bytes + left.length, second.u.bytes, second.length);
    return store_to(x, c, out);
}

// Two resource templates, each ending in a two-byte end tag, as one.
static enum aml_error concatenate_resources(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct aml_value left, right;
    TRY(value_of(x, c, &left));
    TRY(value_of(x, c, &right));
    if (left.type != AML_BUFFER || right.type != AML_BUFFER)
        return AML_UNSUPPORTED;
    uint32_t a = left.length >= 2 ? left.length - 2 : 0;
    uint32_t b = right.length >= 2 ? right.length - 2 : 0;
    TRY(value_bytes(x->a, &x->a->temp, AML_BUFFER, a + b + 2, out));
    memcpy(out->u.bytes, left.u.bytes, a);
    memcpy(out->u.bytes + a, right.u.bytes, b);
    out->u.bytes[a + b] = 0x79;
    return store_to(x, c, out);
}

static enum aml_error decimal_string(struct aml *a, uint64_t n, struct aml_value *out)
{
    char digits[20];
    unsigned count = 0;
    do {
        digits[count++] = (char)('0' + n % 10);
        n /= 10;
    } while (n);
    TRY(value_bytes(a, &a->temp, AML_STRING, count, out));
    for (unsigned i = 0; i < count; i++)
        out->u.bytes[i] = (uint8_t)digits[count - 1 - i];
    return AML_OK;
}

static enum aml_error to_integer(struct aml *a, const struct aml_value *v, struct aml_value *out)
{
    if (v->type != AML_STRING) {
        uint64_t n;
        TRY(value_integer(a, v, &n));
        *out = integer(n);
        return AML_OK;
    }
    // Decimal, or hexadecimal after 0x.
    unsigned base = 10;
    uint32_t i = 0;
    if (v->length > 2 && v->u.bytes[0] == '0' && (v->u.bytes[1] | 0x20) == 'x') {
        base = 16;
        i = 2;
    }
    uint64_t n = 0;
    for (; i < v->length; i++) {
        uint8_t ch = v->u.bytes[i], lower = ch | 0x20;
        unsigned d = ch >= '0' && ch <= '9'         ? ch - '0'
                     : lower >= 'a' && lower <= 'f' ? lower - 'a' + 10
                                                    : 16;
        if (d >= base)
            break;
        n = n * base + d;
    }
    *out = integer(n & width_mask(a));
    return AML_OK;
}

static enum aml_error conversion(struct ctx *x, struct cur *c, uint8_t op, struct aml_value *out)
{
    struct aml *a = x->a;
    struct aml_value v;
    TRY(value_of(x, c, &v));
    switch (op) {
    case OP_TO_BUFFER:
        TRY(value_convert(a, &v, AML_BUFFER, out));
        break;
    case OP_TO_INTEGER:
        TRY(to_integer(a, &v, out));
        break;
    case OP_TO_DECIMAL:
        if (v.type == AML_INTEGER)
            TRY(decimal_string(a, v.u.integer, out));
        else if (v.type == AML_STRING)
            *out = v;
        else
            return AML_UNSUPPORTED;
        break;
    default:
        TRY(value_convert(a, &v, AML_STRING, out));
        break;
    }
    return store_to(x, c, out);
}

static enum aml_error match_one(struct aml *a, const struct aml_value *element, uint8_t op,
                                const struct aml_value *with, bool *out)
{
    *out = true;
    if (!op)
        return AML_OK;
    uint64_t e, w;
    if (element->type == AML_NONE || element->type == AML_PACKAGE || element->type == AML_PATH) {
        *out = false;
        return AML_OK;
    }
    TRY(value_integer(a, element, &e));
    TRY(value_integer(a, with, &w));
    *out = op == 1   ? e == w
           : op == 2 ? e <= w
           : op == 3 ? e < w
           : op == 4 ? e >= w
           : op == 5 ? e > w
                     : false;
    return AML_OK;
}

static enum aml_error match(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct aml_value from, first, second;
    uint8_t op1, op2;
    uint64_t start;
    TRY(value_of(x, c, &from));
    TRY(take_byte(c, &op1));
    TRY(value_of(x, c, &first));
    TRY(take_byte(c, &op2));
    TRY(value_of(x, c, &second));
    TRY(number(x, c, &start));
    if (from.type != AML_PACKAGE)
        return AML_UNSUPPORTED;
    *out = integer(width_mask(x->a));
    for (uint64_t i = start; i < from.length; i++) {
        bool a, b;
        TRY(match_one(x->a, &from.u.elements[i], op1, &first, &a));
        TRY(match_one(x->a, &from.u.elements[i], op2, &second, &b));
        if (a && b) {
            *out = integer(i);
            break;
        }
    }
    return AML_OK;
}

static enum aml_error index_of(struct ctx *x, struct cur *c, struct aml_value *out)
{
    // Where the source lives is how long the reference may be kept.
    uint8_t frame = here(x);
    if (c->p < c->end && starts_name(*c->p)) {
        struct cur peek = *c;
        struct name name;
        TRY(name_string(&peek, &name));
        const struct aml_node *n = node_lookup(x->a, x->f->scope, &name, name.count);
        if (n && n->kind == NODE_NAME)
            frame = n->frame;
    }
    struct aml_value source;
    uint64_t i;
    TRY(value_of(x, c, &source));
    TRY(number(x, c, &i));
    struct aml_value from;
    TRY(deref(x, &source, &from));
    if (i >= from.length)
        return AML_MALFORMED;
    if (from.type == AML_PACKAGE)
        *out = (struct aml_value){.type = AML_REFERENCE,
                                  .ref = REF_VALUE,
                                  .frame = frame,
                                  .u.target = &from.u.elements[i]};
    else if (from.type == AML_BUFFER || from.type == AML_STRING)
        *out = (struct aml_value){
            .type = AML_REFERENCE, .ref = REF_BYTE, .frame = frame, .u.bytes = &from.u.bytes[i]};
    else
        return AML_UNSUPPORTED;
    return store_to(x, c, out);
}

static uint64_t object_type(const struct aml_value *v)
{
    static const uint8_t of_node[] = {
        [NODE_SCOPE] = 0,  [NODE_DEVICE] = 6,  [NODE_PROCESSOR] = 12, [NODE_THERMAL] = 13,
        [NODE_POWER] = 11, [NODE_NAME] = 0,    [NODE_METHOD] = 8,     [NODE_MUTEX] = 9,
        [NODE_EVENT] = 7,  [NODE_REGION] = 10, [NODE_FIELD] = 5,      [NODE_BUFFER_FIELD] = 14,
        [NODE_OSI] = 8,
    };
    switch (v->type) {
    case AML_INTEGER:
        return 1;
    case AML_STRING:
        return 2;
    case AML_BUFFER:
        return 3;
    case AML_PACKAGE:
        return 4;
    case AML_OBJECT:
        return of_node[v->u.node->kind];
    default:
        return 0;
    }
}

// ObjectType and SizeOf of a SuperName: a field is not read for its type.
static enum aml_error about(struct ctx *x, struct cur *c, uint8_t op, struct aml_value *out)
{
    struct target t;
    struct aml_value v;
    TRY(target_of(x, c, &t));
    if (t.kind == TARGET_NODE && t.node->kind != NODE_NAME)
        v = (struct aml_value){.type = AML_OBJECT, .u.node = t.node};
    else
        TRY(target_value(x, &t, &v));
    struct aml_value through;
    TRY(deref(x, &v, &through));
    if (op == OP_OBJECT_TYPE) {
        *out = integer(object_type(&through));
        return AML_OK;
    }
    if (through.type != AML_BUFFER && through.type != AML_STRING && through.type != AML_PACKAGE)
        return AML_UNSUPPORTED;
    *out = integer(through.length);
    return AML_OK;
}

// ---- data ----

static enum aml_error buffer(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct cur in;
    TRY(package(c, &in));
    uint64_t size;
    TRY(number(x, &in, &size));
    uint32_t given = (uint32_t)(in.end - in.p);
    if (size > AML_BYTES_MAX || given > AML_BYTES_MAX)
        return AML_LIMIT;
    TRY(value_bytes(x->a, &x->a->temp, AML_BUFFER, size > given ? (uint32_t)size : given, out));
    memcpy(out->u.bytes, in.p, given);
    return AML_OK;
}

// A name in a package is kept as it is written (§4.1).
static enum aml_error path_value(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct name name;
    TRY(name_string(c, &name));
    struct aml_path *p = arena_take(&x->a->temp, sizeof *p + 4u * name.count);
    if (!p)
        return AML_LIMIT;
    p->scope = x->f->scope;
    p->root = name.root;
    p->parents = name.parents;
    p->count = name.count;
    memcpy(p->seg, name.segs, 4u * name.count);
    // A call's own scope goes with the call.
    while (x->f->depth && p->scope->kind == NODE_METHOD)
        p->scope = p->scope->parent;
    *out = (struct aml_value){.type = AML_PATH, .u.path = p};
    return AML_OK;
}

static enum aml_error package_value(struct ctx *x, struct cur *c, bool variable,
                                    struct aml_value *out)
{
    struct cur in;
    TRY(package(c, &in));
    uint64_t count;
    if (variable) {
        TRY(number(x, &in, &count));
    } else {
        uint8_t byte;
        TRY(take_byte(&in, &byte));
        count = byte;
    }
    if (count > AML_ELEMENTS_MAX)
        return AML_LIMIT;
    struct aml_value *e = arena_take(&x->a->temp, (size_t)count * sizeof *e);
    if (!e)
        return AML_LIMIT;
    uint32_t n = 0;
    while (in.p < in.end) {
        if (n == count)
            return AML_MALFORMED;
        if (starts_name(*in.p))
            TRY(path_value(x, &in, &e[n]));
        else
            TRY(value_of(x, &in, &e[n]));
        n++;
    }
    *out = (struct aml_value){.type = AML_PACKAGE, .length = (uint32_t)count, .u.elements = e};
    return AML_OK;
}

// ---- fields ----

static enum aml_error field_list(struct ctx *x, struct cur *c, struct aml_node *region,
                                 enum field_kind kind, uint8_t flags)
{
    unsigned type = flags & 15;
    uint64_t bit = 0;
    while (c->p < c->end) {
        uint8_t b = *c->p;
        if (b == 0x00) { // a gap
            uint32_t bits;
            c->p++;
            TRY(length_value(c, &bits));
            bit += bits;
        } else if (b == 0x01 || b == 0x03) { // AccessAs
            uint64_t skip;
            uint8_t access;
            c->p++;
            TRY(take_byte(c, &access));
            TRY(take_le(c, b == 0x03 ? 2 : 1, &skip));
            type = access & 15;
        } else if (b == 0x02) { // Connection
            c->p++;
            if (c->p < c->end && *c->p == OP_BUFFER) {
                struct cur in;
                c->p++;
                TRY(package(c, &in));
            } else {
                struct name name;
                TRY(name_string(c, &name));
            }
        } else {
            struct name name;
            if (!lead_char(b))
                return AML_MALFORMED;
            TRY(name_string(c, &name));
            if (name.count != 1)
                return AML_MALFORMED;
            uint32_t width;
            TRY(length_value(c, &width));
            struct aml_node *n;
            TRY(declare(x, &name, NODE_FIELD, &n));
            if (n) {
                n->u.field.region = region;
                n->u.field.bit = bit;
                n->u.field.width = width;
                n->u.field.access = type >= 2 && type <= 4 ? (uint8_t)(1u << (type - 1)) : 1;
                n->u.field.kind = kind;
            }
            bit += width;
        }
        if (bit > UINT32_MAX)
            return AML_LIMIT;
    }
    return AML_OK;
}

static enum aml_error fields(struct ctx *x, struct cur *c, uint8_t ext)
{
    struct cur in;
    TRY(package(c, &in));
    struct name name;
    TRY(name_string(&in, &name));
    struct aml_node *region = node_lookup(x->a, x->f->scope, &name, name.count);
    enum field_kind kind = FIELD_PLAIN;
    if (ext == EXT_INDEX_FIELD) {
        // The second is the data field.
        TRY(name_string(&in, &name));
        kind = FIELD_INDEX;
    } else if (ext == EXT_BANK_FIELD) {
        struct name bank;
        uint64_t value;
        TRY(name_string(&in, &bank));
        TRY(number(x, &in, &value));
        kind = FIELD_BANK;
    }
    if (!region)
        return AML_MISSING;
    uint8_t flags;
    TRY(take_byte(&in, &flags));
    return field_list(x, &in, region, kind, flags);
}

static enum aml_error create_field(struct ctx *x, struct cur *c, uint8_t op)
{
    struct aml_value source, through;
    uint64_t index, width = 0;
    // A table's own field keeps its buffer, so the buffer must be one that stays.
    if (!x->f->depth && !(c->p < c->end && starts_name(*c->p)))
        return AML_UNSUPPORTED;
    TRY(value_of(x, c, &source));
    TRY(deref(x, &source, &through));
    TRY(number(x, c, &index));
    if (op == EXT_CREATE_FIELD)
        TRY(number(x, c, &width));
    struct name name;
    TRY(name_string(c, &name));
    if (through.type != AML_BUFFER)
        return AML_UNSUPPORTED;
    uint64_t bit = op == OP_BIT_FIELD || op == EXT_CREATE_FIELD ? index : index * 8;
    if (op != EXT_CREATE_FIELD)
        width = op == OP_BIT_FIELD     ? 1
                : op == OP_BYTE_FIELD  ? 8
                : op == OP_WORD_FIELD  ? 16
                : op == OP_DWORD_FIELD ? 32
                                       : 64;
    uint64_t bits = 8 * (uint64_t)through.length;
    if (index > bits || !width || width > bits || bit > bits - width)
        return AML_MALFORMED;
    struct aml_node *n;
    TRY(declare(x, &name, NODE_BUFFER_FIELD, &n));
    if (n) {
        n->u.buffer_field.bytes = through.u.bytes;
        n->u.buffer_field.bit = bit;
        n->u.buffer_field.width = (uint32_t)width;
    }
    return AML_OK;
}

static enum aml_error read_field(struct aml *a, const struct aml_node *n, struct aml_value *out)
{
    const struct aml_node *region = n->u.field.region;
    uint64_t bit = n->u.field.bit;
    uint32_t width = n->u.field.width;
    if (n->u.field.kind == FIELD_BANK || region->kind != NODE_REGION)
        return n->u.field.kind == FIELD_INDEX ? AML_DENIED : AML_UNSUPPORTED;
    if (n->u.field.kind == FIELD_INDEX || !a->host.read)
        return AML_DENIED; // an index field is read by writing the index
    unsigned access = n->u.field.access;
    uint64_t first = bit / 8 / access * access;
    uint64_t end = (bit + width + 8 * access - 1) / (8 * access) * access;
    if (!width || end - first > AML_BYTES_MAX || end > region->u.region.length ||
        region->u.region.base > UINT64_MAX - end)
        return AML_LIMIT;
    uint8_t *raw = arena_take(&a->temp, (size_t)(end - first));
    if (!raw)
        return AML_LIMIT;
    for (uint64_t at = first; at < end; at += access) {
        uint64_t unit = 0;
        if (!a->host.read(a->host.ctx, region->u.region.space, region->u.region.base + at, access,
                          &unit))
            return AML_DENIED;
        for (unsigned i = 0; i < access; i++)
            raw[at - first + i] = (uint8_t)(unit >> 8 * i);
    }
    if (width <= 8 * a->width) {
        uint8_t bytes[8] = {};
        bits_read(raw, bit - 8 * first, width, bytes);
        uint64_t v = 0;
        for (unsigned i = 0; i < 8; i++)
            v |= (uint64_t)bytes[i] << 8 * i;
        *out = integer(v);
        return AML_OK;
    }
    TRY(value_bytes(a, &a->temp, AML_BUFFER, (width + 7) / 8, out));
    bits_read(raw, bit - 8 * first, width, out->u.bytes);
    return AML_OK;
}

enum aml_error node_value(struct aml *a, struct aml_node *n, struct aml_value *out)
{
    switch (n->kind) {
    case NODE_NAME:
        *out = n->u.value;
        return AML_OK;
    case NODE_FIELD:
        return read_field(a, n, out);
    case NODE_BUFFER_FIELD: {
        uint32_t width = n->u.buffer_field.width;
        if (width <= 8 * a->width) {
            uint8_t bytes[8] = {};
            bits_read(n->u.buffer_field.bytes, n->u.buffer_field.bit, width, bytes);
            uint64_t v = 0;
            for (unsigned i = 0; i < 8; i++)
                v |= (uint64_t)bytes[i] << 8 * i;
            *out = integer(v);
            return AML_OK;
        }
        TRY(value_bytes(a, &a->temp, AML_BUFFER, (width + 7) / 8, out));
        bits_read(n->u.buffer_field.bytes, n->u.buffer_field.bit, width, out->u.bytes);
        return AML_OK;
    }
    default:
        *out = (struct aml_value){.type = AML_OBJECT, .u.node = n};
        return AML_OK;
    }
}

// ---- declarations by opcode ----

static enum aml_error named_object(struct ctx *x, struct cur *c)
{
    struct name name;
    struct aml_value v, copied;
    TRY(name_string(c, &name));
    TRY(value_of(x, c, &v));
    struct aml_node *n;
    TRY(declare(x, &name, NODE_NAME, &n));
    if (!n)
        return AML_OK;
    enum aml_error error = value_copy(x->a, arena_of(x->a, n->frame), &v, &copied, 0);
    if (error == AML_OK)
        n->u.value = copied;
    return error;
}

static enum aml_error alias(struct ctx *x, struct cur *c)
{
    struct name source, name;
    TRY(name_string(c, &source));
    TRY(name_string(c, &name));
    const struct aml_node *of = node_lookup(x->a, x->f->scope, &source, source.count);
    if (!of)
        return AML_MISSING;
    // A scope's children would not be found through its other name.
    if (of->kind != NODE_NAME && of->kind != NODE_METHOD && of->kind != NODE_MUTEX &&
        of->kind != NODE_REGION && of->kind != NODE_FIELD)
        return AML_UNSUPPORTED;
    struct aml_node *n;
    TRY(declare(x, &name, of->kind, &n));
    if (n)
        n->u = of->u;
    return AML_OK;
}

static enum aml_error method(struct ctx *x, struct cur *c)
{
    struct cur in;
    struct name name;
    uint8_t flags;
    TRY(package(c, &in));
    TRY(name_string(&in, &name));
    TRY(take_byte(&in, &flags));
    struct aml_node *n;
    TRY(declare(x, &name, NODE_METHOD, &n));
    if (n) {
        // A method made by a call would name code in that call's scope.
        n->u.method.code = in.p;
        n->u.method.end = in.end;
        n->u.method.flags = flags;
    }
    return AML_OK;
}

static enum aml_error device(struct ctx *x, struct cur *c, enum node_kind kind)
{
    struct cur in;
    struct name name;
    uint64_t skip;
    TRY(package(c, &in));
    TRY(name_string(&in, &name));
    if (kind == NODE_PROCESSOR)
        TRY(take_le(&in, 6, &skip));
    else if (kind == NODE_POWER)
        TRY(take_le(&in, 3, &skip));
    struct aml_node *n;
    TRY(scope_of(x, &name, kind, &n));
    return body(x, n, &in);
}

static enum aml_error region(struct ctx *x, struct cur *c)
{
    struct name name;
    uint8_t space;
    uint64_t base, length;
    TRY(name_string(c, &name));
    TRY(take_byte(c, &space));
    TRY(number(x, c, &base));
    TRY(number(x, c, &length));
    struct aml_node *n;
    TRY(declare(x, &name, NODE_REGION, &n));
    if (n) {
        n->u.region.space = space;
        n->u.region.base = base;
        n->u.region.length = length;
    }
    return AML_OK;
}

static enum aml_error simple(struct ctx *x, struct cur *c, enum node_kind kind)
{
    struct name name;
    struct aml_node *n;
    TRY(name_string(c, &name));
    if (kind == NODE_MUTEX) {
        uint8_t sync;
        TRY(take_byte(c, &sync));
    }
    return declare(x, &name, kind, &n);
}

static enum aml_error sleep_for(struct ctx *x, struct cur *c, uint64_t unit_us)
{
    struct aml *a = x->a;
    uint64_t n;
    TRY(number(x, c, &n));
    uint64_t us = n > AML_SLEEP_US_MAX ? AML_SLEEP_US_MAX : n * unit_us;
    if (us > AML_SLEEP_US_MAX - a->slept_us)
        us = AML_SLEEP_US_MAX - a->slept_us;
    a->slept_us += (uint32_t)us;
    if (us && a->host.sleep_us)
        a->host.sleep_us(a->host.ctx, (uint32_t)us);
    return AML_OK;
}

static enum aml_error bcd(struct ctx *x, struct cur *c, bool from, struct aml_value *out)
{
    uint64_t n, r = 0;
    TRY(number(x, c, &n));
    for (unsigned i = 0, shift = 0; i < 16; i++, shift += 4) {
        uint64_t scale = 1;
        for (unsigned k = 0; k < i; k++)
            scale *= 10;
        if (from)
            r += (n >> shift & 15) * scale;
        else
            r |= (n / scale % 10) << shift;
    }
    *out = integer(r & width_mask(x->a));
    return store_to(x, c, out);
}

static enum aml_error extended(struct ctx *x, struct cur *c, struct aml_value *out)
{
    uint8_t op;
    TRY(take_byte(c, &op));
    struct target t;
    struct aml_value v;
    switch (op) {
    case EXT_MUTEX:
        return simple(x, c, NODE_MUTEX);
    case EXT_EVENT:
        return simple(x, c, NODE_EVENT);
    case EXT_COND_REF_OF: {
        enum aml_error error = target_of(x, c, &t);
        if (error != AML_OK && error != AML_MISSING)
            return error;
        *out = integer(0);
        if (error == AML_MISSING)
            t = (struct target){};
        if (t.kind != TARGET_NONE) {
            TRY(reference_to(x, &t, &v));
            *out = integer(width_mask(x->a));
        }
        struct target to;
        TRY(target_of(x, c, &to));
        return t.kind != TARGET_NONE ? store(x, &to, &v) : AML_OK;
    }
    case EXT_CREATE_FIELD:
        return create_field(x, c, EXT_CREATE_FIELD);
    case EXT_STALL:
        return sleep_for(x, c, 1);
    case EXT_SLEEP:
        return sleep_for(x, c, 1000);
    case EXT_ACQUIRE: {
        uint64_t timeout;
        TRY(target_of(x, c, &t));
        TRY(take_le(c, 2, &timeout));
        *out = integer(0); // one thread: it is never held against us
        return AML_OK;
    }
    case EXT_SIGNAL:
    case EXT_RESET:
    case EXT_RELEASE:
        return target_of(x, c, &t);
    case EXT_WAIT: {
        uint64_t timeout;
        TRY(target_of(x, c, &t));
        TRY(number(x, c, &timeout));
        *out = integer(0);
        return AML_OK;
    }
    case EXT_FROM_BCD:
        return bcd(x, c, true, out);
    case EXT_TO_BCD:
        return bcd(x, c, false, out);
    case EXT_REVISION:
        *out = integer(2);
        return AML_OK;
    case EXT_DEBUG:
        *out = integer(0);
        return AML_OK;
    case EXT_TIMER:
        *out = integer(++x->a->timer);
        return AML_OK;
    case EXT_REGION:
        return region(x, c);
    case EXT_FIELD:
    case EXT_INDEX_FIELD:
    case EXT_BANK_FIELD:
        return fields(x, c, op);
    case EXT_DEVICE:
        return device(x, c, NODE_DEVICE);
    case EXT_PROCESSOR:
        return device(x, c, NODE_PROCESSOR);
    case EXT_POWER:
        return device(x, c, NODE_POWER);
    case EXT_THERMAL:
        return device(x, c, NODE_THERMAL);
    default:
        return AML_UNSUPPORTED;
    }
}

// ---- control ----

static enum aml_error if_else(struct ctx *x, struct cur *c)
{
    struct cur in, other = {};
    uint64_t predicate;
    TRY(package(c, &in));
    if (c->p < c->end && *c->p == OP_ELSE) {
        c->p++;
        TRY(package(c, &other));
    }
    TRY(number(x, &in, &predicate));
    if (predicate)
        return term_list(x, &in);
    return other.p ? term_list(x, &other) : AML_OK;
}

static enum aml_error loop(struct ctx *x, struct cur *c)
{
    struct cur in;
    TRY(package(c, &in));
    for (;;) {
        struct cur again = in;
        uint64_t predicate;
        TRY(number(x, &again, &predicate));
        if (!predicate)
            return AML_OK;
        TRY(term_list(x, &again));
        if (x->flow == FLOW_BREAK) {
            x->flow = FLOW_NONE;
            return AML_OK;
        }
        if (x->flow == FLOW_RETURN)
            return AML_OK;
        x->flow = FLOW_NONE;
        // Even an empty body costs a step.
        if (++x->a->steps > AML_STEPS_EVAL)
            return AML_LIMIT;
    }
}

// A name where a term is expected: a call, or what it holds.
static enum aml_error named(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct name name;
    TRY(name_string(c, &name));
    struct aml_node *n = node_lookup(x->a, x->f->scope, &name, name.count);
    if (!n)
        return AML_MISSING;
    if (n->kind != NODE_METHOD && n->kind != NODE_OSI)
        return node_value(x->a, n, out);
    unsigned count = n->kind == NODE_OSI ? 1 : n->u.method.flags & 7;
    struct aml_value args[7];
    for (unsigned i = 0; i < count; i++)
        TRY(value_of(x, c, &args[i]));
    return exec_call(x->a, n, args, count, out);
}

static enum aml_error run(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct aml *a = x->a;
    if (c->p >= c->end)
        return AML_MALFORMED;
    uint8_t op = *c->p;
    if (starts_name(op))
        return named(x, c, out);
    c->p++;
    uint64_t n, m;
    struct target t, u;
    struct aml_value v;
    switch (op) {
    case OP_ZERO:
    case OP_ONE:
        *out = integer(op);
        return AML_OK;
    case OP_ONES:
        *out = integer(width_mask(a));
        return AML_OK;
    case OP_BYTE:
    case OP_WORD:
    case OP_DWORD:
    case OP_QWORD:
        TRY(take_le(c, op == OP_BYTE ? 1 : op == OP_WORD ? 2 : op == OP_DWORD ? 4 : 8, &n));
        *out = integer(n & width_mask(a));
        return AML_OK;
    case OP_STRING: {
        const uint8_t *start = c->p;
        while (c->p < c->end && *c->p)
            c->p++;
        if (c->p == c->end || c->p - start > (ptrdiff_t)AML_BYTES_MAX)
            return AML_MALFORMED;
        TRY(value_bytes(a, &a->temp, AML_STRING, (uint32_t)(c->p - start), out));
        memcpy(out->u.bytes, start, out->length);
        c->p++;
        return AML_OK;
    }
    case OP_BUFFER:
        return buffer(x, c, out);
    case OP_PACKAGE:
    case OP_VAR_PACKAGE:
        return package_value(x, c, op == OP_VAR_PACKAGE, out);
    case OP_NAME:
        return named_object(x, c);
    case OP_ALIAS:
        return alias(x, c);
    case OP_SCOPE: {
        struct cur in;
        struct name name;
        struct aml_node *scope;
        TRY(package(c, &in));
        TRY(name_string(&in, &name));
        TRY(scope_of(x, &name, NODE_SCOPE, &scope));
        return body(x, scope, &in);
    }
    case OP_METHOD:
        return method(x, c);
    case OP_EXTERNAL: {
        struct name name;
        TRY(name_string(c, &name));
        return take_le(c, 2, &n);
    }
    case OP_EXT:
        return extended(x, c, out);
    case OP_STORE:
        TRY(value_of(x, c, out));
        return store_to(x, c, out);
    case OP_COPY_OBJECT: {
        TRY(value_of(x, c, out));
        TRY(target_of(x, c, &t));
        if (t.kind != TARGET_NODE || t.node->kind != NODE_NAME)
            return store(x, &t, out);
        struct aml_value copied;
        TRY(value_copy(a, arena_of(a, t.node->frame), out, &copied, 0));
        t.node->u.value = copied;
        return AML_OK;
    }
    case OP_REF_OF:
        TRY(target_of(x, c, &t));
        return reference_to(x, &t, out);
    case OP_DEREF_OF:
        TRY(value_of(x, c, &v));
        if (v.type != AML_REFERENCE)
            return AML_UNSUPPORTED;
        return deref(x, &v, out);
    case OP_INDEX:
        return index_of(x, c, out);
    case OP_ADD:
    case OP_SUBTRACT:
    case OP_MULTIPLY:
    case OP_SHIFT_LEFT:
    case OP_SHIFT_RIGHT:
    case OP_AND:
    case OP_NAND:
    case OP_OR:
    case OP_NOR:
    case OP_XOR:
    case OP_MOD:
        return arithmetic(x, c, op, out);
    case OP_DIVIDE:
        TRY(number(x, c, &n));
        TRY(number(x, c, &m));
        if (!m)
            return AML_MALFORMED;
        v = integer(n % m);
        *out = integer(n / m);
        TRY(store_to(x, c, &v));
        return store_to(x, c, out);
    case OP_NOT:
        TRY(number(x, c, &n));
        *out = integer(~n & width_mask(a));
        return store_to(x, c, out);
    case OP_FIND_LEFT:
    case OP_FIND_RIGHT:
        TRY(number(x, c, &n));
        m = 0;
        for (unsigned i = 0; n && i < 64; i++) {
            unsigned bit = op == OP_FIND_LEFT ? 63 - i : i;
            if (n >> bit & 1) {
                m = bit + 1;
                break;
            }
        }
        *out = integer(m);
        return store_to(x, c, out);
    case OP_INCREMENT:
    case OP_DECREMENT:
        TRY(target_of(x, c, &t));
        TRY(target_value(x, &t, &v));
        TRY(value_integer(a, &v, &n));
        *out = integer((op == OP_INCREMENT ? n + 1 : n - 1) & width_mask(a));
        return store(x, &t, out);
    case OP_LAND:
    case OP_LOR:
        TRY(number(x, c, &n));
        TRY(number(x, c, &m));
        *out = integer((op == OP_LAND ? n && m : n || m) ? width_mask(a) : 0);
        return AML_OK;
    case OP_LNOT:
        TRY(number(x, c, &n));
        *out = integer(n ? 0 : width_mask(a));
        return AML_OK;
    case OP_LEQUAL:
    case OP_LGREATER:
    case OP_LLESS: {
        int order;
        TRY(compare(x, c, &order));
        bool yes = op == OP_LEQUAL ? !order : op == OP_LGREATER ? order > 0 : order < 0;
        *out = integer(yes ? width_mask(a) : 0);
        return AML_OK;
    }
    case OP_CONCAT:
        return concatenate(x, c, out);
    case OP_CONCAT_RES:
        return concatenate_resources(x, c, out);
    case OP_TO_BUFFER:
    case OP_TO_DECIMAL:
    case OP_TO_HEX:
    case OP_TO_INTEGER:
        return conversion(x, c, op, out);
    case OP_TO_STRING:
        TRY(value_of(x, c, &v));
        TRY(number(x, c, &n));
        if (v.type != AML_BUFFER)
            return AML_UNSUPPORTED;
        for (m = 0; m < v.length && m < n && v.u.bytes[m];)
            m++;
        TRY(value_bytes(a, &a->temp, AML_STRING, (uint32_t)m, out));
        memcpy(out->u.bytes, v.u.bytes, (size_t)m);
        return store_to(x, c, out);
    case OP_MID:
        TRY(value_of(x, c, &v));
        TRY(number(x, c, &n));
        TRY(number(x, c, &m));
        if (v.type != AML_BUFFER && v.type != AML_STRING)
            return AML_UNSUPPORTED;
        n = n < v.length ? n : v.length;
        m = m < v.length - n ? m : v.length - n;
        TRY(value_bytes(a, &a->temp, v.type, (uint32_t)m, out));
        memcpy(out->u.bytes, v.u.bytes + n, (size_t)m);
        return store_to(x, c, out);
    case OP_SIZE_OF:
    case OP_OBJECT_TYPE:
        return about(x, c, op, out);
    case OP_MATCH:
        return match(x, c, out);
    case OP_NOTIFY:
        TRY(target_of(x, c, &u));
        return number(x, c, &n);
    case OP_DWORD_FIELD:
    case OP_WORD_FIELD:
    case OP_BYTE_FIELD:
    case OP_BIT_FIELD:
    case OP_QWORD_FIELD:
        return create_field(x, c, op);
    case OP_IF:
        return if_else(x, c);
    case OP_WHILE:
        return loop(x, c);
    case OP_NOOP:
    case OP_BREAK_POINT:
        return AML_OK;
    case OP_RETURN:
        TRY(term(x, c, &x->ret));
        x->flow = FLOW_RETURN;
        return AML_OK;
    case OP_BREAK:
        x->flow = FLOW_BREAK;
        return AML_OK;
    case OP_CONTINUE:
        x->flow = FLOW_CONTINUE;
        return AML_OK;
    default:
        if (op >= OP_LOCAL0 && op < OP_LOCAL0 + 8) {
            *out = x->f->local[op - OP_LOCAL0];
            return AML_OK;
        }
        if (op >= OP_ARG0 && op < OP_ARG0 + 7) {
            *out = x->f->arg[op - OP_ARG0];
            return AML_OK;
        }
        return AML_UNSUPPORTED;
    }
}

static enum aml_error term(struct ctx *x, struct cur *c, struct aml_value *out)
{
    struct aml *a = x->a;
    *out = (struct aml_value){};
    if (++a->steps > AML_STEPS_EVAL || ++a->run_steps > AML_STEPS_RUN || a->nesting == AML_NESTING)
        return AML_LIMIT;
    a->nesting++;
    enum aml_error error = run(x, c, out);
    a->nesting--;
    return error;
}

// Whether the term at c says where it ends, and if so where.
static bool skippable(const struct cur *c, const uint8_t **end)
{
    struct cur at = *c, in;
    if (at.p >= at.end)
        return false;
    uint8_t op = *at.p++;
    if (op == OP_EXT) {
        if (at.p >= at.end || *at.p < EXT_FIELD || *at.p > EXT_BANK_FIELD)
            return false;
        at.p++;
    } else if (op != OP_SCOPE && op != OP_BUFFER && op != OP_PACKAGE && op != OP_VAR_PACKAGE &&
               op != OP_METHOD && op != OP_IF && op != OP_ELSE && op != OP_WHILE) {
        return false;
    }
    if (package(&at, &in) != AML_OK)
        return false;
    // A failed If takes its Else with it.
    if (op == OP_IF && at.p < at.end && *at.p == OP_ELSE) {
        at.p++;
        if (package(&at, &in) != AML_OK)
            return false;
    }
    *end = at.p;
    return true;
}

static enum aml_error term_list(struct ctx *x, struct cur *c)
{
    struct aml *a = x->a;
    while (c->p < c->end && x->flow == FLOW_NONE) {
        struct aml_value v;
        const uint8_t *end = nullptr;
        bool loading = a->loading && !x->f->depth;
        bool skips = loading && skippable(c, &end);
        size_t temporaries = a->temp.used;
        enum aml_error error = term(x, c, &v);
        if (error == AML_OK) {
            // What a table's own term kept was copied out: its temporaries go,
            // unless a local holds one.
            bool held = false;
            for (unsigned i = 0; i < 8; i++)
                held |= x->f->local[i].type != AML_NONE;
            if (loading && !held)
                a->temp.used = temporaries;
            continue;
        }
        if (!skips || (error != AML_MISSING && error != AML_UNSUPPORTED && error != AML_DENIED))
            return error;
        if (a->first_skip == AML_OK)
            a->first_skip = error;
        x->f->scope->skipped = true;
        x->flow = FLOW_NONE;
        c->p = end;
    }
    return AML_OK;
}

enum aml_error exec_call(struct aml *a, struct aml_node *m, const struct aml_value *args,
                         unsigned nargs, struct aml_value *out)
{
    *out = (struct aml_value){};
    if (m->kind == NODE_OSI) {
        *out = integer(0); // no operating system interface is claimed
        return AML_OK;
    }
    if (a->calls == AML_CALLS)
        return AML_LIMIT;
    struct frame *f = arena_take(&a->temp, sizeof *f);
    if (!f)
        return AML_LIMIT;
    f->depth = (uint8_t)(a->calls + 1);
    f->scope = m;
    for (unsigned i = 0; i < nargs && i < 7; i++)
        f->arg[i] = args[i];
    struct ctx x = {.a = a, .f = f};
    struct cur c = {m->u.method.code, m->u.method.end};
    a->calls++;
    enum aml_error error = term_list(&x, &c);
    a->calls--;
    // Whatever way it ended.
    while (f->created) {
        node_remove(f->created);
        f->created = f->created->created_next;
    }
    if (error != AML_OK)
        return error;
    if (x.flow == FLOW_RETURN) {
        if (x.ret.type == AML_REFERENCE && x.ret.frame >= f->depth)
            return AML_UNSUPPORTED;
        *out = x.ret;
    }
    return AML_OK;
}

enum aml_error exec_table(struct aml *a, const uint8_t *code, const uint8_t *end)
{
    struct frame *f = arena_take(&a->temp, sizeof *f);
    if (!f)
        return AML_LIMIT;
    f->scope = a->root;
    a->nesting = a->calls = 0;
    struct ctx x = {.a = a, .f = f};
    struct cur c = {code, end};
    return term_list(&x, &c);
}
