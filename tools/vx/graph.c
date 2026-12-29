// SPDX-License-Identifier: BSD-2-Clause
// Modules, their dependencies and their interface hashes.
#include <dirent.h>
#include <sys/stat.h>
#include <ifhash/ifhash.h>
#include "vx.h"

static void find_modules(struct graph *g, const char *dir)
{
    char *path = *dir ? fmt("%s/module", dir) : fmt("module");
    size_t size;
    char *text = read_file(path, &size);
    if (text) {
        if (size > 64 * 1024)
            die("%s: too large", path);
        if (g->n == 512)
            die("%s: too many modules", path);
        struct module *m = xalloc(sizeof *m);
        unsigned line;
        const char *error = mod_parse(&m->mod, text, &line);
        if (error)
            die("%s:%u: %s", path, line, error);
        m->dir = fmt("%s", dir);
        g->m[g->n++] = m;
    }

    struct list names = {};
    DIR *d = opendir(*dir ? dir : ".");
    if (!d)
        die("cannot open %s", dir);
    for (struct dirent *e; (e = readdir(d));) {
        if (e->d_name[0] == '.' ||
            (!*dir && (!strcmp(e->d_name, "build") || !strcmp(e->d_name, "docs"))))
            continue;
        char *sub = *dir ? fmt("%s/%s", dir, e->d_name) : fmt("%s", e->d_name);
        struct stat s;
        if (!lstat(sub, &s) && S_ISDIR(s.st_mode))
            push(&names, sub);
    }
    closedir(d);
    sort_list(&names);
    for (size_t i = 0; i < names.n; i++)
        find_modules(g, names.v[i]);
}

// Depth-first: fills order and depth, and stops at a cycle.
static void visit(struct graph *g, struct module *m, size_t *at)
{
    if (m->mark == 2)
        return;
    if (m->mark == 1)
        die("%s/module: dependency cycle through %s", m->dir, m->mod.name);
    m->mark = 1;
    for (size_t i = 0; i < m->mod.dep_count; i++) {
        struct module *d = m->deps[i];
        visit(g, d, at);
        if (d->depth + 1 > m->depth)
            m->depth = d->depth + 1;
    }
    m->mark = 2;
    g->order[(*at)++] = m;
}

void load_graph(struct graph *g)
{
    find_modules(g, "");
    for (size_t i = 0; i < g->n; i++) {
        struct module *m = g->m[i];
        for (size_t j = 0; j < i; j++) {
            if (!strcmp(g->m[j]->mod.name, m->mod.name))
                die("%s/module: %s is also in %s", m->dir, m->mod.name, g->m[j]->dir);
        }
    }
    for (size_t i = 0; i < g->n; i++) {
        struct module *m = g->m[i];
        for (size_t k = 0; k < m->mod.dep_count; k++) {
            for (size_t j = 0; j < g->n; j++) {
                if (!strcmp(g->m[j]->mod.name, m->mod.deps[k]))
                    m->deps[k] = g->m[j];
            }
            struct module *d = m->deps[k];
            if (!d)
                die("%s/module: unknown dependency %s", m->dir, m->mod.deps[k]);
            if (d->mod.kind != MOD_LIB && d->mod.kind != MOD_SHLIB)
                die("%s/module: %s cannot be depended on", m->dir, d->mod.name);
            // A dependency must be built wherever its user is.
            // Any lib builds for the host, so that one is not asked for.
            if ((m->mod.envs & ~d->mod.envs & ~(unsigned)ENV_HOST) ||
                (m->mod.arches & ~d->mod.arches))
                die("%s/module: %s is not built for every target of %s", m->dir, d->mod.name,
                    m->mod.name);
        }
    }
    for (size_t i = 0; i < g->n; i++) {
        struct mod *m = &g->m[i]->mod;
        for (size_t k = 0; k < m->provides_count + m->requires_count; k++) {
            const char *name =
                k < m->provides_count ? m->provides[k] : m->requires[k - m->provides_count];
            size_t j = 0;
            while (j < m->dep_count && strcmp(m->deps[j], name))
                j++;
            if (j == m->dep_count)
                die("%s/module: %s is not among its deps", g->m[i]->dir, name);
        }
    }
    size_t at = 0;
    for (size_t i = 0; i < g->n; i++)
        visit(g, g->m[i], &at);
}

static void mark_closure(struct module *m, struct module **seen, size_t *n)
{
    for (size_t i = 0; i < *n; i++) {
        if (seen[i] == m)
            return;
    }
    for (size_t i = 0; i < m->mod.dep_count; i++)
        mark_closure(m->deps[i], seen, n);
    seen[(*n)++] = m;
}

size_t closure(struct module *m, struct module **out)
{
    size_t n = 0;
    mark_closure(m, out, &n);
    for (size_t i = 0; i < n / 2; i++) {
        struct module *t = out[i];
        out[i] = out[n - 1 - i];
        out[n - 1 - i] = t;
    }
    return n;
}

struct includes {
    struct module *module;
    const char *file; // the header being hashed
    bool used[MOD_DEPS];
};

static void note_include(void *ctx, const char *name, size_t length, bool quoted)
{
    static const char *const compiler[] = {
        "float.h",  "iso646.h",  "limits.h",    "stdalign.h", "stdarg.h", "stdatomic.h",
        "stdbit.h", "stdbool.h", "stdckdint.h", "stddef.h",   "stdint.h", "stdnoreturn.h"};
    struct includes *in = ctx;
    struct module *m = in->module;
    char *path = fmt("%.*s", (int)length, name);
    if (quoted) {
        const char *slash = strrchr(in->file, '/');
        int above = slash ? (int)(slash - in->file + 1) : 0;
        if (!strstr(path, "..") && exists(fmt("%s/include/%.*s%s", m->dir, above, in->file, path)))
            return;
    } else {
        for (size_t i = 0; i < sizeof compiler / sizeof *compiler; i++) {
            if (!strcmp(path, compiler[i]))
                return;
        }
        size_t first = strcspn(path, "/");
        if (path[first] && !strncmp(path, m->mod.name, first) && !m->mod.name[first])
            return;
        for (size_t i = 0; path[first] && i < m->mod.dep_count; i++) {
            const char *dep = m->deps[i]->mod.name;
            if (!strncmp(path, dep, first) && !dep[first]) {
                in->used[i] = true;
                return;
            }
        }
    }
    die("%s/include/%s: a public header may not include %s", m->dir, in->file, path);
}

const uint8_t *interface_hash(struct module *m)
{
    if (m->hashed)
        return m->hash;
    struct sha256 s;
    sha256_init(&s);
    struct includes in = {.module = m};
    struct list headers = {};
    find_files(&headers, fmt("%s/include", m->dir), "");
    for (size_t i = 0; i < headers.n; i++) {
        size_t size;
        char *source = read_file(fmt("%s/include/%s", m->dir, headers.v[i]), &size);
        if (!source || size > 1 << 20)
            die("%s/include/%s: cannot hash", m->dir, headers.v[i]);
        char *scratch = xalloc(size);
        in.file = headers.v[i];
        ifhash_header(&s, headers.v[i], source, size, scratch, note_include, &in);
        free(scratch);
        free(source);
    }
    // What vx generates is public too: the interface files stand for it, and for
    // the dependencies' files that they may import.
    for (size_t i = 0; i < m->mod.interface_count; i++) {
        size_t size;
        char *source = read_file(fmt("%s/%s", m->dir, m->mod.interfaces[i]), &size);
        if (!source || size > 1 << 20)
            die("%s/%s: cannot hash", m->dir, m->mod.interfaces[i]);
        char *scratch = xalloc(size);
        ifhash_header(&s, m->mod.interfaces[i], source, size, scratch, nullptr, nullptr);
        free(scratch);
        free(source);
    }
    for (size_t i = 0; m->mod.interface_count && i < m->mod.dep_count; i++)
        in.used[i] = in.used[i] || m->deps[i]->mod.interface_count;
    // In name order.
    const char *last = "";
    for (;;) {
        struct module *next = nullptr;
        for (size_t i = 0; i < m->mod.dep_count; i++) {
            struct module *d = m->deps[i];
            if (in.used[i] && strcmp(d->mod.name, last) > 0 &&
                (!next || strcmp(d->mod.name, next->mod.name) < 0))
                next = d;
        }
        if (!next)
            break;
        ifhash_dependency(&s, next->mod.name, interface_hash(next));
        last = next->mod.name;
    }
    sha256_final(&s, m->hash);
    m->hashed = true;
    return m->hash;
}
