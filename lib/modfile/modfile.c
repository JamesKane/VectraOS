// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <modfile/modfile.h>

static char *word(char **at)
{
    char *p = *at;
    while (*p == ' ' || *p == '\t' || *p == '\r')
        p++;
    if (!*p || *p == '#') {
        *at = p;
        return nullptr;
    }
    char *start = p;
    while (*p && *p != ' ' && *p != '\t' && *p != '\r')
        p++;
    if (*p)
        *p++ = '\0';
    *at = p;
    return start;
}

static unsigned arch_bit(const char *name)
{
    if (!strcmp(name, "arm64"))
        return ARCH_ARM64;
    return !strcmp(name, "amd64") ? ARCH_AMD64 : 0;
}

static unsigned env_bit(const char *name)
{
    static const char *const names[] = {"kernel", "user", "efi", "host"};
    for (unsigned i = 0; i < 4; i++) {
        if (!strcmp(name, names[i]))
            return 1u << i;
    }
    return 0;
}

// A source or test must stay inside its module.
static bool local_path(const char *path)
{
    return *path != '/' && !strstr(path, "..");
}

static const char *directive(struct mod *m, const char *key, char *rest)
{
    unsigned arches = ARCH_ARM64 | ARCH_AMD64;
    bool source = !strcmp(key, "src");
    if (!strncmp(key, "src.", 4)) {
        arches = arch_bit(key + 4);
        if (!arches)
            return "unknown arch";
        source = true;
    }

    char *value = word(&rest);
    if (!value)
        return "directive needs a value";

    if (!strcmp(key, "name")) {
        if (m->name)
            return "repeated directive";
        if (strlen(value) >= MOD_NAME || strchr(value, '/') || *value == '.' || word(&rest))
            return "bad name";
        m->name = value;
    } else if (!strcmp(key, "kind")) {
        static const char *const kinds[] = {"lib", "static", "efi", "shlib", "program"};
        if (m->has_kind)
            return "repeated directive";
        unsigned i = 0;
        while (i < 5 && strcmp(value, kinds[i]))
            i++;
        if (i == 5 || word(&rest))
            return "unknown kind";
        m->kind = (enum mod_kind)i;
        m->has_kind = true;
    } else if (!strcmp(key, "targets") || !strcmp(key, "arches")) {
        bool targets = *key == 't';
        unsigned *set = targets ? &m->envs : &m->arches;
        if (*set)
            return "repeated directive";
        for (; value; value = word(&rest)) {
            unsigned bit = targets ? env_bit(value) : arch_bit(value);
            if (!bit)
                return targets ? "unknown target" : "unknown arch";
            *set |= bit;
        }
    } else if (source) {
        for (; value; value = word(&rest)) {
            if (m->source_count == MOD_SOURCES)
                return "too many sources";
            if (!local_path(value))
                return "path leaves the module";
            m->sources[m->source_count++] = (struct mod_source){value, arches};
        }
    } else if (!strcmp(key, "interface")) {
        for (; value; value = word(&rest)) {
            size_t n = strlen(value);
            if (m->interface_count == MOD_INTERFACES)
                return "too many interfaces";
            if (!local_path(value) || strchr(value, '/'))
                return "path leaves the module";
            if (n < 5 || strcmp(value + n - 4, ".idl"))
                return "an interface file ends in .idl";
            m->interfaces[m->interface_count++] = value;
        }
    } else if (!strcmp(key, "deps") || !strcmp(key, "test")) {
        bool deps = *key == 'd';
        const char **list = deps ? m->deps : m->tests;
        size_t *count = deps ? &m->dep_count : &m->test_count;
        for (; value; value = word(&rest)) {
            if (*count == MOD_DEPS)
                return "too many entries";
            if (!deps && !local_path(value))
                return "path leaves the module";
            list[(*count)++] = value;
        }
    } else if (!strcmp(key, "start")) {
        for (; value; value = word(&rest)) {
            if (m->start_count == MOD_STARTS)
                return "too many entries";
            if (!local_path(value))
                return "path leaves the module";
            m->starts[m->start_count++] = value;
        }
    } else if (!strcmp(key, "provides") || !strcmp(key, "requires")) {
        bool provides = *key == 'p';
        const char **list = provides ? m->provides : m->requires;
        size_t *count = provides ? &m->provides_count : &m->requires_count;
        for (; value; value = word(&rest)) {
            if (*count == MOD_DEPS)
                return "too many entries";
            list[(*count)++] = value;
        }
    } else {
        return "unknown directive";
    }
    return nullptr;
}

const char *mod_parse(struct mod *m, char *text, unsigned *line)
{
    memset(m, 0, sizeof *m);
    *line = 0;
    for (char *next = text; next;) {
        char *at = next;
        next = strchr(at, '\n');
        if (next)
            *next++ = '\0';
        ++*line;
        char *key = word(&at);
        if (!key)
            continue;
        const char *error = directive(m, key, at);
        if (error)
            return error;
    }

    *line = 0;
    if (!m->name)
        return "no name";
    // A module that does not say is a program that loads its libraries (system
    // §11.1): `static` is said by the few that stand alone.
    if (!m->has_kind)
        m->kind = MOD_PROGRAM;

    unsigned allowed = m->kind == MOD_LIB      ? ENV_KERNEL | ENV_USER | ENV_EFI | ENV_HOST
                       : m->kind == MOD_STATIC ? ENV_KERNEL | ENV_USER
                       : m->kind == MOD_EFI    ? ENV_EFI
                                               : ENV_USER;
    if (!m->envs)
        m->envs = m->kind == MOD_LIB      ? ENV_KERNEL | ENV_USER | ENV_EFI
                  : m->kind == MOD_STATIC ? ENV_KERNEL
                                          : allowed;
    if (m->envs & ~allowed)
        return "target does not fit the kind";
    if (m->start_count && m->kind != MOD_SHLIB)
        return "start is for a shlib";
    if ((m->provides_count || m->requires_count) && m->kind != MOD_PROGRAM && m->kind != MOD_SHLIB)
        return "provides and requires are for programs and shlibs";
    if (!m->arches)
        m->arches = ARCH_ARM64 | ARCH_AMD64;
    return nullptr;
}
