// SPDX-License-Identifier: BSD-2-Clause
// The checks of a whole set, the start order, and what a volume app may ask.
#include <rt/string.h>
#include <rt/format.h>
#include <manifest/manifest.h>

static bool is(const char *a, const char *b)
{
    return !strcmp(a, b);
}

static bool among(const char *name, const char *const *list, unsigned count)
{
    for (unsigned i = 0; i < count; i++) {
        if (is(list[i], name))
            return true;
    }
    return false;
}

int manifest_set_find(const struct manifest *const *m, size_t n, const char *service)
{
    for (size_t i = 0; i < n; i++) {
        if (is(m[i]->service, service))
            return (int)i;
    }
    return -1;
}

struct set {
    const struct manifest *const *m;
    size_t n;
    const struct manifest_world *world;
    uint16_t *order;
    struct manifest_error *error;
    size_t ordered;
    // 0 not seen, 1 on the path being walked, 2 in the order.
    uint8_t state[MANIFEST_SET_MAX];
    uint16_t path[MANIFEST_SET_MAX];
    unsigned depth;
};

#define FAIL(s, m, line, ...) manifest_fail((s)->error, (m)->file, line, __VA_ARGS__)

static bool wires(struct set *s, const struct manifest *m)
{
    for (unsigned i = 0; i < m->wire_count; i++) {
        const struct manifest_wire *w = &m->wires[i];
        if (among(w->service, s->world->builtins, s->world->builtin_count))
            continue;
        int at = manifest_set_find(s->m, s->n, w->service);
        if (at < 0) {
            if (w->flags & MANIFEST_OPTIONAL)
                continue;
            return FAIL(s, m, w->line, "no service '%s'", w->service);
        }
        const struct manifest *t = s->m[at];
        if (!t->exports)
            return FAIL(s, m, w->line, "service '%s' exports nothing", w->service);
        // Nothing waits at boot on what only a command starts.
        if (t->app)
            return FAIL(s, m, w->line, "service '%s' is an app", w->service);
    }
    for (unsigned i = 0; i < m->grant_count; i++) {
        const struct manifest_grant *g = &m->grants[i];
        const struct manifest_wire *w = nullptr;
        for (unsigned k = 0; k < m->wire_count && !w; k++) {
            if (is(m->wires[k].service, g->service))
                w = &m->wires[k];
        }
        if (!w)
            return FAIL(s, m, g->line, "'grant %s' with no 'use' or 'mount' of it", g->service);
        int at = manifest_set_find(s->m, s->n, g->service);
        if (at < 0 && (w->flags & MANIFEST_OPTIONAL) &&
            !among(g->service, s->world->builtins, s->world->builtin_count))
            continue;
        if (at < 0 || !s->m[at]->per_client)
            return FAIL(s, m, g->line, "service '%s' is not per-client", g->service);
        // All the words a service is granted travel in one record.
        size_t bytes = 0;
        for (unsigned k = 0; k <= i; k++) {
            const struct manifest_grant *other = &m->grants[k];
            for (unsigned w2 = 0; is(other->service, g->service) && w2 < other->count; w2++)
                bytes += strlen(m->words[other->first + w2]) + 1;
        }
        if (bytes > MANIFEST_GRANT_BYTES_MAX)
            return FAIL(s, m, g->line, "too many 'grant' words for '%s'", g->service);
    }
    return true;
}

// The cycle that closes at `to`, from where the path first met it.
static bool cycle(struct set *s, const struct manifest *m, unsigned line, uint16_t to)
{
    char text[128];
    size_t used = 0;
    unsigned from = 0;
    while (from < s->depth && s->path[from] != to)
        from++;
    for (unsigned i = from; i < s->depth && used < sizeof text; i++)
        used += vx_snprintf(text + used, sizeof text - used, "%s -> ", s->m[s->path[i]]->service);
    if (used < sizeof text)
        vx_snprintf(text + used, sizeof text - used, "%s", s->m[to]->service);
    return FAIL(s, m, line, "services depend on each other: %s", text);
}

static bool visit(struct set *s, uint16_t at)
{
    if (s->state[at] == 2)
        return true;
    s->state[at] = 1;
    s->path[s->depth++] = at;
    const struct manifest *m = s->m[at];
    for (unsigned i = 0; i < m->wire_count; i++) {
        int to = manifest_set_find(s->m, s->n, m->wires[i].service);
        if (to < 0)
            continue;
        if (s->state[to] == 1)
            return cycle(s, m, m->wires[i].line, (uint16_t)to);
        if (!visit(s, (uint16_t)to))
            return false;
    }
    s->depth--;
    s->state[at] = 2;
    s->order[s->ordered++] = at;
    return true;
}

bool manifest_set_check(const struct manifest *const *m, size_t n,
                        const struct manifest_world *world, uint16_t *order,
                        struct manifest_error *error)
{
    struct set s = {.m = m, .n = n, .world = world, .order = order, .error = error};
    if (n > MANIFEST_SET_MAX)
        return FAIL(&s, m[MANIFEST_SET_MAX], 1, "more than %u manifests", MANIFEST_SET_MAX);
    const struct manifest *hardware = nullptr;
    const struct manifest *node[MANIFEST_RES_COUNT] = {};
    for (size_t i = 0; i < n; i++) {
        const struct manifest *a = m[i];
        int first = manifest_set_find(m, i, a->service);
        if (first >= 0)
            return FAIL(&s, a, a->service_line, "service '%s' is also defined at %s:%u", a->service,
                        m[first]->file, m[first]->service_line);
        if (among(a->service, world->builtins, world->builtin_count))
            return FAIL(&s, a, a->service_line, "'%s' is the launcher's own", a->service);
        if (world->programs && !among(a->program, world->programs, world->program_count))
            return FAIL(&s, a, a->program_line, "no program '%s'", a->program);
        if (manifest_has(a, MANIFEST_RES_MMIO)) {
            if (hardware)
                return FAIL(&s, a, a->resource_line[MANIFEST_RES_MMIO],
                            "'resource mmio' is already '%s''s", hardware->service);
            hardware = a;
        }
        static const enum manifest_resource files[] = {
            MANIFEST_RES_NODE_KEY, MANIFEST_RES_NODE_TRUST, MANIFEST_RES_NODE_NET};
        for (unsigned f = 0; f < sizeof files / sizeof *files; f++) {
            enum manifest_resource r = files[f];
            if (!manifest_has(a, r))
                continue;
            if (node[r])
                return FAIL(&s, a, a->resource_line[r], "'resource %s' is already '%s''s",
                            manifest_resource_name(r), node[r]->service);
            node[r] = a;
        }
    }
    // Names are all different from here on.
    for (size_t i = 0; i < n; i++) {
        if (!wires(&s, m[i]))
            return false;
    }
    for (int pass = 0; pass < 4; pass++) {
        for (size_t i = 0; i < n; i++) {
            bool now = pass == 0   ? m[i]->early
                       : pass == 1 ? among(m[i]->service, world->remote, world->remote_count)
                       : pass == 2 ? !m[i]->app
                                   : true;
            if (now && !visit(&s, (uint16_t)i))
                return false;
        }
    }
    return true;
}

bool manifest_check_app(const struct manifest *m, const char *name, const char *const *granted,
                        unsigned granted_count, struct manifest_error *error)
{
#define REFUSE(line, what)                                                                         \
    return manifest_fail(error, m->file, line, "%s isn't allowed in an app on the volume", what)
    if (!is(m->service, name))
        return manifest_fail(error, m->file, m->service_line,
                             "service '%s' in the directory of app '%s'", m->service, name);
    if (!m->app)
        return manifest_fail(error, m->file, m->service_line, "an app on the volume needs 'app'");
    for (const char *p = m->program; *p; p++) {
        if (*p == '/')
            return manifest_fail(error, m->file, m->program_line, "bad program name '%s'",
                                 m->program);
    }
    for (unsigned r = 0; r < MANIFEST_RES_COUNT; r++) {
        if (manifest_has(m, (enum manifest_resource)r))
            REFUSE(m->resource_line[r], "'resource'");
    }
    if (m->group)
        REFUSE(m->group_line, "'group'");
    if (m->early)
        REFUSE(m->early_line, "'early'");
    if (m->push)
        REFUSE(m->push_line, "'push'");
    if (m->priority >= 0)
        REFUSE(m->priority_line, "'priority'");
    if (m->shutdown_file)
        REFUSE(m->shutdown_line, "'shutdown'");
    // 'until' with 'app' is already refused.
    for (unsigned i = 0; i < m->wire_count; i++) {
        const struct manifest_wire *w = &m->wires[i];
        if (!is(w->service, "env") && !among(w->service, granted, granted_count))
            return manifest_fail(error, m->file, w->line,
                                 "service '%s' isn't granted to this app (its install record)",
                                 w->service);
    }
    return true;
#undef REFUSE
}
