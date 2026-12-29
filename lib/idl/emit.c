// SPDX-License-Identifier: BSD-2-Clause
// Writes the C header: types and their tables first, then each protocol's client
// stubs and server dispatch.
#include "internal.h"

void idl_print(struct unit *u, struct text *t, const char *format, ...)
{
    va_list ap;
    va_start(ap, format);
    int n = vsnprintf(nullptr, 0, format, ap);
    va_end(ap);
    if (t->length + (size_t)n + 1 > t->capacity) {
        size_t more = (t->capacity + (size_t)n + 1) * 2;
        char *data = realloc(t->data, more);
        if (!data)
            idl_fail(u, "out of memory");
        t->data = data;
        t->capacity = more;
    }
    va_start(ap, format);
    vsnprintf(t->data + t->length, (size_t)n + 1, format, ap);
    va_end(ap);
    t->length += (size_t)n;
}

struct writer {
    struct unit *u;
    struct text *out;
    const char **made; // vector and boxed types written already
    size_t made_count, made_capacity;
};

#define P(...) idl_print(w->u, w->out, __VA_ARGS__)

static bool boxed(const struct type *t)
{
    return t->optional && t->kind != T_STRING && t->kind != T_BYTES && t->kind != T_VECTOR &&
           t->kind != T_HANDLE;
}

// A name for a type within other names.
static const char *tag_name(struct writer *w, const struct type *t)
{
    struct unit *u = w->u;
    const char *s = nullptr;
    switch (t->kind) {
    case T_BOOL:
        s = "bool";
        break;
    case T_INT:
        s = idl_format(u, "%c%u", t->sign ? 'i' : 'u', t->bytes * 8);
        break;
    case T_STRING:
        s = "string";
        break;
    case T_BYTES:
        s = "bytes";
        break;
    case T_HANDLE:
        s = "handle";
        break;
    case T_VECTOR:
        s = idl_format(u, "%s_vector", tag_name(w, t->element));
        break;
    default: {
        size_t n = strlen(u->prefix);
        s = t->decl->c;
        if (!strncmp(s, u->prefix, n) && s[n] == '_')
            s += n + 1;
    }
    }
    return t->optional ? idl_format(u, "optional_%s", s) : s;
}

static const char *vector_name(struct writer *w, const struct type *t)
{
    return idl_format(w->u, "%s_%s_vector", w->u->prefix, tag_name(w, t->element));
}

// The C type of a field, with what follows it being its name.
static const char *c_type(struct writer *w, const struct type *t)
{
    struct unit *u = w->u;
    if (boxed(t)) {
        struct type inner = *t;
        inner.optional = false;
        const char *s = c_type(w, &inner);
        return idl_format(u, "const %s%s*", s, s[strlen(s) - 1] == '*' ? "" : " ");
    }
    switch (t->kind) {
    case T_BOOL:
        return "bool";
    case T_INT:
        return idl_format(u, "%sint%u_t", t->sign ? "" : "u", t->bytes * 8);
    case T_STRING:
        return "struct wire_string";
    case T_BYTES:
        return "struct wire_bytes";
    case T_HANDLE:
        return "struct wire_handle";
    case T_ENUM:
        return idl_format(u, "enum %s", t->decl->c);
    case T_BITS:
        return idl_format(u, "uint%u_t", t->decl->base.bytes * 8);
    case T_STRUCT:
    case T_UNION:
        return idl_format(u, "struct %s", t->decl->c);
    case T_VECTOR:
        return idl_format(u, "struct %s", vector_name(w, t));
    }
    return "void";
}

// "type name", with no space after a '*'.
static const char *declare(struct writer *w, const struct type *t, const char *name)
{
    const char *s = c_type(w, t);
    return idl_format(w->u, "%s%s%s", s, s[strlen(s) - 1] == '*' ? "" : " ", name);
}

// The expression that names a type's table.
static const char *table(struct writer *w, const struct type *t)
{
    struct unit *u = w->u;
    if (boxed(t)) {
        struct type inner = *t;
        inner.optional = false;
        return idl_format(u, "&%s_%s_boxed_type", u->prefix, tag_name(w, &inner));
    }
    const char *optional = t->optional ? "_optional" : "";
    switch (t->kind) {
    case T_BOOL:
        return "&wire_type_bool";
    case T_INT:
        return idl_format(u, "&wire_type_int%u", t->bytes * 8);
    case T_STRING:
        return idl_format(u, "&wire_type_string%s", optional);
    case T_BYTES:
        return idl_format(u, "&wire_type_bytes%s", optional);
    case T_HANDLE:
        return idl_format(u, "&wire_type_handle%s", optional);
    case T_VECTOR:
        return idl_format(u, "&%s%s_type", vector_name(w, t), optional);
    default:
        return idl_format(u, "&%s_type", t->decl->c);
    }
}

// True the first time a name is asked about.
static bool first(struct writer *w, const char *name)
{
    for (size_t i = 0; i < w->made_count; i++) {
        if (!strcmp(w->made[i], name))
            return false;
    }
    if (w->made_count == w->made_capacity) {
        w->made_capacity = w->made_capacity * 2 + 16;
        const char **more = idl_alloc(w->u, w->made_capacity * sizeof *more);
        if (w->made_count)
            memcpy(more, w->made, w->made_count * sizeof *more);
        w->made = more;
    }
    w->made[w->made_count++] = name;
    return true;
}

// Writes the vector and boxed types a field needs.
static void needs(struct writer *w, const struct type *t)
{
    if (boxed(t)) {
        struct type inner = *t;
        inner.optional = false;
        needs(w, &inner);
        const char *name = table(w, t) + 1;
        if (first(w, name))
            P("static const struct wire_type %s = {\n"
              "    .cls = WIRE_T_BOXED, .size = 8, .of = (const struct wire_type "
              "*const[]){%s}};\n\n",
              name, table(w, &inner));
        return;
    }
    if (t->kind != T_VECTOR)
        return;
    needs(w, t->element);
    const char *vector = vector_name(w, t);
    if (first(w, vector)) {
        const char *element = c_type(w, t->element);
        bool pointer = element[strlen(element) - 1] == '*';
        P("struct %s {\n    uint64_t count;\n    %s%s%s*data;\n};\n\n", vector,
          pointer ? "" : "const ", element, pointer ? "const " : " ");
    }
    const char *name = table(w, t) + 1;
    if (first(w, name))
        P("static const struct wire_type %s = {\n"
          "    .cls = WIRE_T_VECTOR, %s.size = 16,\n"
          "    .of = (const struct wire_type *const[]){%s}};\n\n",
          name, t->optional ? ".optional = true, " : "", table(w, t->element));
}

static void comment_at(struct writer *w, const char *indent, const char *doc)
{
    while (doc && *doc) {
        size_t n = strcspn(doc, "\n");
        P("%s//%s%.*s\n", indent, n ? " " : "", (int)n, doc);
        doc += n + (doc[n] == '\n');
    }
}

static void comment(struct writer *w, const char *doc)
{
    comment_at(w, "", doc);
}

static const char *upper(struct writer *w, const char *s)
{
    char *out = idl_format(w->u, "%s", s);
    for (char *o = out; *o; o++) {
        if (*o >= 'a' && *o <= 'z')
            *o = (char)(*o - 'a' + 'A');
    }
    return out;
}

static void declaration(struct writer *w, const struct decl *d)
{
    for (size_t i = 0; i < d->count; i++) {
        if (d->kind == T_STRUCT)
            needs(w, d->member[i].type);
    }
    comment(w, d->doc);
    const char *c = d->c, *up = upper(w, d->c);
    switch (d->kind) {
    case T_ENUM:
    case T_BITS: {
        uint64_t mask = 0;
        P("enum %s : %sint%u_t {\n", c, d->base.sign ? "" : "u", d->base.bytes * 8);
        for (size_t i = 0; i < d->count; i++) {
            uint64_t v = d->member[i].value;
            if (d->kind == T_BITS)
                P("    %s_%s = 0x%llx,\n", up, upper(w, d->member[i].name), (unsigned long long)v);
            else if (d->base.sign)
                P("    %s_%s = %lld,\n", up, upper(w, d->member[i].name), (long long)v);
            else
                P("    %s_%s = %llu,\n", up, upper(w, d->member[i].name), (unsigned long long)v);
            mask |= v;
        }
        P("};\n\n");
        uint64_t all = d->base.bytes == 8 ? UINT64_MAX : (UINT64_C(1) << d->base.bytes * 8) - 1;
        P("static const uint64_t %s_values[] = {", c);
        if (d->kind == T_BITS)
            P("0x%llxu", (unsigned long long)mask);
        for (size_t i = 0; d->kind == T_ENUM && i < d->count; i++)
            P("%s\n    %lluu", i ? "," : "", (unsigned long long)(d->member[i].value & all));
        P("};\n");
        P("static const struct wire_type %s_type = {\n"
          "    .cls = %s, .size = %u, .count = %zu, .values = %s_values};\n\n",
          c, d->kind == T_BITS ? "WIRE_T_BITS" : "WIRE_T_ENUM", d->size,
          d->kind == T_BITS ? (size_t)1 : d->count, c);
        break;
    }
    case T_STRUCT:
        P("struct %s {\n", c);
        for (size_t i = 0; i < d->count; i++)
            P("    %s;\n", declare(w, d->member[i].type, d->member[i].name));
        P("};\nstatic_assert(sizeof(struct %s) == %u);\n\n", c, d->size);
        P("static const struct wire_field %s_fields[] = {\n", c);
        for (size_t i = 0; i < d->count; i++)
            P("    {offsetof(struct %s, %s), %s},\n", c, d->member[i].name,
              table(w, d->member[i].type));
        P("};\nstatic const struct wire_type %s_type = {\n"
          "    .cls = WIRE_T_STRUCT, .size = %u, .count = %zu, .fields = %s_fields};\n\n",
          c, d->size, d->count, c);
        break;
    case T_UNION:
        P("enum %s_tag : uint64_t {\n", c);
        for (size_t i = 0; i < d->count; i++)
            P("    %s_%s = %zu,\n", up, upper(w, d->member[i].name), i + 1);
        P("};\n\nstruct %s {\n    uint64_t tag; // enum %s_tag\n    union {\n"
          "        const void *body;\n",
          c, c);
        for (size_t i = 0; i < d->count; i++) {
            if (d->member[i].type)
                P("        const struct %s *%s;\n", d->member[i].type->decl->c, d->member[i].name);
        }
        P("    };\n};\nstatic_assert(sizeof(struct %s) == 16);\n\n", c);
        P("static const struct wire_type %s_type = {\n"
          "    .cls = WIRE_T_UNION, .size = 16, .count = %zu,\n"
          "    .of = (const struct wire_type *const[]){\n",
          c, d->count);
        for (size_t i = 0; i < d->count; i++)
            P("        %s,\n", d->member[i].type ? table(w, d->member[i].type) : "nullptr");
        P("    }};\n\n");
        break;
    default:
        break;
    }
}

// ---- the schema hash ----

static void feed(struct sha256 *s, const char *text)
{
    sha256_update(s, text, strlen(text) + 1);
}

// Everything about a type that either end could disagree on.
static void describe(struct writer *w, struct sha256 *s, const struct type *t)
{
    if (!t) {
        feed(s, "-");
        return;
    }
    if (t->optional)
        feed(s, "?");
    switch (t->kind) {
    case T_VECTOR:
        feed(s, "vector");
        describe(w, s, t->element);
        break;
    case T_STRUCT:
    case T_UNION:
        feed(s, t->kind == T_STRUCT ? "{" : "(");
        for (size_t i = 0; i < t->decl->count; i++) {
            feed(s, t->decl->member[i].name);
            describe(w, s, t->decl->member[i].type);
        }
        feed(s, t->kind == T_STRUCT ? "}" : ")");
        break;
    case T_ENUM:
    case T_BITS:
        feed(s, t->kind == T_ENUM ? "enum" : "bits");
        describe(w, s, &t->decl->base);
        for (size_t i = 0; i < t->decl->count; i++) {
            feed(s, t->decl->member[i].name);
            feed(s, idl_format(w->u, "%llu", (unsigned long long)t->decl->member[i].value));
        }
        break;
    default:
        feed(s, tag_name(w, &(struct type){.kind = t->kind, .bytes = t->bytes, .sign = t->sign}));
    }
}

static void describe_decl(struct writer *w, struct sha256 *s, struct decl *d)
{
    if (!d) {
        feed(s, "-");
        return;
    }
    describe(w, s, &(struct type){.kind = d->kind, .decl = d});
}

static void schema_hash(struct writer *w, const struct protocol *p, uint8_t out[32])
{
    struct sha256 s;
    sha256_init(&s);
    // In ordinal order, so that moving a method changes nothing.
    uint64_t last = 0;
    for (size_t k = 0; k < p->count; k++) {
        const struct method *next = nullptr;
        for (size_t i = 0; i < p->count; i++) {
            const struct method *m = &p->method[i];
            if ((!k || m->ordinal > last) && (!next || m->ordinal < next->ordinal))
                next = m;
        }
        last = next->ordinal;
        feed(&s, next->kind == M_CALL ? "call" : next->kind == M_ONEWAY ? "oneway" : "event");
        feed(&s, idl_format(w->u, "%llx", (unsigned long long)next->ordinal));
        describe_decl(w, &s, next->request);
        describe_decl(w, &s, next->reply);
        describe_decl(w, &s, next->errors);
    }
    sha256_final(&s, out);
}

// ---- protocols ----

struct names {
    const char *c, *request, *reply; // c is "<protocol>_<method>"
};

static struct names names_of(struct writer *w, const struct protocol *p, const struct method *m)
{
    return (struct names){
        .c = idl_format(w->u, "%s_%s", p->prefix, m->name),
        .request = m->request ? m->request->c : nullptr,
        .reply = m->reply ? m->reply->c : nullptr,
    };
}

// The parameters that a request adds to a stub.
static const char *arguments(struct writer *w, const struct method *m)
{
    const char *s = "";
    if (m->request)
        s = idl_format(w->u, ",\n    const struct %s *request", m->request->c);
    if (m->request && m->request->handles)
        s = idl_format(w->u, "%s, struct wire_handles *handles", s);
    return s;
}

static const char *passed(const struct method *m)
{
    if (!m->request)
        return "nullptr, nullptr";
    return m->request->handles ? "request, handles" : "request, nullptr";
}

static void handler(struct writer *w, const struct protocol *p, const struct method *m)
{
    struct names n = names_of(w, p, m);
    comment_at(w, "    ", m->doc);
    P("    void (*%s)(void *ctx", m->name);
    if (m->request)
        P(",\n        const struct %s *%s", n.request, m->kind == M_EVENT ? "event" : "request");
    if (m->request && m->request->handles)
        P(",\n        struct wire_handles *handles");
    if (m->kind == M_CALL)
        P(",\n        struct %s_responder *responder", n.c);
    P(");\n");
}

static void thunk(struct writer *w, const struct protocol *p, const struct method *m)
{
    struct names n = names_of(w, p, m);
    P("static inline bool %s_invoke_(const void *ops, void *ctx, void *request,\n"
      "    struct wire_handles *handles, struct wire_responder *responder)\n{\n"
      "    const struct %s_%s_ops *o = ops;\n",
      n.c, p->prefix, m->kind == M_EVENT ? "event" : "server");
    P("    (void)request;\n    (void)handles;\n    (void)responder;\n");
    P("    if (!o->%s)\n        return false;\n    o->%s(ctx", m->name, m->name);
    if (m->request)
        P(", request");
    if (m->request && m->request->handles)
        P(", handles");
    if (m->kind == M_CALL)
        P(", (struct %s_responder *)responder", n.c);
    P(");\n    return true;\n}\n\n");
}

static void method_table(struct writer *w, const struct protocol *p, bool events)
{
    const char *what = events ? "events" : "methods";
    P("static const struct wire_method %s_%s[] = {\n", p->prefix, what);
    for (size_t i = 0; i < p->count; i++) {
        const struct method *m = &p->method[i];
        if ((m->kind == M_EVENT) != events)
            continue;
        struct names n = names_of(w, p, m);
        P("    {.ordinal = 0x%016llxu, // %s\n", (unsigned long long)m->ordinal, m->origin);
        if (m->request)
            P("     .request = &%s_type,\n", n.request);
        if (m->reply)
            P("     .reply = &%s_type,\n", n.reply);
        if (m->errors)
            P("     .errors = &%s_type,\n", m->errors->c);
        if (m->kind == M_ONEWAY)
            P("     .one_way = true,\n");
        P("     .invoke = %s_invoke_},\n", n.c);
    }
    P("};\n\n");
}

static void client_stubs(struct writer *w, const struct protocol *p, const struct method *m,
                         size_t at)
{
    struct names n = names_of(w, p, m);
    const char *args = arguments(w, m), *pass = passed(m);
    comment(w, m->doc);
    if (m->kind == M_ONEWAY) {
        P("static inline int32_t %s(struct wire_client *client%s,\n    uint64_t deadline)\n{\n"
          "    struct wire_message none = {};\n"
          "    return wire_call_sync(client, &%s_methods[%zu], %s, &none, nullptr, deadline);\n"
          "}\n\n",
          n.c, args, p->prefix, at, pass);
        return;
    }
    const char *out = m->reply ? idl_format(w->u, ", const struct %s **reply", n.reply) : "";
    P("static inline int32_t %s(struct wire_client *client%s,\n"
      "    struct wire_message *buffer%s, uint64_t deadline)\n{\n",
      n.c, args, out);
    if (m->reply)
        P("    const void *value;\n"
          "    int32_t result = wire_call_sync(client, &%s_methods[%zu], %s, buffer, &value,\n"
          "        deadline);\n    *reply = value;\n    return result;\n}\n\n",
          p->prefix, at, pass);
    else
        P("    return wire_call_sync(client, &%s_methods[%zu], %s, buffer, nullptr, deadline);\n"
          "}\n\n",
          p->prefix, at, pass);
    P("static inline int32_t %s_start(struct wire_client *client%s,\n"
      "    uint64_t deadline, struct wire_call *call)\n{\n"
      "    return wire_call_start(client, &%s_methods[%zu], %s, deadline, call);\n}\n\n",
      n.c, args, p->prefix, at, pass);
    P("static inline int32_t %s_finish(struct wire_client *client, struct wire_call *call,\n"
      "    struct wire_message *buffer%s)\n{\n",
      n.c, out);
    if (m->reply)
        P("    const void *value;\n"
          "    int32_t result = wire_call_finish(client, call, buffer, &value);\n"
          "    *reply = value;\n    return result;\n}\n\n");
    else
        P("    return wire_call_finish(client, call, buffer, nullptr);\n}\n\n");
}

static void server_stubs(struct writer *w, const struct protocol *p, const struct method *m)
{
    struct names n = names_of(w, p, m);
    bool handles = m->reply && m->reply->handles;
    P("static inline enum vx_status %s_respond(struct %s_responder *responder", n.c, n.c);
    if (m->reply)
        P(",\n    const struct %s *reply%s", n.reply,
          handles ? ", struct wire_handles *handles" : "");
    P(")\n{\n    return wire_respond(&responder->base, %s, %s);\n}\n\n",
      m->reply ? "reply" : "nullptr", handles ? "handles" : "nullptr");
    P("static inline enum vx_status %s_fail(struct %s_responder *responder, int32_t code)\n{\n"
      "    return wire_respond_error(&responder->base, code);\n}\n\n",
      n.c, n.c);
    P("static inline struct %s_responder %s_keep(struct %s_responder *responder)\n{\n"
      "    return (struct %s_responder){wire_responder_keep(&responder->base)};\n}\n\n",
      n.c, n.c, n.c, n.c);
}

static void protocol(struct writer *w, const struct protocol *p)
{
    uint8_t hash[32];
    schema_hash(w, p, hash);
    size_t methods = 0, events = 0;
    for (size_t i = 0; i < p->count; i++) {
        if (p->method[i].kind == M_EVENT)
            events++;
        else
            methods++;
    }
    const char *c = p->prefix;
    P("// ---- protocol %s ----\n\n", p->full);
    comment(w, p->doc);
    P("static const uint8_t %s_schema_hash[32] = {", c);
    for (int i = 0; i < 32; i++)
        P("%s0x%02x,", i % 8 ? " " : "\n    ", hash[i]);
    P("\n};\n\n");

    for (size_t i = 0; i < p->count; i++) {
        const struct method *m = &p->method[i];
        if (m->kind == M_CALL)
            P("struct %s_%s_responder {\n    struct wire_responder base;\n};\n", c, m->name);
    }
    if (methods) {
        P("\n// The server's methods. A call's handler answers through its responder or\n"
          "// keeps it; views and handles not taken go when the handler returns.\n"
          "struct %s_server_ops {\n",
          c);
        for (size_t i = 0; i < p->count; i++) {
            if (p->method[i].kind != M_EVENT)
                handler(w, p, &p->method[i]);
        }
        P("};\n\n");
    }
    if (events) {
        P("struct %s_event_ops {\n", c);
        for (size_t i = 0; i < p->count; i++) {
            if (p->method[i].kind == M_EVENT)
                handler(w, p, &p->method[i]);
        }
        P("};\n\n");
    }
    for (size_t i = 0; i < p->count; i++)
        thunk(w, p, &p->method[i]);
    if (methods)
        method_table(w, p, false);
    if (events)
        method_table(w, p, true);
    P("static const struct wire_protocol %s_protocol = {\n"
      "    .name = \"%s\", .schema_hash = %s_schema_hash,\n",
      c, p->full, c);
    if (methods)
        P("    .methods = %s_methods, .method_count = %zu,\n", c, methods);
    if (events)
        P("    .events = %s_events, .event_count = %zu,\n", c, events);
    P("};\n\n");

    size_t method = 0, event = 0;
    for (size_t i = 0; i < p->count; i++) {
        const struct method *m = &p->method[i];
        if (m->kind != M_EVENT) {
            client_stubs(w, p, m, method++);
            if (m->kind == M_CALL)
                server_stubs(w, p, m);
            continue;
        }
        struct names n = names_of(w, p, m);
        const char *arg =
            m->request ? idl_format(w->u, ",\n    const struct %s *event", n.request) : "";
        comment(w, m->doc);
        P("static inline enum wire_error %s_encode(struct wire_message *message%s)\n{\n"
          "    return wire_event_encode(message, &%s_events[%zu], %s);\n}\n\n",
          n.c, arg, c, event++, m->request ? "event" : "nullptr");
    }
    if (methods)
        P("static inline enum vx_status %s_dispatch(const struct %s_server_ops *ops, void *ctx,\n"
          "    struct wire_server *server, struct wire_return *to, struct wire_message *request)\n"
          "{\n    return wire_dispatch(&%s_protocol, ops, ctx, server, to, request);\n}\n\n",
          c, c, c);
    if (events)
        P("static inline enum vx_status %s_event_dispatch(const struct %s_event_ops *ops,\n"
          "    void *ctx, struct wire_message *message)\n"
          "{\n    return wire_event_dispatch(&%s_protocol, ops, ctx, message);\n}\n\n",
          c, c, c);
}

static void header(struct writer *w, const char *path)
{
    struct unit *u = w->u;
    P("// Generated from %s. Do not edit.\n// SPDX-License-Identifier: BSD-2-Clause\n"
      "#pragma once\n#include <wire/rpc.h>\n",
      path);
    for (const struct import *i = u->imports; i; i = i->next) {
        if (i->direct)
            P("#include <%s.h>\n", i->name);
    }
    P("\n");
    comment(w, u->doc);
    for (const struct constant *c = u->constants; c; c = c->next) {
        if (!c->imported)
            P("enum : int32_t { %s = %llu };\n", c->c, (unsigned long long)c->value);
    }
    P("\n");
    for (const struct decl *d = u->decls; d; d = d->next) {
        if (!d->imported)
            declaration(w, d);
    }
    for (const struct protocol *p = u->protocols; p; p = p->next) {
        if (!p->imported)
            protocol(w, p);
    }
}

bool idl_generate(const struct idl_options *options, const char *path, const char *source,
                  size_t length, struct idl_output *out, char error[static 256])
{
    static const struct idl_options none = {};
    *out = (struct idl_output){};
    // Off the stack: longjmp leaves it as it was.
    struct unit *u = calloc(1, sizeof *u);
    struct text *h = calloc(1, sizeof *h), *manual = calloc(1, sizeof *manual);
    error[0] = '\0';
    bool ok = false;
    if (!u || !h || !manual) {
        snprintf(error, 256, "%s: out of memory", path);
        goto done;
    }
    *u = (struct unit){.options = options ? options : &none, .path = path, .error = error};
    u->last_decl = &u->decls;
    u->last_protocol = &u->protocols;
    u->last_constant = &u->constants;
    u->last_import = &u->imports;
    if (!setjmp(u->fail)) {
        idl_parse(u, source, length, false);
        struct writer w = {.u = u, .out = h};
        header(&w, path);
        idl_manual(u, manual);
        out->header = h->data;
        out->manual = manual->data;
        snprintf(out->library, sizeof out->library, "%s", u->prefix);
        ok = true;
    }
done:
    if (!ok) {
        if (h)
            free(h->data);
        if (manual)
            free(manual->data);
    }
    free(h);
    free(manual);
    if (u) {
        for (size_t i = 0; i < u->blocks_count; i++)
            free(u->blocks[i]);
        free(u->blocks);
        free(u->names);
    }
    free(u);
    return ok;
}
