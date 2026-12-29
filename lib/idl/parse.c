// SPDX-License-Identifier: BSD-2-Clause
// Reads an interface file. Names are declared before use, so no type can hold
// itself. The C tokeniser of lib/ifhash serves.
#include <ifhash/ifhash.h>
#include "internal.h"

uint64_t idl_ordinal(const char *name)
{
    uint64_t hash = 0xcbf29ce484222325u;
    for (; *name; name++)
        hash = (hash ^ (uint8_t)*name) * 0x100000001b3u;
    return hash & ~(UINT64_C(1) << 63);
}

void idl_fail(struct unit *u, const char *format, ...)
{
    int n = snprintf(u->error, 256, "%s:%u: ", u->path, u->line);
    va_list ap;
    va_start(ap, format);
    if (n >= 0 && n < 256)
        vsnprintf(u->error + n, 256 - (size_t)n, format, ap);
    va_end(ap);
    longjmp(u->fail, 1);
}

static void *grow(struct unit *u, void *array, size_t count, size_t *capacity, size_t each)
{
    if (count < *capacity)
        return array;
    size_t more = *capacity ? *capacity * 2 : 64;
    void *p = realloc(array, more * each);
    if (!p)
        idl_fail(u, "out of memory");
    *capacity = more;
    return p;
}

void *idl_alloc(struct unit *u, size_t size)
{
    u->blocks = grow(u, u->blocks, u->blocks_count, &u->blocks_capacity, sizeof *u->blocks);
    void *p = calloc(1, size ? size : 1);
    if (!p)
        idl_fail(u, "out of memory");
    u->blocks[u->blocks_count++] = p;
    return p;
}

char *idl_format(struct unit *u, const char *format, ...)
{
    va_list ap;
    va_start(ap, format);
    int n = vsnprintf(nullptr, 0, format, ap);
    va_end(ap);
    char *s = idl_alloc(u, (size_t)n + 1);
    va_start(ap, format);
    vsnprintf(s, (size_t)n + 1, format, ap);
    va_end(ap);
    return s;
}

// Each C name once.
static void claim(struct unit *u, const char *name)
{
    for (size_t i = 0; i < u->names_count; i++) {
        if (!strcmp(u->names[i], name))
            idl_fail(u, "%s would be declared twice", name);
    }
    u->names = grow(u, u->names, u->names_count, &u->names_capacity, sizeof *u->names);
    u->names[u->names_count++] = idl_format(u, "%s", name);
}

// ---- tokens ----

struct parser {
    struct unit *u;
    struct pp_lexer lexer;
    struct pp_token t;
    const char *source; // as given, for the comments
    size_t length;
    bool imported;
};

static void advance(struct parser *p)
{
    p->t = pp_next(&p->lexer);
    p->u->line = p->t.line;
}

static bool at(const struct parser *p, const char *text)
{
    return p->t.kind != PP_EOF && p->t.length == strlen(text) &&
           !memcmp(p->t.text, text, p->t.length);
}

static bool accept(struct parser *p, const char *text)
{
    if (!at(p, text))
        return false;
    advance(p);
    return true;
}

static void expect(struct parser *p, const char *text)
{
    if (!accept(p, text))
        idl_fail(p->u, "expected %s", text);
}

// The '>' that closes a vector: the tokeniser reads two as a shift.
static void close_angle(struct parser *p)
{
    if (at(p, ">>")) {
        p->t.text++;
        p->t.length = 1;
        return;
    }
    expect(p, ">");
}

static const char *name(struct parser *p)
{
    if (p->t.kind != PP_IDENTIFIER)
        idl_fail(p->u, "expected a name");
    for (size_t i = 0; i < p->t.length; i++) {
        char c = p->t.text[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
              c == '_'))
            idl_fail(p->u, "a name is letters, digits and '_'");
    }
    if (p->t.length >= NAME / 2)
        idl_fail(p->u, "name too long");
    char *s = idl_format(p->u, "%.*s", (int)p->t.length, p->t.text);
    advance(p);
    return s;
}

// A field or method name, which C must accept as it is.
static const char *field_name(struct parser *p)
{
    static const char *const reserved[] = {
        "alignas",      "alignof",  "auto",          "bool",      "break",
        "case",         "char",     "const",         "constexpr", "continue",
        "default",      "do",       "double",        "else",      "enum",
        "extern",       "false",    "float",         "for",       "goto",
        "if",           "inline",   "int",           "long",      "nullptr",
        "register",     "restrict", "return",        "short",     "signed",
        "sizeof",       "static",   "static_assert", "struct",    "switch",
        "thread_local", "true",     "typedef",       "typeof",    "union",
        "unsigned",     "void",     "volatile",      "while",     "typeof_unqual"};
    const char *s = name(p);
    for (size_t i = 0; i < sizeof reserved / sizeof *reserved; i++) {
        if (!strcmp(s, reserved[i]))
            idl_fail(p->u, "%s is a C keyword", s);
    }
    return s;
}

static uint64_t number(struct parser *p)
{
    bool minus = accept(p, "-");
    char digits[32] = {};
    if (p->t.kind != PP_NUMBER || p->t.length >= sizeof digits)
        idl_fail(p->u, "expected a number");
    memcpy(digits, p->t.text, p->t.length);
    char *end;
    uint64_t value = strtoull(digits, &end, 0);
    // strtoull saturates: only all ones written out may be all ones.
    if (*end || (value == UINT64_MAX && strspn(digits, "0xXfF") != p->t.length))
        idl_fail(p->u, "bad number %s", digits);
    advance(p);
    return minus ? -value : value;
}

// The `//` lines right above a line.
static const char *doc_above(struct parser *p, unsigned line)
{
    const char *start = p->source, *end = p->source + p->length, *first = nullptr, *last = nullptr;
    for (unsigned n = 1; n < line && start < end; n++) {
        const char *next = memchr(start, '\n', (size_t)(end - start));
        next = next ? next + 1 : end;
        const char *s = start;
        while (s < next && (*s == ' ' || *s == '\t'))
            s++;
        bool comment = next - s >= 2 && s[0] == '/' && s[1] == '/' &&
                       !(next - s > 8 && !memcmp(s, "// SPDX-", 8));
        if (!comment)
            first = nullptr;
        else if (!first)
            first = s;
        last = next;
        start = next;
    }
    if (!first)
        return "";
    char *doc = idl_alloc(p->u, (size_t)(last - first) + 1), *out = doc;
    for (const char *s = first; s < last;) {
        while (s < last && (*s == ' ' || *s == '\t' || *s == '/'))
            s++;
        while (s < last && *s != '\n')
            *out++ = *s++;
        if (s < last)
            *out++ = *s++;
    }
    return doc;
}

// ---- names ----

static char *snake(struct unit *u, const char *s)
{
    char *out = idl_alloc(u, strlen(s) * 2 + 1), *o = out;
    for (size_t i = 0; s[i]; i++) {
        bool upper = s[i] >= 'A' && s[i] <= 'Z';
        bool was_lower = i && !(s[i - 1] >= 'A' && s[i - 1] <= 'Z') && s[i - 1] != '_';
        bool next_lower = s[i + 1] >= 'a' && s[i + 1] <= 'z';
        if (upper && i && (was_lower || (next_lower && s[i - 1] != '_')))
            *o++ = '_';
        *o++ = upper ? (char)(s[i] - 'A' + 'a') : s[i];
    }
    return out;
}

static char *upper(struct unit *u, const char *s)
{
    char *out = idl_format(u, "%s", s);
    for (char *o = out; *o; o++) {
        if (*o >= 'a' && *o <= 'z')
            *o = (char)(*o - 'a' + 'A');
    }
    return out;
}

static struct decl *find_decl(struct unit *u, const char *s)
{
    for (struct decl *d = u->decls; d; d = d->next) {
        if (d->name && !strcmp(d->name, s))
            return d;
    }
    return nullptr;
}

static struct protocol *find_protocol(struct unit *u, const char *s)
{
    for (struct protocol *p = u->protocols; p; p = p->next) {
        if (!strcmp(p->name, s))
            return p;
    }
    return nullptr;
}

// ---- types ----

static struct type *type(struct parser *p, unsigned depth)
{
    static const struct {
        const char *name;
        enum type_kind kind;
        uint32_t bytes;
        bool sign;
    } builtin[] = {
        {"bool", T_BOOL, 1, false},    {"u8", T_INT, 1, false},
        {"u16", T_INT, 2, false},      {"u32", T_INT, 4, false},
        {"u64", T_INT, 8, false},      {"i8", T_INT, 1, true},
        {"i16", T_INT, 2, true},       {"i32", T_INT, 4, true},
        {"i64", T_INT, 8, true},       {"string", T_STRING, 16, false},
        {"bytes", T_BYTES, 16, false}, {"handle", T_HANDLE, 4, false},
    };
    struct type *t = idl_alloc(p->u, sizeof *t);
    if (depth > DEPTH)
        idl_fail(p->u, "types nested too deeply");
    const char *s = name(p);
    size_t i = 0;
    while (i < sizeof builtin / sizeof *builtin && strcmp(s, builtin[i].name))
        i++;
    if (i < sizeof builtin / sizeof *builtin) {
        *t = (struct type){
            .kind = builtin[i].kind, .bytes = builtin[i].bytes, .sign = builtin[i].sign};
    } else if (!strcmp(s, "vector")) {
        expect(p, "<");
        t->kind = T_VECTOR;
        t->element = type(p, depth + 1);
        close_angle(p);
    } else {
        t->decl = find_decl(p->u, s);
        if (!t->decl)
            idl_fail(p->u, "unknown type %s (types are declared before use)", s);
        t->kind = t->decl->kind;
    }
    t->optional = accept(p, "?");
    return t;
}

// Inline size and alignment in the message, which is C's.
static uint32_t size_of(const struct type *t)
{
    if (t->optional && t->kind != T_STRING && t->kind != T_BYTES && t->kind != T_VECTOR &&
        t->kind != T_HANDLE)
        return 8;
    switch (t->kind) {
    case T_BOOL:
    case T_INT:
    case T_STRING:
    case T_BYTES:
    case T_HANDLE:
        return t->bytes;
    case T_VECTOR:
        return 16;
    default:
        return t->decl->size;
    }
}

static uint32_t align_of(const struct type *t)
{
    if (t->optional && t->kind != T_STRING && t->kind != T_BYTES && t->kind != T_VECTOR &&
        t->kind != T_HANDLE)
        return 8;
    switch (t->kind) {
    case T_BOOL:
    case T_INT:
    case T_HANDLE:
        return t->bytes;
    case T_STRING:
    case T_BYTES:
    case T_VECTOR:
        return 8;
    default:
        return t->decl->align;
    }
}

// The most handles a value can carry.
static uint32_t handles_of(const struct type *t)
{
    if (t->kind == T_HANDLE)
        return 1;
    return t->kind == T_STRUCT ? t->decl->handles : 0;
}

static uint32_t depth_of(const struct type *t)
{
    if (t->kind == T_VECTOR)
        return 1 + depth_of(t->element);
    return t->kind == T_STRUCT || t->kind == T_UNION ? t->decl->depth : 1;
}

// ---- declarations ----

static struct decl *new_decl(struct parser *p, enum type_kind kind, const char *source_name,
                             const char *c, const char *doc)
{
    struct decl *d = idl_alloc(p->u, sizeof *d);
    *d = (struct decl){
        .kind = kind, .name = source_name, .c = c, .doc = doc, .imported = p->imported, .depth = 1};
    claim(p->u, c);
    claim(p->u, idl_format(p->u, "%s_type", c));
    return d;
}

static void add_decl(struct unit *u, struct decl *d)
{
    *u->last_decl = d;
    u->last_decl = &d->next;
}

static void add_member(struct parser *p, struct decl *d, size_t *capacity, struct member m)
{
    for (size_t i = 0; i < d->count; i++) {
        if (!strcmp(d->member[i].name, m.name))
            idl_fail(p->u, "%s is there twice", m.name);
    }
    if (d->count == *capacity) {
        *capacity = *capacity ? *capacity * 2 : 8;
        struct member *more = idl_alloc(p->u, *capacity * sizeof *more);
        if (d->count)
            memcpy(more, d->member, d->count * sizeof *more);
        d->member = more;
    }
    d->member[d->count++] = m;
}

// Lays a struct out as C and the wire both do.
static void layout(struct parser *p, struct decl *d)
{
    d->align = 1;
    for (size_t i = 0; i < d->count; i++) {
        struct type *t = d->member[i].type;
        uint32_t align = align_of(t);
        d->size = (d->size + align - 1) / align * align + size_of(t);
        d->align = align > d->align ? align : d->align;
        d->handles += handles_of(t);
        if (depth_of(t) + 1 > d->depth)
            d->depth = depth_of(t) + 1;
        if (d->size > 4096)
            idl_fail(p->u, "%s is too large", d->c);
    }
    d->size = (d->size + d->align - 1) / d->align * d->align;
    if (d->depth > DEPTH)
        idl_fail(p->u, "types nested too deeply");
}

static void check_handles(struct parser *p, const struct type *t)
{
    if (t->kind == T_VECTOR) {
        check_handles(p, t->element);
        if (handles_of(t->element))
            idl_fail(p->u, "no handles in vectors");
    }
}

static void field(struct parser *p, struct decl *d, size_t *capacity)
{
    struct member m = {.name = field_name(p)};
    expect(p, ":");
    m.type = type(p, 0);
    check_handles(p, m.type);
    add_member(p, d, capacity, m);
}

// "(a: T, b: U)" as an anonymous struct, or null if empty.
static struct decl *parameters(struct parser *p, const char *c)
{
    expect(p, "(");
    if (accept(p, ")"))
        return nullptr;
    struct decl *d = new_decl(p, T_STRUCT, nullptr, c, "");
    size_t capacity = 0;
    do {
        if (at(p, ")"))
            break;
        field(p, d, &capacity);
    } while (accept(p, ","));
    expect(p, ")");
    layout(p, d);
    add_decl(p->u, d);
    return d;
}

static struct type *struct_type(struct unit *u, struct decl *d)
{
    struct type *t = idl_alloc(u, sizeof *t);
    *t = (struct type){.kind = T_STRUCT, .decl = d};
    return t;
}

static void enumeration(struct parser *p, struct decl *d)
{
    d->base = (struct type){.kind = T_INT, .bytes = 4};
    if (accept(p, ":")) {
        struct type *base = type(p, 0);
        if (base->kind != T_INT || base->optional || (d->kind == T_BITS && base->sign))
            idl_fail(p->u, "%s cannot be the base", "that");
        d->base = *base;
    }
    d->size = d->align = d->base.bytes;
    uint32_t bits = d->base.bytes * 8 - d->base.sign;
    uint64_t most = bits == 64 ? UINT64_MAX : (UINT64_C(1) << bits) - 1;
    expect(p, "{");
    size_t capacity = 0;
    uint64_t next = 1;
    while (!accept(p, "}")) {
        struct member m = {.name = field_name(p)};
        if (accept(p, "="))
            next = number(p);
        else if (d->kind == T_BITS)
            idl_fail(p->u, "a bit needs its value");
        if (next > most && !(d->base.sign && -next <= most + 1))
            idl_fail(p->u, "%s does not fit", m.name);
        m.value = next++;
        for (size_t i = 0; i < d->count; i++) {
            if (d->member[i].value == m.value)
                idl_fail(p->u, "%s repeats a value", m.name);
        }
        add_member(p, d, &capacity, m);
        claim(p->u, idl_format(p->u, "%s_%s", upper(p->u, d->c), upper(p->u, m.name)));
        if (!accept(p, ",")) {
            expect(p, "}");
            break;
        }
    }
    if (!d->count)
        idl_fail(p->u, "%s has no values", d->name);
}

static void structure(struct parser *p, struct decl *d)
{
    expect(p, "{");
    size_t capacity = 0;
    while (!accept(p, "}")) {
        field(p, d, &capacity);
        expect(p, ";");
    }
    if (!d->count)
        idl_fail(p->u, "%s is empty", d->name);
    layout(p, d);
}

static void choice(struct parser *p, struct decl *d)
{
    d->size = 16;
    d->align = 8;
    expect(p, "{");
    size_t capacity = 0;
    while (!accept(p, "}")) {
        struct member m = {.name = field_name(p)};
        if (!strcmp(m.name, "body") || !strcmp(m.name, "tag"))
            idl_fail(p->u, "a case cannot be called %s", m.name);
        claim(p->u, idl_format(p->u, "%s_%s", upper(p->u, d->c), upper(p->u, m.name)));
        if (accept(p, ":")) {
            struct type *t = type(p, 0);
            if (t->kind != T_STRUCT || t->optional)
                idl_fail(p->u, "a case is a struct");
            m.type = t;
        } else if (at(p, "(")) {
            struct decl *fields = parameters(p, idl_format(p->u, "%s_%s", d->c, m.name));
            if (fields)
                m.type = struct_type(p->u, fields);
        }
        expect(p, ";");
        if (m.type && handles_of(m.type))
            idl_fail(p->u, "no handles in unions");
        if (m.type && depth_of(m.type) + 1 > d->depth)
            d->depth = depth_of(m.type) + 1;
        add_member(p, d, &capacity, m);
    }
    if (!d->count)
        idl_fail(p->u, "%s is empty", d->name);
    if (d->depth > DEPTH)
        idl_fail(p->u, "types nested too deeply");
}

// ---- protocols ----

static void add_method(struct parser *p, struct protocol *protocol, size_t *capacity,
                       struct method m, bool composed)
{
    for (size_t i = 0; i < protocol->count; i++) {
        struct method *o = &protocol->method[i];
        if (composed && !strcmp(o->origin, m.origin))
            return; // composed twice by two routes: once
        if (!strcmp(o->name, m.name))
            idl_fail(p->u, "%s has two methods called %s", protocol->name, m.name);
        if (o->ordinal == m.ordinal)
            idl_fail(p->u, "%s and %s have one ordinal: rename one", o->origin, m.origin);
    }
    if (protocol->count == *capacity) {
        *capacity = *capacity ? *capacity * 2 : 8;
        struct method *more = idl_alloc(p->u, *capacity * sizeof *more);
        if (protocol->count)
            memcpy(more, protocol->method, protocol->count * sizeof *more);
        protocol->method = more;
    }
    protocol->method[protocol->count++] = m;
    if (protocol->imported)
        return;
    const char *c = idl_format(p->u, "%s_%s", protocol->prefix, m.name);
    claim(p->u, c);
    static const char *const more[] = {"invoke_", "start", "finish",    "respond",
                                       "fail",    "keep",  "responder", "encode"};
    for (size_t i = 0; i < sizeof more / sizeof *more; i++)
        claim(p->u, idl_format(p->u, "%s_%s", c, more[i]));
}

static void one_method(struct parser *p, struct protocol *protocol, size_t *capacity,
                       const char *doc, enum method_kind kind)
{
    struct method m = {.kind = kind, .doc = doc};
    m.name = field_name(p);
    m.origin = idl_format(p->u, "%s.%s.%s", p->u->library, protocol->name, m.name);
    uint64_t (*ordinal)(const char *) =
        p->u->options->ordinal ? p->u->options->ordinal : idl_ordinal;
    m.ordinal = ordinal(m.origin);
    const char *c = idl_format(p->u, "%s_%s", protocol->prefix, m.name);
    m.request = parameters(p, idl_format(p->u, "%s_%s", c, kind == M_EVENT ? "event" : "request"));
    if (kind == M_CALL && accept(p, "->"))
        m.reply = parameters(p, idl_format(p->u, "%s_reply", c));
    if (kind == M_CALL && accept(p, "error")) {
        const char *s = name(p);
        m.errors = find_decl(p->u, s);
        if (!m.errors || m.errors->kind != T_ENUM || !m.errors->base.sign ||
            m.errors->base.bytes != 4)
            idl_fail(p->u, "%s is not an i32 enum", s);
        for (size_t i = 0; i < m.errors->count; i++) {
            if ((int32_t)m.errors->member[i].value <= 0)
                idl_fail(p->u, "an error code is positive");
        }
    }
    expect(p, ";");
    uint32_t request = m.request ? m.request->handles : 0;
    uint32_t reply = m.reply ? m.reply->handles : 0;
    if (request > 3 || reply > 3)
        idl_fail(p->u, "%s carries more than 3 handles", m.name);
    if (kind == M_EVENT && request)
        idl_fail(p->u, "no handles in events");
    add_method(p, protocol, capacity, m, false);
}

static void protocol_body(struct parser *p, const char *doc)
{
    struct unit *u = p->u;
    struct protocol *protocol = idl_alloc(u, sizeof *protocol);
    protocol->name = name(p);
    if (find_protocol(u, protocol->name))
        idl_fail(u, "%s is there twice", protocol->name);
    const char *s = snake(u, protocol->name);
    protocol->prefix = strcmp(s, u->prefix) ? idl_format(u, "%s_%s", u->prefix, s) : u->prefix;
    protocol->full = idl_format(u, "%s.%s", u->library, protocol->name);
    protocol->imported = p->imported;
    protocol->doc = doc;
    if (!p->imported) {
        static const char *const more[] = {"protocol",   "methods",   "events",   "schema_hash",
                                           "server_ops", "event_ops", "dispatch", "event_dispatch"};
        for (size_t i = 0; i < sizeof more / sizeof *more; i++)
            claim(u, idl_format(u, "%s_%s", protocol->prefix, more[i]));
    }
    expect(p, "{");
    size_t capacity = 0;
    while (!accept(p, "}")) {
        const char *method_doc = doc_above(p, p->t.line);
        if (accept(p, "compose")) {
            const char *other = name(p);
            struct protocol *from = find_protocol(u, other);
            if (!from)
                idl_fail(u, "unknown protocol %s", other);
            for (size_t i = 0; i < from->count; i++)
                add_method(p, protocol, &capacity, from->method[i], true);
            expect(p, ";");
        } else if (accept(p, "call")) {
            one_method(p, protocol, &capacity, method_doc, M_CALL);
        } else if (accept(p, "oneway")) {
            one_method(p, protocol, &capacity, method_doc, M_ONEWAY);
        } else if (accept(p, "event")) {
            one_method(p, protocol, &capacity, method_doc, M_EVENT);
        } else {
            idl_fail(u, "expected call, oneway, event or compose");
        }
    }
    *u->last_protocol = protocol;
    u->last_protocol = &protocol->next;
}

// ---- files ----

static void import_file(struct parser *p)
{
    struct unit *u = p->u;
    const char *module = name(p);
    expect(p, "/");
    const char *file = name(p);
    const char *full = idl_format(u, "%s/%s", module, file);
    expect(p, ";");
    for (struct import *i = u->imports; i; i = i->next) {
        if (!strcmp(i->name, full)) {
            i->direct = i->direct || !p->imported;
            return;
        }
    }
    struct import *i = idl_alloc(u, sizeof *i);
    *i = (struct import){.name = full, .direct = !p->imported};
    *u->last_import = i;
    u->last_import = &i->next;
    size_t length = 0;
    char *source =
        u->options->import ? u->options->import(u->options->ctx, full, &length) : nullptr;
    if (!source)
        idl_fail(u, "cannot import %s", full);
    // Kept with the rest, so that a failure inside frees it.
    char *copy = idl_alloc(u, length + 1);
    memcpy(copy, source, length);
    free(source);
    if (++u->imports_deep > DEPTH)
        idl_fail(u, "imports nested too deeply");

    const char *path = u->path, *library = u->library, *prefix = u->prefix;
    u->path = idl_format(u, "%s.idl", full);
    idl_parse(u, copy, length, true);
    u->path = path;
    u->library = library;
    u->prefix = prefix;
    u->imports_deep--;
}

void idl_parse(struct unit *u, const char *source, size_t length, bool imported)
{
    struct parser p = {.u = u, .source = source, .length = length, .imported = imported};
    char *scratch = idl_alloc(u, length);
    pp_open(&p.lexer, source, length, scratch);
    advance(&p);

    const char *doc = doc_above(&p, p.t.line);
    expect(&p, "library");
    char library[NAME] = {};
    do {
        const char *part = name(&p);
        if (strlen(library) + strlen(part) + 2 > 64)
            idl_fail(u, "library name too long");
        if (*library)
            strcat(library, ".");
        strcat(library, part);
    } while (accept(&p, "."));
    expect(&p, ";");
    u->library = idl_format(u, "%s", library);
    char *prefix = idl_format(u, "%s", library);
    for (char *s = prefix; *s; s++) {
        if (*s == '.')
            *s = '_';
    }
    u->prefix = prefix;
    if (!imported)
        u->doc = doc;

    while (p.t.kind != PP_EOF) {
        const char *above = doc_above(&p, p.t.line);
        if (accept(&p, "import")) {
            import_file(&p);
        } else if (accept(&p, "const")) {
            struct constant *c = idl_alloc(u, sizeof *c);
            c->name = field_name(&p);
            c->c = idl_format(u, "%s_%s", upper(u, u->prefix), upper(u, c->name));
            claim(u, c->c);
            expect(&p, "=");
            c->value = number(&p);
            if (c->value > INT32_MAX)
                idl_fail(u, "a constant is at most 2^31 - 1");
            expect(&p, ";");
            c->imported = imported;
            *u->last_constant = c;
            u->last_constant = &c->next;
        } else if (accept(&p, "protocol")) {
            protocol_body(&p, above);
        } else {
            enum type_kind kind = T_STRUCT;
            if (accept(&p, "enum"))
                kind = T_ENUM;
            else if (accept(&p, "bits"))
                kind = T_BITS;
            else if (accept(&p, "union"))
                kind = T_UNION;
            else if (!accept(&p, "struct"))
                idl_fail(u, "expected a declaration");
            const char *s = name(&p);
            if (find_decl(u, s))
                idl_fail(u, "%s is there twice", s);
            struct decl *d =
                new_decl(&p, kind, s, idl_format(u, "%s_%s", u->prefix, snake(u, s)), above);
            if (kind == T_STRUCT)
                structure(&p, d);
            else if (kind == T_UNION) {
                claim(u, idl_format(u, "%s_tag", d->c));
                choice(&p, d);
            } else
                enumeration(&p, d);
            add_decl(u, d); // only now, so that it cannot hold itself
        }
    }
}
