// SPDX-License-Identifier: BSD-2-Clause
#include <stdarg.h>
#include <rt/string.h>
#include <rt/format.h>
#include <textrec/textrec.h>
#include <manifest/manifest.h>

// One more word than any line may hold, so that a long line is seen.
#define LINE_WORDS 64

bool manifest_fail(struct manifest_error *error, const char *file, unsigned line, const char *fmt,
                   ...)
{
    va_list ap;
    va_start(ap, fmt);
    error->file = file;
    error->line = line;
    vx_vsnprintf(error->message, sizeof error->message, fmt, ap);
    va_end(ap);
    return false;
}

static const char *const resource_names[MANIFEST_RES_COUNT] = {
    [MANIFEST_RES_MMIO] = "mmio",
    [MANIFEST_RES_IOMMU] = "iommu",
    [MANIFEST_RES_MSI] = "msi",
    [MANIFEST_RES_POWER] = "power",
    [MANIFEST_RES_CLOCK] = "clock",
    [MANIFEST_RES_PROFILE] = "profile",
    [MANIFEST_RES_GPUPRIORITY] = "gpupriority",
    [MANIFEST_RES_CPUCONTROL] = "cpucontrol",
    [MANIFEST_RES_PRESSURE] = "pressure",
    [MANIFEST_RES_INFO] = "info",
    [MANIFEST_RES_TRACING] = "tracing",
    [MANIFEST_RES_DEBUGLOG] = "debuglog",
    [MANIFEST_RES_BOOTDATA] = "bootdata",
    [MANIFEST_RES_BOOTFS] = "bootfs",
    [MANIFEST_RES_LAUNCHER] = "launcher",
    [MANIFEST_RES_MACHINE] = "machine",
    [MANIFEST_RES_PROGRAMS] = "programs",
    [MANIFEST_RES_NODE_KEY] = "node-key",
    [MANIFEST_RES_NODE_TRUST] = "node-trust",
    [MANIFEST_RES_NODE_NET] = "node-net",
};

const char *manifest_resource_name(enum manifest_resource r)
{
    return r < MANIFEST_RES_COUNT ? resource_names[r] : "?";
}

struct line {
    struct manifest *m;
    struct manifest_error *error;
    struct textrec_word word[LINE_WORDS]; // [0] is the directive
    unsigned count, line;
};

#define FAIL(l, ...) manifest_fail((l)->error, (l)->m->file, (l)->line, __VA_ARGS__)

static bool is(const char *a, const char *b)
{
    return !strcmp(a, b);
}

// A name of one path element: of a service, a program's file or an icon.
static bool is_name(const char *s)
{
    size_t n = strlen(s);
    if (!n || n > MANIFEST_NAME_MAX || is(s, ".") || is(s, ".."))
        return false;
    for (size_t i = 0; i < n; i++) {
        if ((unsigned char)s[i] <= ' ' || s[i] == 0x7f || s[i] == '/')
            return false;
    }
    return true;
}

// Elements separated by single slashes, none of them "." or "..".
static bool is_relative_path(const char *s)
{
    if (!*s)
        return false;
    for (;;) {
        size_t n = 0;
        while (s[n] && s[n] != '/')
            n++;
        if (!n || (n == 1 && s[0] == '.') || (n == 2 && s[0] == '.' && s[1] == '.'))
            return false;
        if (!s[n])
            return true;
        s += n + 1;
    }
}

static bool arguments(struct line *l, unsigned min, unsigned max)
{
    unsigned n = l->count - 1;
    if (n >= min && n <= max)
        return true;
    if (!max)
        return FAIL(l, "'%s' takes no argument", l->word[0].text);
    if (min == max)
        return FAIL(l, "'%s' takes %u argument%s", l->word[0].text, min, min == 1 ? "" : "s");
    return FAIL(l, "'%s' takes at least %u argument%s", l->word[0].text, min, min == 1 ? "" : "s");
}

static bool once(struct line *l, bool said)
{
    return said ? FAIL(l, "a second '%s'", l->word[0].text) : true;
}

// The line's words from `from` as one string: textrec writes them one after
// another, so the NULs between them become spaces.
static const char *join(struct line *l, unsigned from)
{
    for (unsigned i = from; i + 1 < l->count; i++)
        ((char *)l->word[i].text)[l->word[i].length] = ' ';
    return l->word[from].text;
}

static bool number(const char *s, unsigned max, unsigned *out)
{
    unsigned n = 0;
    if (!*s)
        return false;
    for (; *s; s++) {
        if (*s < '0' || *s > '9')
            return false;
        n = n * 10 + (unsigned)(*s - '0');
        if (n > max)
            return false;
    }
    *out = n;
    return true;
}

static bool word_is_free(struct line *l, const char *name)
{
    for (unsigned i = 0; i < l->m->wire_count; i++) {
        if (l->m->wires[i].name && is(l->m->wires[i].name, name))
            return FAIL(l, "a second /svc/%s", name);
    }
    return true;
}

static bool add_wire(struct line *l, struct manifest_wire wire)
{
    if (l->m->wire_count == MANIFEST_WIRES_MAX)
        return FAIL(l, "too many 'use' and 'mount' lines");
    wire.line = l->line;
    l->m->wires[l->m->wire_count++] = wire;
    return true;
}

// use S [as N] [optional]
static bool use(struct line *l)
{
    if (!arguments(l, 1, 4))
        return false;
    unsigned n = l->count - 1;
    struct manifest_wire w = {.sub = ""};
    if (n > 1 && is(l->word[n].text, "optional")) {
        w.flags = MANIFEST_OPTIONAL;
        n--;
    }
    if (n != 1 && !(n == 3 && is(l->word[2].text, "as")))
        return FAIL(l, "'use' takes a service, 'as NAME' and 'optional'");
    w.service = l->word[1].text;
    w.name = n == 3 ? l->word[3].text : w.service;
    if (!is_name(w.service))
        return FAIL(l, "bad service name '%s'", w.service);
    if (!is_name(w.name) || is(w.name, "launcher") || is(w.name, "machine"))
        return FAIL(l, "bad name '%s'", w.name);
    return word_is_free(l, w.name) && add_wire(l, w);
}

// mount PATH S[/sub] [before|after] [create] [optional]
static bool mount(struct line *l)
{
    if (!arguments(l, 2, 5))
        return false;
    struct manifest_wire w = {.path = l->word[1].text, .sub = ""};
    if (w.path[0] != '/' || (w.path[1] && !is_relative_path(w.path + 1)))
        return FAIL(l, "bad path '%s'", w.path);
    char *target = (char *)l->word[2].text;
    if (!is_relative_path(target))
        return FAIL(l, "bad service path '%s'", target);
    char *slash = target;
    while (*slash && *slash != '/')
        slash++;
    if (*slash) {
        *slash = '\0';
        w.sub = slash + 1;
    }
    w.service = target;
    if (!is_name(w.service))
        return FAIL(l, "bad service name '%s'", w.service);
    for (unsigned i = 3; i < l->count; i++) {
        const char *o = l->word[i].text;
        unsigned flag = is(o, "before")     ? MANIFEST_BEFORE
                        : is(o, "after")    ? MANIFEST_AFTER
                        : is(o, "create")   ? MANIFEST_CREATE
                        : is(o, "optional") ? MANIFEST_OPTIONAL
                                            : 0;
        if (!flag)
            return FAIL(l, "unknown mount option '%s'", o);
        if (w.flags & flag)
            return FAIL(l, "'%s' twice", o);
        w.flags |= flag;
    }
    if ((w.flags & MANIFEST_BEFORE) && (w.flags & MANIFEST_AFTER))
        return FAIL(l, "both 'before' and 'after'");
    return add_wire(l, w);
}

static bool grant(struct line *l)
{
    struct manifest *m = l->m;
    if (!arguments(l, 2, LINE_WORDS))
        return false;
    if (!is_name(l->word[1].text))
        return FAIL(l, "bad service name '%s'", l->word[1].text);
    unsigned n = l->count - 2;
    if (m->grant_count == MANIFEST_GRANTS_MAX || m->word_count + n > MANIFEST_GRANT_WORDS_MAX)
        return FAIL(l, "too many 'grant' lines");
    m->grants[m->grant_count++] = (struct manifest_grant){
        .service = l->word[1].text,
        .first = (uint16_t)m->word_count,
        .count = (uint16_t)n,
        .line = l->line,
    };
    for (unsigned i = 0; i < n; i++)
        m->words[m->word_count++] = l->word[2 + i].text;
    return true;
}

static bool env(struct line *l)
{
    if (!arguments(l, 1, 1))
        return false;
    const struct textrec_word *w = &l->word[1];
    if (!textrec_has_value(w) || !w->split)
        return FAIL(l, "'env' needs NAME=value");
    for (unsigned i = 0; i < l->m->env_count; i++) {
        if (!strncmp(l->m->env[i], w->text, w->split + 1))
            return FAIL(l, "a second 'env' of that name");
    }
    if (l->m->env_count == MANIFEST_ENV_MAX)
        return FAIL(l, "too many 'env' lines");
    l->m->env[l->m->env_count++] = w->text;
    return true;
}

static bool flag(struct line *l, bool *value)
{
    if (!arguments(l, 0, 0) || !once(l, *value))
        return false;
    *value = true;
    return true;
}

static bool directive(struct line *l)
{
    struct manifest *m = l->m;
    const char *d = l->word[0].text;
    const char *first = l->count > 1 ? l->word[1].text : "";

    if (is(d, "service")) {
        if (!once(l, m->service) || !arguments(l, 1, 1))
            return false;
        if (!is_name(first))
            return FAIL(l, "bad service name '%s'", first);
        m->service = first;
        m->service_line = l->line;
    } else if (is(d, "program")) {
        if (!once(l, m->program) || !arguments(l, 1, 1))
            return false;
        if (!is_relative_path(first))
            return FAIL(l, "bad program '%s'", first);
        m->program = first;
        m->program_line = l->line;
    } else if (is(d, "arg")) {
        if (!arguments(l, 1, LINE_WORDS))
            return false;
        if (m->arg_count + l->count - 1 > MANIFEST_ARGS_MAX)
            return FAIL(l, "too many arguments");
        for (unsigned i = 1; i < l->count; i++)
            m->args[m->arg_count++] = l->word[i].text;
    } else if (is(d, "env")) {
        return env(l);
    } else if (is(d, "describe")) {
        if (!once(l, m->describe) || !arguments(l, 1, LINE_WORDS))
            return false;
        m->describe = join(l, 1);
    } else if (is(d, "group")) {
        if (!once(l, m->group) || !arguments(l, 1, 1))
            return false;
        if (!is(first, "desktop") && !is(first, "system"))
            return FAIL(l, "bad group '%s': desktop or system", first);
        m->group = first;
        m->group_line = l->line;
    } else if (is(d, "icon")) {
        if (!once(l, m->icon) || !arguments(l, 1, 1))
            return false;
        if (!is_name(first) || first[0] == '.')
            return FAIL(l, "bad icon file '%s'", first);
        m->icon = first;
    } else if (is(d, "export")) {
        if (!once(l, m->exports) || !arguments(l, 0, 1))
            return false;
        if (l->count > 1 && !is(first, "per-client"))
            return FAIL(l, "'export' takes nothing or 'per-client'");
        m->exports = true;
        m->per_client = l->count > 1;
    } else if (is(d, "srv")) {
        return flag(l, &m->srv);
    } else if (is(d, "loads")) {
        return flag(l, &m->loads);
    } else if (is(d, "push")) {
        m->push_line = l->line;
        return flag(l, &m->push);
    } else if (is(d, "use")) {
        return use(l);
    } else if (is(d, "mount")) {
        return mount(l);
    } else if (is(d, "grant")) {
        return grant(l);
    } else if (is(d, "restart")) {
        if (!once(l, m->restart_line) || !arguments(l, 1, 1))
            return false;
        if (is(first, "never"))
            m->restart = MANIFEST_RESTART_NEVER;
        else if (is(first, "on-failure"))
            m->restart = MANIFEST_RESTART_ON_FAILURE;
        else if (is(first, "always"))
            m->restart = MANIFEST_RESTART_ALWAYS;
        else
            return FAIL(l, "'restart' takes never, on-failure or always");
        m->restart_line = l->line;
    } else if (is(d, "early")) {
        m->early_line = l->line;
        return flag(l, &m->early);
    } else if (is(d, "until")) {
        m->until_line = l->line;
        return flag(l, &m->until);
    } else if (is(d, "shutdown")) {
        if (!once(l, m->shutdown_file) || !arguments(l, 2, LINE_WORDS))
            return false;
        if (!is_relative_path(first))
            return FAIL(l, "bad file '%s'", first);
        m->shutdown_file = first;
        m->shutdown_text = join(l, 2);
        m->shutdown_line = l->line;
    } else if (is(d, "app")) {
        if (!once(l, m->app) || !arguments(l, 1, LINE_WORDS))
            return false;
        m->app = join(l, 1);
        m->app_line = l->line;
    } else if (is(d, "preferences")) {
        return flag(l, &m->preferences);
    } else if (is(d, "test")) {
        return flag(l, &m->test);
    } else if (is(d, "stack")) {
        if (!once(l, m->stack) || !arguments(l, 1, 1))
            return false;
        if (!number(first, MANIFEST_STACK_MAX, &m->stack) || m->stack < MANIFEST_STACK_MIN)
            return FAIL(l, "'stack' is %u to %u pages", MANIFEST_STACK_MIN, MANIFEST_STACK_MAX);
    } else if (is(d, "priority")) {
        unsigned p;
        if (!once(l, m->priority >= 0) || !arguments(l, 1, 1))
            return false;
        if (!number(first, 255, &p))
            return FAIL(l, "'priority' is 0 to 255");
        m->priority = (int)p;
        m->priority_line = l->line;
    } else if (is(d, "resource")) {
        if (!arguments(l, 1, 1))
            return false;
        unsigned r = 0;
        while (r < MANIFEST_RES_COUNT && !is(first, resource_names[r]))
            r++;
        if (r == MANIFEST_RES_COUNT)
            return FAIL(l, "unknown resource '%s'", first);
        if (manifest_has(m, (enum manifest_resource)r))
            return FAIL(l, "a second 'resource %s'", first);
        m->resources |= 1u << r;
        m->resource_line[r] = l->line;
    } else {
        return FAIL(l, "unknown directive '%s'", d);
    }
    return true;
}

// What one line cannot tell. Errors of the whole file name its first line.
static bool whole(struct manifest *m, struct manifest_error *error)
{
    unsigned at = m->service_line;
    if (!m->service)
        return manifest_fail(error, m->file, 1, "no 'service'");
    if (!m->program)
        return manifest_fail(error, m->file, at, "no 'program'");
    if (m->preferences && !m->app)
        return manifest_fail(error, m->file, at, "'preferences' needs 'app'");
    if (m->test && !m->app)
        return manifest_fail(error, m->file, at, "'test' needs 'app'");
    if (m->test && m->preferences)
        return manifest_fail(error, m->file, m->app_line, "'test' and 'preferences' are two kinds");
    if (m->until && m->app)
        return manifest_fail(error, m->file, m->until_line, "'until' can't go with 'app'");
    if (m->until && m->restart != MANIFEST_RESTART_NEVER)
        return manifest_fail(error, m->file, m->until_line, "'until' can't go with 'restart'");
    if (m->shutdown_file && !m->exports)
        return manifest_fail(error, m->file, m->shutdown_line, "'shutdown' needs 'export'");
    return true;
}

bool manifest_parse(struct manifest *m, const char *file, const char *text, size_t length,
                    char *scratch, struct manifest_error *error)
{
    *m = (struct manifest){.file = file, .priority = -1};
    struct textrec r;
    textrec_open(&r, text, length, scratch);
    struct line l = {.m = m, .error = error};
    while (textrec_line(&r) == TEXTREC_OK) {
        l.line = r.line;
        l.count = 0;
        for (;;) {
            struct textrec_word w;
            enum textrec_status status = textrec_next(&r, &w);
            if (status == TEXTREC_END)
                break;
            if (status == TEXTREC_UNTERMINATED)
                return FAIL(&l, "a quote is left open");
            if (strlen(w.text) != w.length)
                return FAIL(&l, "a NUL byte");
            if (l.count == LINE_WORDS)
                return FAIL(&l, "too many words");
            l.word[l.count++] = w;
        }
        if (!m->service && !is(l.word[0].text, "service"))
            return FAIL(&l, "'service' must come first");
        if (!directive(&l))
            return false;
    }
    if (!whole(m, error))
        return false;
    if (!m->stack)
        m->stack = MANIFEST_STACK_MIN;
    return true;
}
