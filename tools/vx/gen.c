// SPDX-License-Identifier: BSD-2-Clause
// The headers and manual pages of interface files (system §3.5, lib/idl).
#include <idl/idl.h>
#include "vx.h"

static const char *gen_dir(const struct config *c, const struct module *m)
{
    return fmt("%s/%s/gen/%s", c->build_dir, c->variant, m->mod.name);
}

const char *interface_include(const struct config *c, const struct module *m)
{
    return fmt("%s/include", gen_dir(c, m));
}

// "module/file" is the interface file.idl of the module itself or of one it
// depends on.
static char *import(void *ctx, const char *name, size_t *length)
{
    struct module *all[512];
    size_t count = closure(ctx, all), n = strcspn(name, "/");
    for (size_t i = 0; i < count; i++) {
        struct module *m = all[i];
        if (strncmp(m->mod.name, name, n) || m->mod.name[n] || !name[n])
            continue;
        const char *file = fmt("%s.idl", name + n + 1);
        for (size_t k = 0; k < m->mod.interface_count; k++) {
            if (!strcmp(m->mod.interfaces[k], file))
                return read_file(fmt("%s/%s", m->dir, file), length);
        }
    }
    return nullptr;
}

void generate_interfaces(struct config *c)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.order[i];
        for (size_t k = 0; k < m->mod.interface_count; k++) {
            const char *file = m->mod.interfaces[k];
            const char *path = fmt("%s/%s", m->dir, file);
            size_t size;
            char *source = read_file(path, &size);
            if (!source || size > 1 << 20)
                die("%s: cannot read", path);
            struct idl_options options = {.import = import, .ctx = m};
            struct idl_output out;
            char error[256];
            if (!idl_generate(&options, path, source, size, &out, error))
                die("%s", error);
            const char *header = fmt("%s/%s/%.*s.h", interface_include(c, m), m->mod.name,
                                     (int)(strlen(file) - 4), file);
            const char *manual = fmt("%s/man/6/%s", gen_dir(c, m), out.library);
            make_dirs(header);
            write_file(header, out.header, strlen(out.header));
            make_dirs(manual);
            write_file(manual, out.manual, strlen(out.manual));
            free(out.header);
            free(out.manual);
            free(source);
        }
    }
}
