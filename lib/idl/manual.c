// SPDX-License-Identifier: BSD-2-Clause
// Writes the manual page, in the format of system §14.
#include "internal.h"

#define P(...) idl_print(u, out, __VA_ARGS__)

void idl_spell(struct unit *u, struct text *out, const struct type *t)
{
    static const char *const names[] = {
        [T_BOOL] = "bool", [T_STRING] = "string", [T_BYTES] = "bytes", [T_HANDLE] = "handle"};
    switch (t->kind) {
    case T_INT:
        P("%c%u", t->sign ? 'i' : 'u', t->bytes * 8);
        break;
    case T_VECTOR:
        P("vector<");
        idl_spell(u, out, t->element);
        P(">");
        break;
    case T_ENUM:
    case T_BITS:
    case T_STRUCT:
    case T_UNION:
        P("%s", t->decl->name);
        break;
    default:
        P("%s", names[t->kind]);
    }
    if (t->optional)
        P("?");
}

// "(a: T, b: U)", a parameter a line if they do not fit in one. `used` is what
// the line already holds.
static void list(struct unit *u, struct text *out, const struct decl *d, size_t used)
{
    struct text one = {};
    for (size_t i = 0; d && i < d->count; i++) {
        idl_print(u, &one, "%s%s: ", i ? ", " : "", d->member[i].name);
        idl_spell(u, &one, d->member[i].type);
    }
    bool fits = used + one.length + 2 <= 80;
    P("(");
    if (fits && one.length) {
        P("%s", one.data);
    } else {
        for (size_t i = 0; d && i < d->count; i++) {
            P("\n    %s: ", d->member[i].name);
            idl_spell(u, out, d->member[i].type);
            P(",");
        }
        if (d && d->count)
            P("\n");
    }
    free(one.data);
    P(")");
}

// Doc comments are prose: a line that would start a block of the page is indented
// out of its way.
static void prose(struct unit *u, struct text *out, const char *doc)
{
    bool any = false;
    while (doc && *doc) {
        size_t n = strcspn(doc, "\n");
        bool block = *doc == '#' || *doc == '-' || *doc == ':' || *doc == '|' || *doc == '@' ||
                     !strncmp(doc, "```", 3);
        P("%s%.*s\n", block ? "\\" : "", (int)n, doc);
        doc += n + (doc[n] == '\n');
        any = true;
    }
    if (any)
        P("\n");
}

static void type_entry(struct unit *u, struct text *out, const struct decl *d)
{
    P("## %s\n\n", d->name);
    prose(u, out, d->doc);
    P("```\n");
    static const char *const words[] = {
        [T_ENUM] = "enum", [T_BITS] = "bits", [T_STRUCT] = "struct", [T_UNION] = "union"};
    P("%s %s", words[d->kind], d->name);
    if (d->kind == T_ENUM || d->kind == T_BITS) {
        P(" : ");
        idl_spell(u, out, &d->base);
    }
    P(" {\n");
    for (size_t i = 0; i < d->count; i++) {
        const struct member *m = &d->member[i];
        switch (d->kind) {
        case T_ENUM:
            P("    %s = %lld,\n", m->name, (long long)m->value);
            break;
        case T_BITS:
            P("    %s = 0x%llx,\n", m->name, (unsigned long long)m->value);
            break;
        case T_STRUCT:
            P("    %s: ", m->name);
            idl_spell(u, out, m->type);
            P(";\n");
            break;
        default:
            P("    %s", m->name);
            if (m->type && m->type->decl->name) {
                P(": %s", m->type->decl->name);
            } else if (m->type) {
                list(u, out, m->type->decl, strlen(m->name) + 4);
            }
            P(";\n");
        }
    }
    P("}\n```\n\n");
}

void idl_manual(struct unit *u, struct text *out)
{
    P("@guide 1\npage %s 6\nsummary the %s protocol\nsrc %s\nlang c\n\n", u->prefix, u->library,
      u->path);
    prose(u, out, u->doc);
    if (u->constants) {
        P("# Constants\n\n```\n");
        for (const struct constant *c = u->constants; c; c = c->next) {
            if (!c->imported)
                P("const %s = %llu;\n", c->name, (unsigned long long)c->value);
        }
        P("```\n\n");
    }
    for (const struct protocol *p = u->protocols; p; p = p->next) {
        if (p->imported)
            continue;
        P("# Protocol %s\n\n", p->name);
        prose(u, out, p->doc);
        for (size_t i = 0; i < p->count; i++) {
            const struct method *m = &p->method[i];
            const char *kind = m->kind == M_CALL     ? "call"
                               : m->kind == M_ONEWAY ? "oneway"
                                                     : "event";
            P("## %s\n\n", m->name);
            P("```\n%s %s", kind, m->name);
            list(u, out, m->request, strlen(kind) + strlen(m->name) + 1);
            if (m->reply) {
                P("\n    -> ");
                list(u, out, m->reply, 7);
            }
            if (m->errors)
                P("\n    error %s", m->errors->name);
            P("\n```\n\n");
            prose(u, out, m->doc);
        }
    }
    bool any = false;
    for (const struct decl *d = u->decls; d; d = d->next) {
        if (d->imported || !d->name)
            continue;
        if (!any)
            P("# Types\n\n");
        any = true;
        type_entry(u, out, d);
    }
}
