// SPDX-License-Identifier: BSD-2-Clause
// The namespace, its arenas, and the entry points.
#include "internal.h"

void *arena_take(struct arena *r, size_t n)
{
    if (n > r->size)
        return nullptr;
    n = (n + 15) & ~(size_t)15;
    if (n > r->size - r->used)
        return nullptr;
    void *p = r->base + r->used;
    r->used += n;
    memset(p, 0, n);
    return p;
}

struct aml_node *node_child(const struct aml_node *n, const char name[4])
{
    for (struct aml_node *c = n->child; c; c = c->sibling)
        if (!memcmp(c->name, name, 4))
            return c;
    return nullptr;
}

struct aml_node *node_add(struct aml *a, struct aml_node *parent, const char name[4],
                          enum node_kind kind, struct frame *f)
{
    if (a->nodes >= AML_NODES_MAX || parent->depth >= AML_SPACE_DEPTH)
        return nullptr;
    struct aml_node *n = arena_take(f && f->depth ? &a->temp : &a->keep, sizeof *n);
    if (!n)
        return nullptr;
    memcpy(n->name, name, 4);
    n->parent = parent;
    n->kind = kind;
    n->depth = (uint8_t)(parent->depth + 1);
    if (parent->last)
        parent->last->sibling = n;
    else
        parent->child = n;
    parent->last = n;
    if (f && f->depth) {
        // Gone when the call returns, and so not counted against the namespace.
        n->frame = f->depth;
        n->created_next = f->created;
        f->created = n;
    } else {
        a->nodes++;
    }
    return n;
}

void node_remove(struct aml_node *n)
{
    struct aml_node *parent = n->parent, *before = nullptr;
    for (struct aml_node *c = parent->child; c; before = c, c = c->sibling) {
        if (c != n)
            continue;
        if (before)
            before->sibling = n->sibling;
        else
            parent->child = n->sibling;
        if (parent->last == n)
            parent->last = before;
        return;
    }
}

struct aml_node *node_lookup(struct aml *a, struct aml_node *scope, const struct name *p,
                             unsigned count)
{
    struct aml_node *at = p->root ? a->root : scope;
    for (unsigned i = 0; i < p->parents; i++)
        if (!(at = at->parent))
            return nullptr;
    if (!p->root && !p->parents && p->count == 1 && count == 1) {
        for (; at; at = at->parent) {
            struct aml_node *n = node_child(at, (const char *)p->segs);
            if (n)
                return n;
        }
        return nullptr;
    }
    for (unsigned i = 0; at && i < count; i++)
        at = node_child(at, (const char *)p->segs + 4 * i);
    return at;
}

struct aml *aml_new(const struct aml_host *host, void *arena, size_t arena_size, void *scratch,
                    size_t scratch_size)
{
    struct arena keep = {.base = arena, .size = arena_size};
    struct aml *a = arena_take(&keep, sizeof *a);
    if (!a)
        return nullptr;
    a->host = *host;
    a->keep = keep;
    a->temp = (struct arena){.base = scratch, .size = scratch_size};
    a->width = 8;
    a->root = arena_take(&a->keep, sizeof *a->root);
    if (!a->root)
        return nullptr;
    memcpy(a->root->name, "\\___", 4);
    static const char scopes[][5] = {"_SB_", "_GPE", "_PR_", "_SI_", "_TZ_"};
    for (unsigned i = 0; i < 5; i++)
        if (!node_add(a, a->root, scopes[i], NODE_SCOPE, nullptr))
            return nullptr;
    struct aml_node *os = node_add(a, a->root, "_OS_", NODE_NAME, nullptr);
    struct aml_node *rev = node_add(a, a->root, "_REV", NODE_NAME, nullptr);
    struct aml_node *osi = node_add(a, a->root, "_OSI", NODE_OSI, nullptr);
    struct aml_node *gl = node_add(a, a->root, "_GL_", NODE_MUTEX, nullptr);
    static const char name[] = "Microsoft Windows NT";
    if (!os || !rev || !osi || !gl ||
        value_bytes(a, &a->keep, AML_STRING, sizeof name - 1, &os->u.value) != AML_OK)
        return nullptr;
    memcpy(os->u.value.u.bytes, name, sizeof name - 1);
    rev->u.value = integer(2);
    return a;
}

enum aml_error aml_load(struct aml *a, const uint8_t *table, size_t length)
{
    if (!table || length < 36)
        return AML_MALFORMED;
    uint32_t said = (uint32_t)table[4] | (uint32_t)table[5] << 8 | (uint32_t)table[6] << 16 |
                    (uint32_t)table[7] << 24;
    if (said < 36 || said > length)
        return AML_MALFORMED;
    // The DSDT's revision sets the width of every table's integers.
    if (!memcmp(table, "DSDT", 4))
        a->width = table[8] < 2 ? 4 : 8;
    a->temp.used = 0;
    a->steps = 0;
    a->loading = true;
    enum aml_error error = exec_table(a, table + 36, table + said);
    a->loading = false;
    return error;
}

enum aml_error aml_first_skip(const struct aml *a)
{
    return a->first_skip;
}

struct aml_node *aml_root(struct aml *a)
{
    return a->root;
}

struct aml_node *aml_child(struct aml_node *n, struct aml_node *after)
{
    return after ? after->sibling : n->child;
}

struct aml_node *aml_parent(struct aml_node *n)
{
    return n->parent;
}

struct aml_node *aml_find(struct aml *a, struct aml_node *scope, const char *path)
{
    struct aml_node *at = scope ? scope : a->root;
    if (*path == '\\') {
        at = a->root;
        path++;
    }
    while (at && *path) {
        char seg[4] = {'_', '_', '_', '_'};
        unsigned i = 0;
        for (; *path && *path != '.'; path++, i++) {
            if (i == 4)
                return nullptr;
            seg[i] = *path;
        }
        at = node_child(at, seg);
        if (*path == '.')
            path++;
    }
    return at;
}

struct aml_node *aml_resolve(struct aml *a, const struct aml_value *path)
{
    if (path->type != AML_PATH)
        return nullptr;
    const struct aml_path *p = path->u.path;
    const struct name name = {p->root, p->parents, p->count, p->seg};
    return node_lookup(a, p->scope, &name, p->count);
}

void aml_name(const struct aml_node *n, char out[5])
{
    memcpy(out, n->name, 4);
    out[4] = 0;
}

bool aml_node_path(const struct aml_node *n, char *out, size_t size)
{
    const struct aml_node *chain[AML_SPACE_DEPTH];
    unsigned depth = 0;
    for (; n->parent && depth < AML_SPACE_DEPTH; n = n->parent)
        chain[depth++] = n;
    size_t at = 0;
    if (size < 2)
        return false;
    out[at++] = '\\';
    while (depth--) {
        // A segment's trailing underscores are padding.
        unsigned length = 4;
        while (length > 1 && chain[depth]->name[length - 1] == '_')
            length--;
        if (at + length + 2 > size)
            return false;
        memcpy(out + at, chain[depth]->name, length);
        at += length;
        if (depth)
            out[at++] = '.';
    }
    out[at] = 0;
    return true;
}

bool aml_is_device(const struct aml_node *n)
{
    return n->kind == NODE_DEVICE;
}

bool aml_skipped_under(const struct aml *a, const struct aml_node *n)
{
    (void)a;
    // Inside n, and on the way to it.
    for (const struct aml_node *up = n->parent; up; up = up->parent)
        if (up->skipped)
            return true;
    const struct aml_node *at = n;
    while (at) {
        if (at->skipped)
            return true;
        if (at->child) {
            at = at->child;
            continue;
        }
        while (at != n && !at->sibling)
            at = at->parent;
        at = at == n ? nullptr : at->sibling;
    }
    return false;
}

enum aml_error aml_eval(struct aml *a, struct aml_node *n, const struct aml_value *args,
                        unsigned nargs, struct aml_value *out)
{
    *out = (struct aml_value){};
    if (a->run_steps >= AML_STEPS_RUN)
        return AML_LIMIT;
    a->temp.used = 0;
    a->steps = 0;
    a->nesting = a->calls = 0;
    if (n->kind == NODE_METHOD || n->kind == NODE_OSI)
        return exec_call(a, n, args, nargs, out);
    return node_value(a, n, out);
}
