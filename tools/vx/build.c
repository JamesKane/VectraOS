// SPDX-License-Identifier: BSD-2-Clause
// Plans and runs the compiler and linker (M00-1 §3.2 to §3.4, §4.1).
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <elf/elf.h>
#include "vx.h"

struct action {
    struct list argv;
    struct list inputs; // besides those in the depfile
    const char *out;    // the tools write out.tmp
    const char *depfile;
    const char *record;
    int stage;
};

struct plan {
    struct action **v;
    size_t n, cap;
};

static struct action *add(struct plan *p, int stage, const char *out)
{
    if (p->n == p->cap) {
        p->cap = p->cap ? p->cap * 2 : 64;
        p->v = realloc(p->v, p->cap * sizeof *p->v);
        if (!p->v)
            die("out of memory");
    }
    struct action *a = xalloc(sizeof *a);
    a->stage = stage;
    a->out = out;
    if (strlen(out) > 1024)
        die("path too long: %s", out);
    p->v[p->n++] = a;
    return a;
}

static bool newer(const char *path, const struct stat *than)
{
    struct stat s;
    if (stat(path, &s))
        return true; // gone
#ifdef __APPLE__
    struct timespec a = s.st_mtimespec, b = than->st_mtimespec;
#else
    struct timespec a = s.st_mtim, b = than->st_mtim;
#endif
    return a.tv_sec > b.tv_sec || (a.tv_sec == b.tv_sec && a.tv_nsec > b.tv_nsec);
}

// The prerequisites of a make rule, as clang writes it.
static bool depfile_newer(const char *path, const struct stat *than)
{
    char *text = read_file(path, nullptr);
    if (!text)
        return true;
    char *p = strchr(text, ':');
    bool stale = !p;
    for (p = p ? p + 1 : text + strlen(text); *p && !stale;) {
        while (*p == ' ' || *p == '\n' || (*p == '\\' && p[1] == '\n'))
            p++;
        if (!*p)
            break;
        char name[1100];
        size_t n = 0;
        while (*p && *p != ' ' && *p != '\n' && n + 1 < sizeof name) {
            if (*p == '\\' && p[1] == ' ')
                p++;
            name[n++] = *p++;
        }
        name[n] = '\0';
        stale = newer(name, than);
    }
    free(text);
    return stale;
}

static const char *record_of(const struct config *c, const struct action *a)
{
    size_t n = strlen(c->tools.clang_version) + strlen(c->tools.lld_version) + 3;
    for (size_t i = 0; i < a->argv.n; i++)
        n += strlen(a->argv.v[i]) + 1;
    char *r = xalloc(n);
    char *p = r + snprintf(r, n, "%s\n%s\n", c->tools.clang_version, c->tools.lld_version);
    for (size_t i = 0; i < a->argv.n; i++)
        p += snprintf(p, n - (size_t)(p - r), "%s\n", a->argv.v[i]);
    return r;
}

static bool stale(const struct action *a)
{
    struct stat out;
    if (stat(a->out, &out))
        return true;
    char *old = read_file(fmt("%s.cmd", a->out), nullptr);
    bool same = old && !strcmp(old, a->record);
    free(old);
    if (!same)
        return true;
    for (size_t i = 0; i < a->inputs.n; i++) {
        if (newer(a->inputs.v[i], &out))
            return true;
    }
    return a->depfile && depfile_newer(a->depfile, &out);
}

static void run_plan(const struct config *c, struct plan *p)
{
    long cores = sysconf(_SC_NPROCESSORS_ONLN);
    int jobs = cores < 1 ? 1 : cores > 64 ? 64 : (int)cores;
    int last_stage = 0;
    for (size_t i = 0; i < p->n; i++) {
        if (p->v[i]->stage > last_stage)
            last_stage = p->v[i]->stage;
    }

    for (int stage = 0; stage <= last_stage; stage++) {
        struct {
            int pid;
            struct action *action;
        } running[64] = {};
        int count = 0;
        const char *failed = nullptr;
        size_t next = 0;
        while (next < p->n || count) {
            while (!failed && count < jobs && next < p->n) {
                struct action *a = p->v[next++];
                if (a->stage != stage)
                    continue;
                a->record = record_of(c, a);
                if (!stale(a))
                    continue;
                make_dirs(a->out);
                unlink(fmt("%s.cmd", a->out));
                unlink(fmt("%s.tmp", a->out));
                int slot = 0;
                while (running[slot].pid)
                    slot++;
                running[slot].pid = spawn(a->argv.v, -1, -1);
                running[slot].action = a;
                count++;
            }
            if (!count)
                break;
            int status, pid = wait_any(&status);
            for (int i = 0; i < jobs; i++) {
                if (running[i].pid != pid)
                    continue;
                struct action *a = running[i].action;
                running[i].pid = 0;
                count--;
                if (!WIFEXITED(status) || WEXITSTATUS(status)) {
                    for (size_t j = 0; j < a->argv.n; j++)
                        fprintf(stderr, "%s ", a->argv.v[j]);
                    fputc('\n', stderr);
                    failed = a->out;
                } else if (rename(fmt("%s.tmp", a->out), a->out)) {
                    die("%s: not written", a->out);
                } else {
                    write_file(fmt("%s.cmd", a->out), a->record, strlen(a->record));
                }
            }
        }
        if (failed)
            die("failed to make %s", failed);
    }
}

struct target {
    const char *arch; // "arm64", "amd64" or "host"
    const char *env;  // "kernel", "user", "efi" or "host"
};

static bool is(const struct target *t, const char *env)
{
    return !strcmp(t->env, env);
}

const char *out_dir(const struct config *c, const char *arch, const char *env,
                    const struct module *m)
{
    if (!strcmp(env, "host"))
        return fmt("%s/%s/host/%s", c->build_dir, c->variant, m->mod.name);
    return fmt("%s/%s/%s-%s/%s", c->build_dir, c->variant, arch, env, m->mod.name);
}

const char *image_path(const struct config *c, const char *arch, const char *env,
                       const struct module *m)
{
    const char *dir = out_dir(c, arch, env, m), *name = m->mod.name;
    switch (m->mod.kind) {
    case MOD_LIB:
        return fmt("%s/lib%s.a", dir, name);
    case MOD_SHLIB:
        return fmt("%s/lib%s.so", dir, name);
    case MOD_EFI:
        return fmt("%s/%s.efi", dir, name);
    case MOD_STATIC:
        return fmt("%s/%s.elf", dir, name);
    case MOD_PROGRAM:
        return fmt("%s/%s", dir, name);
    }
    die("bad kind");
}

#define PUSH(list, ...)                                                                            \
    do {                                                                                           \
        const char *const items_[] = {__VA_ARGS__};                                                \
        for (size_t i_ = 0; i_ < sizeof items_ / sizeof *items_; i_++)                             \
            push(list, items_[i_]);                                                                \
    } while (0)

// The flags that depend on the target, not on the module.
static void target_flags(const struct config *c, const struct target *t, struct list *a)
{
    bool arm = !strcmp(t->arch, "arm64");
    PUSH(a, c->tools.clang, "-std=c23", "-Wall", "-Wextra", "-Werror", "-Wshadow", "-Wvla",
         "-Wstrict-prototypes", "-Wmissing-prototypes", "-Wdate-time", "-g",
         "-fno-omit-frame-pointer", "-fno-strict-aliasing");
    push(a, fmt("-ffile-prefix-map=%s=.", c->tools.root));
    push(a, fmt("-ffile-prefix-map=%s=build", c->build_dir));
    push(a, strcmp(c->variant, "release") ? "-DVX_DEBUG=1" : "-DVX_DEBUG=0");

    if (is(t, "host")) {
        PUSH(a, "-O1", "-D_GNU_SOURCE", "-fsanitize=address,undefined",
             "-fno-sanitize-recover=all");
        return;
    }
    if (is(t, "efi")) {
        push(a, arm ? "--target=aarch64-unknown-windows" : "--target=x86_64-unknown-windows");
        PUSH(a, "-gdwarf", "-fshort-wchar", "-mno-stack-arg-probe", "-mgeneral-regs-only",
             "-mno-incremental-linker-compatible"); // else a timestamp in each object
        if (arm)
            PUSH(a, "-march=armv8.2-a", "-mstrict-align");
        else
            PUSH(a, "-march=ivybridge", "-mno-red-zone");
    } else {
        push(a, arm ? "--target=aarch64-unknown-none-elf" : "--target=x86_64-unknown-none-elf");
        PUSH(a, "-fvisibility=hidden", "-Xclang", "-fstack-clash-protection", "-fno-unwind-tables",
             "-fno-asynchronous-unwind-tables");
        if (is(t, "kernel")) {
            PUSH(a, "-fpie", "-mgeneral-regs-only", "-Wframe-larger-than=2048",
                 "-fsanitize=bounds,signed-integer-overflow", "-fsanitize-trap=all");
            if (arm)
                PUSH(a, "-march=armv8.2-a", "-mstrict-align", "-mno-outline-atomics");
            else
                PUSH(a, "-march=ivybridge", "-mno-red-zone");
        } else {
            push(a, arm ? "-march=armv8.2-a+fp16+dotprod+rcpc" : "-march=ivybridge");
        }
    }
    PUSH(a, "-O2", "-ffreestanding", "-nostdlibinc", "-fno-stack-protector",
         "-ftrivial-auto-var-init=zero");
}

static void include_flags(const struct config *c, const struct target *t, struct module *m,
                          struct list *a)
{
    struct module *all[512];
    size_t n = closure(m, all);
    push(a, fmt("-I%s/%s", c->tools.root, m->dir));
    for (size_t i = 0; i < n; i++) {
        push(a, fmt("-I%s/%s/include", c->tools.root, all[i]->dir));
        if (is(t, "host"))
            push(a, fmt("-I%s/%s/host", c->tools.root, all[i]->dir));
    }
}

// A build stamp: the first 8 bytes of the interface hash of a module's headers,
// as 16 hex digits. "abi" gives the kernel interface stamp (M01-1 §2.1),
// "handoff" the one boot stage and kernel must share (platform §3.3).
static const char *header_stamp(struct config *c, const char *name)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.order[i];
        if (strcmp(m->mod.name, name) != 0)
            continue;
        const uint8_t *h = interface_hash(m);
        return fmt("%02x%02x%02x%02x%02x%02x%02x%02x", h[0], h[1], h[2], h[3], h[4], h[5], h[6],
                   h[7]);
    }
    return "0";
}

static const char *compile(struct config *c, struct plan *p, const struct target *t,
                           struct module *m, const char *source)
{
    char *name = fmt("%s.%s", source, is(t, "efi") ? "obj" : "o");
    for (char *s = name; (s = strchr(s, '/'));)
        *s = '_';
    struct action *a = add(p, 0, fmt("%s/%s", out_dir(c, t->arch, t->env, m), name));
    a->depfile = fmt("%s.d", a->out);
    target_flags(c, t, &a->argv);
    if (is(t, "user"))
        push(&a->argv, m->mod.kind == MOD_LIB || m->mod.kind == MOD_SHLIB ? "-fPIC" : "-fPIE");
    // A library's thread-locals are at a fixed offset wherever it is linked:
    // there is no __tls_get_addr to ask.
    if (is(t, "user") && m->mod.kind == MOD_LIB)
        push(&a->argv, "-ftls-model=initial-exec");
    if (!strcmp(m->mod.name, "rt"))
        push(&a->argv, "-fno-builtin");
    include_flags(c, t, m, &a->argv);
    push(&a->argv, fmt("-DVX_ABI_STAMP=0x%sull", header_stamp(c, "abi")));
    push(&a->argv, fmt("-DVX_BOOT_STAMP=0x%sull", header_stamp(c, "handoff")));
    PUSH(&a->argv, "-MD", "-MF", a->depfile, "-MT", a->out, "-c");
    push(&a->argv, fmt("%s/%s/%s", c->tools.root, m->dir, source));
    push(&a->argv, "-o");
    push(&a->argv, fmt("%s.tmp", a->out));
    return a->out;
}

static void sources_of(struct config *c, struct plan *p, const struct target *t, struct module *m,
                       struct list *objects)
{
    unsigned arch = !strcmp(t->arch, "arm64")   ? ARCH_ARM64
                    : !strcmp(t->arch, "amd64") ? ARCH_AMD64
                                                : 0;
    for (size_t i = 0; i < m->mod.source_count; i++) {
        const struct mod_source *s = &m->mod.sources[i];
        // Sources for one arch are never built for the host.
        bool common = s->arches == (ARCH_ARM64 | ARCH_AMD64);
        if (common || (s->arches & arch))
            push(objects, compile(c, p, t, m, s->path));
    }
}

// The notes of one linked image (M00-1 §3.7), as an assembly file.
static void add_note(struct list *lines, const char *section, int type, const uint8_t *desc,
                     size_t size)
{
    push(lines, fmt(".section .note.vectra.%s,\"a\",%%note\n.balign 4\n.long 9, %zu, %d\n"
                    ".asciz \"VectraOS\"\n.balign 4\n",
                    section, size, type));
    for (size_t i = 0; i < size; i++)
        push(lines, fmt(".byte %d\n", desc[i]));
    push(lines, ".balign 4\n");
}

static size_t append(uint8_t *desc, size_t at, const void *data, size_t n)
{
    if (at + n > 3000)
        die("note too large");
    memcpy(desc + at, data, n);
    return at + n;
}

static const char *notes(struct config *c, struct plan *p, const struct target *t, struct module *m)
{
    struct list lines = {};
    uint8_t desc[3000];
    const char *version = c->tools.clang_version;
    size_t n = 0;
    n = append(desc, n, t->arch, strlen(t->arch) + 1);
    n = append(desc, n, c->variant, strlen(c->variant) + 1);
    n = append(desc, n, version, strlen(version) + 1);
    const char *stamp = header_stamp(c, "abi");
    n = append(desc, n, stamp, strlen(stamp) + 1);
    add_note(&lines, "stamp", 1, desc, n);

    if (m->mod.kind == MOD_SHLIB) {
        n = append(desc, 0, m->mod.name, strlen(m->mod.name) + 1);
        n = append(desc, n, interface_hash(m), 32);
        add_note(&lines, "interface", 2, desc, n);
    }
    struct module *all[512];
    size_t count = closure(m, all);
    n = 0;
    for (size_t i = 0; i < count; i++) {
        if (all[i] == m || all[i]->mod.kind != MOD_SHLIB)
            continue;
        n = append(desc, n, all[i]->mod.name, strlen(all[i]->mod.name) + 1);
        n = append(desc, n, interface_hash(all[i]), 32);
    }
    if (n)
        add_note(&lines, "needs", 3, desc, n);

    size_t length = 0;
    for (size_t i = 0; i < lines.n; i++)
        length += strlen(lines.v[i]);
    char *text = xalloc(length + 1), *at = text;
    for (size_t i = 0; i < lines.n; i++)
        at = stpcpy(at, lines.v[i]);
    const char *dir = out_dir(c, t->arch, t->env, m);
    const char *source = fmt("%s/notes.S", dir);
    write_file(source, text, length);

    struct action *a = add(p, 0, fmt("%s/notes.o", dir));
    PUSH(&a->argv, c->tools.clang,
         !strcmp(t->arch, "arm64") ? "--target=aarch64-unknown-none-elf"
                                   : "--target=x86_64-unknown-none-elf",
         "-c", source, "-o");
    push(&a->argv, fmt("%s.tmp", a->out));
    push(&a->inputs, source);
    return a->out;
}

static void link_module(struct config *c, struct plan *p, const struct target *t, struct module *m,
                        const struct list *objects)
{
    const char *out = image_path(c, t->arch, t->env, m);
    struct action *a = add(p, m->depth + 1, out);
    const char *tmp = fmt("%s.tmp", out);

    struct list libs = {};
    struct module *all[512];
    size_t count = closure(m, all);
    for (size_t i = 0; i < count && m->mod.kind != MOD_LIB; i++) {
        if (all[i] != m && all[i]->mod.source_count)
            push(&libs, image_path(c, t->arch, t->env, all[i]));
    }

    if (m->mod.kind == MOD_LIB) {
        PUSH(&a->argv, c->tools.ar, "rcsD", tmp);
        push_all(&a->argv, objects);
    } else if (m->mod.kind == MOD_EFI) {
        PUSH(&a->argv, c->tools.lld_link, "-subsystem:efi_application", "-entry:efi_main",
             "-nodefaultlib", "-Brepro", "-debug:dwarf");
        push(&a->argv, fmt("-out:%s", tmp));
        push_all(&a->argv, objects);
        push_all(&a->argv, &libs);
    } else {
        PUSH(&a->argv, c->tools.ld, "-z", "noexecstack", "-z", "max-page-size=4096", "-z",
             "separate-loadable-segments", "--build-id=sha1", "-z", "text");
        if (m->mod.kind == MOD_STATIC) {
            PUSH(&a->argv, "-pie", "--no-dynamic-linker", "-z", "norelro",
                 "--orphan-handling=error", "-T");
            push(&a->argv, fmt("%s/lib/rt/static.ld", c->tools.root));
            push(&a->inputs, fmt("%s/lib/rt/static.ld", c->tools.root));
        } else if (m->mod.kind == MOD_SHLIB) {
            PUSH(&a->argv, "-shared", "-z", "now", "-z", "relro", "-z", "defs", "-soname");
            push(&a->argv, fmt("lib%s.so", m->mod.name));
        } else {
            PUSH(&a->argv, "-pie", "--dynamic-linker=/lib/ld", "-z", "now", "-z", "relro", "-z",
                 "nocopyreloc");
        }
        push_all(&a->argv, objects);
        const char *note = notes(c, p, t, m);
        push(&a->argv, note);
        push(&a->inputs, note);
        push_all(&a->argv, &libs);
        PUSH(&a->argv, "-o", tmp);
    }
    push_all(&a->inputs, objects);
    push_all(&a->inputs, &libs);
}

static void plan_module(struct config *c, struct plan *p, const struct target *t, struct module *m)
{
    if (!m->mod.source_count)
        return;
    struct list objects = {};
    sources_of(c, p, t, m, &objects);
    link_module(c, p, t, m, &objects);
}

// A static image must be what a loader accepts (M00-1 §3.3).
static void check_static(const char *path, const char *arch)
{
    size_t size;
    char *data = read_file(path, &size);
    struct elf e;
    enum elf_error error =
        elf_open(&e, data, size, !strcmp(arch, "arm64") ? ELF_ARM64 : ELF_AMD64, 1u << 28);
    if (!error)
        error = elf_load(&e, xalloc(e.memory_size), 0x100000);
    if (!error)
        error = elf_check_symbols(&e);
    if (error)
        die("%s: %s", path, elf_error_text(error));
    free(data);
}

static const struct target targets[] = {
    {"arm64", "kernel"}, {"arm64", "user"}, {"arm64", "efi"},
    {"amd64", "kernel"}, {"amd64", "user"}, {"amd64", "efi"},
};

static bool wanted(const struct config *c, const struct target *t, const struct module *m)
{
    unsigned arch = !strcmp(t->arch, "arm64") ? ARCH_ARM64 : ARCH_AMD64;
    unsigned env = is(t, "kernel") ? ENV_KERNEL : is(t, "user") ? ENV_USER : ENV_EFI;
    return (c->arches & m->mod.arches & arch) && (m->mod.envs & env);
}

void build_all(struct config *c)
{
    struct plan p = {};
    for (size_t k = 0; k < sizeof targets / sizeof *targets; k++) {
        for (size_t i = 0; i < c->graph.n; i++) {
            if (wanted(c, &targets[k], c->graph.order[i]))
                plan_module(c, &p, &targets[k], c->graph.order[i]);
        }
    }
    run_plan(c, &p);
    for (size_t k = 0; k < sizeof targets / sizeof *targets; k++) {
        for (size_t i = 0; i < c->graph.n; i++) {
            struct module *m = c->graph.order[i];
            if (m->mod.kind == MOD_STATIC && wanted(c, &targets[k], m))
                check_static(image_path(c, targets[k].arch, targets[k].env, m), targets[k].arch);
        }
    }
}

void build_tests(struct config *c, struct list *exes)
{
    static const struct target host = {"host", "host"};
    struct plan p = {};
    bool planned[512] = {};
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.order[i];
        if (!m->mod.test_count)
            continue;
        struct module *all[512];
        size_t count = closure(m, all);
        struct list libs = {};
        for (size_t k = 0; k < count; k++) {
            if (!all[k]->mod.source_count)
                continue;
            size_t at = 0;
            while (c->graph.order[at] != all[k])
                at++;
            if (!planned[at])
                plan_module(c, &p, &host, all[k]);
            planned[at] = true;
            push(&libs, image_path(c, host.arch, host.env, all[k]));
        }
        for (size_t k = 0; k < m->mod.test_count; k++) {
            const char *object = compile(c, &p, &host, m, m->mod.tests[k]);
            char *stem = fmt("%s", m->mod.tests[k]);
            stem[strcspn(stem, ".")] = '\0';
            struct action *a =
                add(&p, m->depth + 2, fmt("%s/%s", out_dir(c, "host", "host", m), stem));
            PUSH(&a->argv, c->tools.clang, "-fsanitize=address,undefined", object);
            push_all(&a->argv, &libs);
            push(&a->argv, "-o");
            push(&a->argv, fmt("%s.tmp", a->out));
            push(&a->inputs, object);
            push_all(&a->inputs, &libs);
            push(exes, a->out);
        }
    }
    run_plan(c, &p);
}

// The stack probe flag goes through -Xclang, which promises nothing: look.
void test_probes(struct config *c)
{
    const char *source = fmt("%s/probe/frame.c", c->build_dir);
    static const char text[] = "void use(volatile char *);\n"
                               "void frame(void);\n"
                               "void frame(void) { volatile char b[16384]; use(b); }\n";
    write_file(source, text, sizeof text - 1);
    for (size_t k = 0; k < sizeof targets / sizeof *targets; k++) {
        const struct target *t = &targets[k];
        if (is(t, "efi"))
            continue;
        struct list a = {};
        target_flags(c, t, &a);
        PUSH(&a, "-Wno-frame-larger-than", "-S", "-o", "-", source);
        char *listing = capture(&a);
        // A probe stores at the stack pointer itself; without one nothing does.
        const char *probe = !strcmp(t->arch, "arm64") ? "[sp]\n" : ", (%rsp)\n";
        if (!strstr(listing, probe))
            die("%s-%s: no stack probe in a 16 KiB frame", t->arch, t->env);
    }
}
