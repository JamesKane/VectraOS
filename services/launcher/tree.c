// SPDX-License-Identifier: BSD-2-Clause
// The launcher's own trees (system §7.3, services §3.11): /proc, /srv, /env,
// /svc/launcher and /svc/machine. One tree, served from the launcher's endpoint;
// what a program sees of it is the grant record of its badge.
#include <textrec/textrec.h>
#include "internal.h"
#include "nodefiles.h"
#include "push.h"
#include "update.h"
#include "warm.h"

#define SAMPLE_PERIOD SUPER_SECOND

static int unit_of(void *ctx)
{
    return (int)(uintptr_t)ctx;
}

static void *unit_ctx(int u)
{
    return (void *)(uintptr_t)u;
}

static const char *name_of(uint64_t number, char out[24])
{
    size_t n = vx_snprintf(out, 24, "%llu", (unsigned long long)number);
    out[n] = '\0';
    return out;
}

// ---- commands ----

static enum node_error command(int u, enum super_command what)
{
    enum super_result result = super_command(&L.super, launcher_now(), u, what);
    launcher_kick();
    switch (result) {
    case SUPER_OK:
        return NODE_OK;
    case SUPER_NO_UNIT:
        return NODE_ERROR_NOT_FOUND;
    case SUPER_REFUSED:
        return NODE_ERROR_DENIED;
    case SUPER_BUSY:
        return NODE_ERROR_EXISTS;
    default:
        return NODE_ERROR_INVALID;
    }
}

static bool word_is(const char *text, size_t n, const char *word)
{
    return strlen(word) == n && !memcmp(text, word, n);
}

// "kill NAME", "restart NAME", "start NAME"
static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    size_t verb = 0;
    while (verb < n && text[verb] != ' ')
        verb++;
    if (verb + 1 >= n)
        return NODE_ERROR_INVALID;
    const char *name = text + verb + 1;
    size_t length = n - verb - 1;
    enum super_command what;
    if (word_is(text, verb, "kill"))
        what = SUPER_CMD_KILL;
    else if (word_is(text, verb, "restart"))
        what = SUPER_CMD_RESTART;
    else if (word_is(text, verb, "start"))
        what = SUPER_CMD_START;
    else
        return NODE_ERROR_INVALID;
    for (unsigned u = 0; u < L.units; u++) {
        if (word_is(name, length, L.unit[u].m->service))
            return command((int)u, what);
    }
    return NODE_ERROR_NOT_FOUND;
}

static enum node_error machine_control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // reboot is not here yet.
    if (!word_is(text, n, "poweroff"))
        return warm_command(text, n);
    super_shutdown(&L.super, launcher_now());
    launcher_kick();
    return NODE_OK;
}

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    for (unsigned u = 0; u < L.units; u++)
        nodetree_printf(out, "%s %s restarts %u\n", L.unit[u].m->service,
                        super_state_name(L.super.unit[u].state), L.super.unit[u].restarts);
    nodetree_printf(out, "warm %u\n", warm_count());
}

// ---- /proc/N ----

// The files of one process: ctx is its ref (<internal.h>).
static struct handle domain_of(int ref, const char **name, uint64_t *pid, const char **state,
                               unsigned *priority)
{
    if (ref >= REF_CHILD) {
        const struct child *c = &L.child[ref - REF_CHILD];
        *name = c->name;
        *pid = c->pid;
        *state = "running";
        *priority = 0;
        return c->domain;
    }
    const struct unit *unit = &L.unit[ref];
    *name = unit->m->service;
    *pid = unit->pid;
    *state = super_state_name(L.super.unit[ref].state);
    *priority = unit->m->priority > 0 ? (unsigned)unit->m->priority : SERVICE_PRIORITY;
    return unit->domain;
}

static void process_status(void *ctx, struct nodetree_text *out)
{
    const char *name, *state;
    uint64_t pid;
    unsigned priority;
    struct handle domain = domain_of(unit_of(ctx), &name, &pid, &state, &priority);
    struct vx_domain_status s = {};
    vx_domain_info(domain, &s);
    // Name, pid, state, CPU time in ms, pages, priority: only what is known.
    nodetree_printf(out, "%s %llu %s %llu %llu %u\n", name, (unsigned long long)pid, state,
                    (unsigned long long)(s.cpu_ns / 1000000), (unsigned long long)s.pages,
                    priority);
}

static void quoted(struct nodetree_text *out, const char *word)
{
    char text[256];
    size_t n = textrec_quote(text, sizeof text, word, strlen(word));
    nodetree_text_add(out, text, n < sizeof text ? n : sizeof text);
}

// A child's arguments are its parent's to know: only its name is given.
static void process_args(void *ctx, struct nodetree_text *out)
{
    int ref = unit_of(ctx);
    if (ref >= REF_CHILD) {
        quoted(out, L.child[ref - REF_CHILD].name);
    } else {
        const struct manifest *m = L.unit[ref].m;
        quoted(out, m->program);
        for (unsigned i = 0; i < m->arg_count; i++) {
            nodetree_text_add(out, " ", 1);
            quoted(out, m->args[i]);
        }
    }
    nodetree_text_add(out, "\n", 1);
}

static enum node_error process_control(void *ctx, const char *text, size_t n)
{
    if (!word_is(text, n, "kill"))
        return NODE_ERROR_INVALID;
    int ref = unit_of(ctx);
    // A service's end is its policy's; a child has none.
    return ref >= REF_CHILD ? ref_kill(ref) : command(ref, SUPER_CMD_KILL);
}

static enum node_error process_note(void *ctx, const char *text, size_t n)
{
    return n <= VX_NOTE_MAX ? ref_note(unit_of(ctx), text, n, false) : NODE_ERROR_INVALID;
}

static enum node_error group_note(void *ctx, const char *text, size_t n)
{
    return n <= VX_NOTE_MAX ? ref_note(unit_of(ctx), text, n, true) : NODE_ERROR_INVALID;
}

static struct treenode *process_dir(int ref, uint64_t pid)
{
    char name[24];
    struct treenode *dir = nodetree_add_dir(L.proc, name_of(pid, name));
    if (!dir)
        return nullptr;
    nodetree_add_text(dir, "status", process_status, nullptr, unit_ctx(ref));
    nodetree_add_text(dir, "args", process_args, nullptr, unit_ctx(ref));
    nodetree_add_text(dir, "ctl", nullptr, process_control, unit_ctx(ref));
    nodetree_add_text(dir, "note", nullptr, process_note, unit_ctx(ref));
    nodetree_add_text(dir, "notepg", nullptr, group_note, unit_ctx(ref));
    nodetree_changed(L.proc);
    return dir;
}

void tree_process_add(int u)
{
    L.unit[u].proc_dir = process_dir(u, L.unit[u].pid);
}

void tree_child_add(struct child *c)
{
    c->dir = process_dir(REF_CHILD + (int)(c - L.child), c->pid);
}

void tree_process_remove(int u)
{
    struct unit *unit = &L.unit[u];
    if (unit->proc_dir)
        nodetree_remove(unit->proc_dir);
    if (unit->srv_node)
        nodetree_remove(unit->srv_node);
    unit->proc_dir = unit->srv_node = nullptr;
}

// The unit whose badge the session was made with, or -1.
static int poster_unit(const struct nodetree_session *s)
{
    const struct grant *who = grant_find(&L.grants, nodetree_session_grant(s));
    return who && who->client && who->client <= L.units ? (int)who->client - 1 : -1;
}

static enum node_error register_child(void *ctx, struct nodetree_session *from, const char *name,
                                      struct handle object, struct handle page,
                                      struct handle signal, struct treenode **made)
{
    (void)ctx;
    (void)made; // a process stays listed until it ends, whoever registered it
    return child_add(poster_unit(from), name, object, page, signal);
}

// ---- /srv ----

// A connection to a posted service: a badge of its endpoint, recorded to whoever
// asked, so that it goes when they do.
static enum vx_status connect(void *ctx, uint32_t rights, uint64_t ticket, struct handle *out)
{
    int u = unit_of(ctx);
    struct nodetree_session *caller = nodetree_caller(L.tree);
    int asker = caller ? poster_unit(caller) : -1;
    static struct job_write write;
    (void)rights; // of the /srv node: the service's tree is all of it
    uint32_t all = NODE_ALL_RIGHTS;
    if (asker >= 0 && !L.unit[asker].m->loads)
        all &= ~(uint32_t)NODE_RIGHTS_EXEC;
    struct handle badge;
    int32_t result =
        badge_for((uint32_t)u, (uint64_t)(asker + 1), "/", all, nullptr, 0, &badge, &write);
    if (result)
        return (enum vx_status) - result;
    if (write.server < 0) {
        *out = badge;
        return VX_OK;
    }
    worker_connect(ticket, badge, &write);
    launcher_kick();
    return VX_WOULD_BLOCK;
}

void tree_srv_add(int u)
{
    struct unit *unit = &L.unit[u];
    if (unit->m->srv && unit->endpoint.value && !unit->srv_node)
        unit->srv_node = nodetree_add_service(nodetree_at(L.tree, "/srv"), unit->m->service,
                                              connect, unit_ctx(u));
}

// ---- /srv posts by programs ----

// A call on an endpoint nobody serves fails at once; a live one is not waited
// for.
static bool served(struct handle object)
{
    static const struct vx_msg nothing = {};
    struct handle call = {};
    enum vx_status status = vx_call_start(object, &nothing, launcher_now() + SUPER_SECOND, &call);
    if (status == VX_OK) {
        struct vx_msg reply = {};
        status = vx_call_result(call, &reply);
        for (uint32_t i = 0; status == VX_OK && i < reply.handles && i < reply.words; i++) {
            struct handle h = {reply.word[reply.words - reply.handles + i]};
            vx_close(&h);
        }
        vx_close(&call);
    }
    return status != VX_REVOKED; // a closed endpoint
}

static void posted_free(void *ctx)
{
    struct post *p = ctx;
    vx_close(&p->object);
    p->node = nullptr;
}

// The posted capability itself, to whoever asks.
static enum vx_status connect_posted(void *ctx, uint32_t rights, uint64_t ticket,
                                     struct handle *out)
{
    (void)rights;
    (void)ticket;
    struct post *p = ctx;
    if (!served(p->object)) {
        nodetree_remove(p->node); // it vanishes with its server
        return VX_REVOKED;
    }
    struct vx_info_result info = {};
    enum vx_status status = vx_info(p->object, &info);
    uint32_t call = VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL;
    return status == VX_OK ? vx_duplicate(p->object, info.rights & call, out) : status;
}

// Names are exclusive, but one whose server has died is free again.
static enum node_error post(void *ctx, struct nodetree_session *from, const char *name,
                            struct handle object, struct handle page, struct handle signal,
                            struct treenode **made)
{
    (void)ctx;
    (void)from;
    if (page.value)
        vx_close(&page);
    if (signal.value)
        vx_close(&signal);
    enum node_error result = NODE_OK;
    for (unsigned u = 0; u < L.units; u++) {
        // A service's name is its own, also while it is down.
        if (L.unit[u].m->srv && !strcmp(L.unit[u].m->service, name))
            result = NODE_ERROR_EXISTS;
    }
    struct post *p = nullptr;
    for (unsigned i = 0; i < POSTS_MAX; i++) {
        struct post *at = &L.post[i];
        if (at->node && !served(at->object))
            nodetree_remove(at->node);
        if (!at->node && !at->object.value && !p)
            p = at;
    }
    char path[NODE_MAX_NAME + 8];
    size_t n = vx_snprintf(path, sizeof path, "/srv/%s", name);
    path[n < sizeof path ? n : sizeof path - 1] = '\0';
    if (!result && nodetree_at(L.tree, path))
        result = NODE_ERROR_EXISTS;
    if (!result && (!p || !object.value))
        result = p ? NODE_ERROR_INVALID : NODE_ERROR_NO_SPACE;
    struct treenode *node = nullptr;
    if (!result) {
        p->object = object;
        node = nodetree_add_service(nodetree_at(L.tree, "/srv"), name, connect_posted, p);
        if (!node) {
            p->object = (struct handle){};
            result = NODE_ERROR_NO_SPACE;
        }
    }
    if (result) {
        if (object.value)
            vx_close(&object);
        return result;
    }
    p->node = *made = node;
    nodetree_on_free(node, posted_free, p);
    return NODE_OK;
}

// ---- crash records ----

static void crash_text(void *ctx, struct nodetree_text *out)
{
    const struct crash_record *r = crash_find(&L.crash, (uint64_t)(uintptr_t)ctx);
    if (!r)
        return;
    size_t n = crash_format(&L.crash, r, nullptr, 0);
    char *text = vx_alloc(n ? n : 1);
    if (!text)
        return;
    crash_format(&L.crash, r, text, n);
    nodetree_text_add(out, text, n);
    vx_free(text);
}

void tree_crash_add(uint64_t number)
{
    // Those the store has dropped to make room go from the tree.
    unsigned free = CRASH_RECORDS;
    for (unsigned i = 0; i < CRASH_RECORDS; i++) {
        if (L.crash_node[i] && !crash_find(&L.crash, L.crash_number[i])) {
            nodetree_remove(L.crash_node[i]);
            L.crash_node[i] = nullptr;
        }
        if (L.crash_node[i] && L.crash_number[i] == number)
            return; // merged into one that is there
        if (!L.crash_node[i])
            free = i;
    }
    char name[24];
    if (free < CRASH_RECORDS) {
        L.crash_node[free] = nodetree_add_text(L.crash_dir, name_of(number, name), crash_text,
                                               nullptr, (void *)(uintptr_t)number);
        L.crash_number[free] = number;
        nodetree_changed(L.crash_dir);
    }
}

// ---- /proc/cpu and /proc/memory ----

static const volatile struct vx_support *support(void)
{
    return (const void *)VX_SUPPORT_PAGE;
}

static void memory_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "total %llu\nfree %llu\n",
                    (unsigned long long)(support()->frames_total * PAGE),
                    (unsigned long long)(support()->frames_free * PAGE));
}

// The share of the cores' time that was not idle since the last sample.
static void sample(void)
{
    uint64_t busy = 0, now = launcher_now(), cores = support()->cores;
    for (uint64_t i = 0; i < cores; i++) {
        const volatile struct vx_support_core *c = &support()->core[i];
        uint64_t before, ns;
        do {
            before = c->sequence;
            ns = c->busy_ns + c->running;
        } while (before % 2 || before != c->sequence);
        busy += ns;
    }
    uint64_t span = (now - L.cpu_at) * cores, used = busy - L.cpu_ns;
    L.cpu_busy = span && used < span ? (uint32_t)(used * 100 / span) : 100;
    L.cpu_at = now;
    L.cpu_ns = busy;
}

static void sample_fire(struct dispatch_timer *t)
{
    uint32_t was = L.cpu_busy;
    sample();
    if (L.cpu_busy != was)
        nodetree_ready(L.tree, &L.cpu_source);
    dispatch_timer_arm(&L.loop, t, launcher_now() + SAMPLE_PERIOD, SAMPLE_PERIOD / 10, sample_fire);
}

struct cpu_reader {
    uint32_t told;
    bool any;
};

static enum node_error cpu_open(void *ctx, void **open)
{
    (void)ctx;
    struct cpu_reader *r = vx_alloc(sizeof *r);
    if (!r)
        return NODE_ERROR_NO_SPACE;
    *open = r;
    if (!L.cpu_open++) {
        sample();
        dispatch_timer_arm(&L.loop, &L.cpu_timer, launcher_now() + SAMPLE_PERIOD,
                           SAMPLE_PERIOD / 10, sample_fire);
    }
    return NODE_OK;
}

static void cpu_close(void *ctx, void *open)
{
    (void)ctx;
    vx_free(open);
    if (!--L.cpu_open)
        dispatch_timer_cancel(&L.loop, &L.cpu_timer);
}

// "busy N": sampled once a second while open. A reader that has had a value and
// reads from the start again waits for another.
static enum node_error cpu_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                uint32_t max, uint32_t *count)
{
    (void)ctx;
    struct cpu_reader *r = open;
    if (!offset && r->any && r->told == L.cpu_busy)
        return NODE_ERROR_WOULD_BLOCK;
    char text[24];
    size_t n = vx_snprintf(text, sizeof text, "busy %u\n", L.cpu_busy);
    *count = 0;
    if (offset < n) {
        *count = n - offset < max ? (uint32_t)(n - offset) : max;
        memcpy(buffer, text + offset, *count);
    }
    r->told = L.cpu_busy;
    r->any = true;
    return NODE_OK;
}

static const struct nodetree_file_ops cpu_ops = {
    .open = cpu_open, .close = cpu_close, .read = cpu_read};

// ---- the whole ----

// /env/<service>/NAME, the value NUL-terminated (system §7.1).
static void environment(struct treenode *env)
{
    for (unsigned u = 0; u < L.units; u++) {
        const struct manifest *m = L.unit[u].m;
        struct treenode *dir = nodetree_add_dir(env, m->service);
        for (unsigned i = 0; dir && i < m->env_count; i++) {
            const char *value = m->env[i];
            char name[MANIFEST_NAME_MAX + 1] = {};
            size_t n = 0;
            while (value[n] && value[n] != '=')
                n++;
            if (n > MANIFEST_NAME_MAX)
                continue;
            memcpy(name, value, n);
            value += n + 1;
            nodetree_add_bytes(dir, name, value, strlen(value) + 1, 0);
        }
    }
}

void tree_setup(void)
{
    L.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!L.tree || vx_endpoint_create(&L.endpoint) != VX_OK)
        vx_exits(2, "launcher: no tree");
    struct treenode *root = nodetree_root(L.tree);
    L.proc = nodetree_add_dir(root, "proc");
    struct treenode *srv = nodetree_add_dir(root, "srv");
    struct treenode *env = nodetree_add_dir(root, "env");
    struct treenode *svc = nodetree_add_dir(root, "svc");
    struct treenode *launcher = svc ? nodetree_add_dir(svc, "launcher") : nullptr;
    struct treenode *machine = svc ? nodetree_add_dir(svc, "machine") : nullptr;
    L.crash_dir = launcher ? nodetree_add_dir(launcher, "crash") : nullptr;
    if (!L.proc || !srv || !env || !machine || !L.crash_dir)
        vx_exits(2, "launcher: no tree");
    nodetree_add_text(launcher, "status", status, nullptr, nullptr);
    nodetree_add_text(launcher, "ctl", nullptr, control, nullptr);
    nodetree_add_text(machine, "ctl", nullptr, machine_control, nullptr);
    warm_setup(machine);
    push_setup(launcher);
    nodetree_add_text(L.proc, "memory", memory_text, nullptr, nullptr);
    nodetree_set_post(L.proc, register_child, nullptr);
    nodetree_set_post(srv, post, nullptr);
    struct treenode *cpu = nodetree_add_file(L.proc, "cpu", &cpu_ops, nullptr);
    if (cpu)
        nodetree_set_source(cpu, &L.cpu_source);
    environment(env);
    node_files_setup(root);
    update_setup(launcher);

    // Lazily: only what a record needs is ever paid for.
    struct handle arena = {};
    uint64_t at = 0;
    if (vx_mem_create(CRASH_BYTES / PAGE, 0, 0, &arena) != VX_OK ||
        vx_map(vx_self(), arena, 0, CRASH_BYTES, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
        vx_exits(2, "launcher: no room for crash records");
    vx_close(&arena);
    crash_store_init(&L.crash, (char *)(uintptr_t)at, CRASH_BYTES);

    if (nodeserve_start(&L.serve, &(struct nodeserve_config){.self = vx_self(),
                                                             .endpoint = L.endpoint,
                                                             .tree = L.tree,
                                                             .dispatcher = &L.loop}) != VX_OK)
        vx_exits(2, "launcher: cannot serve");
}
