// SPDX-License-Identifier: BSD-2-Clause
// Starting and ending an instance: its grant records and badges, the launch
// itself (system §7.1), the call that asks whether it answers, and answering for
// one that is down (§5.1).
#include <bootimg/bootimg.h>
#include <session/session.h>
#include <textrec/textrec.h>
#include <urt/startup.h>
#include "internal.h"

#define PROBE_WAIT (UINT64_C(30) * SUPER_SECOND)

static uint64_t client_of(int u)
{
    return (uint64_t)u + 1;
}

static bool live(const struct unit *unit)
{
    return unit->domain.value;
}

static const char *rights_text(uint32_t rights, char out[8])
{
    static const char letters[] = "rwcdxa"; // in the order of node.Rights
    size_t n = 0;
    for (unsigned i = 0; i < 6; i++) {
        if (rights >> i & 1)
            out[n++] = letters[i];
    }
    out[n] = '\0';
    return out;
}

static void grant_line(char out[COMMAND_MAX], const struct grant *g)
{
    char rights[8];
    size_t n = vx_snprintf(out, COMMAND_MAX, "grant %llu %s %s", (unsigned long long)g->id,
                           rights_text(g->rights, rights), g->path);
    size_t cursor = 0;
    const char *word;
    while (n < COMMAND_MAX - 1 && (word = grant_word(g, &cursor))) {
        out[n++] = ' ';
        // No newline comes from a manifest's line, and COMMAND_MAX holds them all.
        n += textrec_quote(out + n, COMMAND_MAX - n, word, strlen(word));
    }
    out[n < COMMAND_MAX ? n : COMMAND_MAX - 1] = '\0';
}

int32_t badge_for(uint32_t server, uint64_t client, const char *path, uint32_t rights,
                  const char *const *words, unsigned word_count, struct handle *badge,
                  struct job_write *write)
{
    *badge = (struct handle){};
    if (write)
        write->server = -1;
    uint64_t id = grant_add(&L.grants, server, client, path, rights, words, word_count);
    if (!id)
        return -(int32_t)VX_LIMIT;
    struct handle endpoint = server == SERVER_LAUNCHER ? L.endpoint : L.unit[server].endpoint;
    enum vx_status status = vx_badge_create(endpoint, id, badge);
    if (status == VX_OK && server == SERVER_LAUNCHER)
        status = nodeserve_grant(&L.serve, id, path, rights);
    if (status != VX_OK) {
        grant_drop(&L.grants, id);
        return -(int32_t)status;
    }
    // A server that runs is told now; one that does not is told when started.
    if (write && server != SERVER_LAUNCHER && live(&L.unit[server])) {
        write->server = (int)server;
        grant_line(write->text, grant_find(&L.grants, id));
    }
    return 0;
}

// ---- starting ----

void unit_start(int u)
{
    struct unit *unit = &L.unit[u];
    unit->faulted = unit->shutdown_due = false;
    if (unit->bootfs)
        unit_launch(u); // from the image: nothing to wait for
    else
        unit->start_due = true;
}

static enum vx_status registering(void *ctx, struct handle domain)
{
    int u = (int)(uintptr_t)ctx;
    uint64_t cookie = (uint64_t)L.unit[u].instance << 16 | (uint64_t)u;
    enum vx_status status = vx_fault_bind(domain, L.kernel, cookie);
    if (status == VX_OK)
        status = vx_domain_watch(domain, L.kernel, cookie);
    return status;
}

// The namespace of a manifest: before-members first, after-members last.
struct wiring {
    struct vx_ns_grant ns[VX_LAUNCH_NS];
    struct handle badge[VX_LAUNCH_NS];
    char path[VX_LAUNCH_NS][MANIFEST_NAME_MAX + 8];
    uint32_t count;
};

static int unit_named(const char *service)
{
    for (unsigned i = 0; i < L.units; i++) {
        if (!strcmp(L.unit[i].m->service, service))
            return (int)i;
    }
    return -1;
}

// The record path of a tree's subtree: "/" or "/sub".
static void subtree(char out[GRANT_PATH_MAX], const char *head, const char *sub)
{
    size_t n = vx_snprintf(out, GRANT_PATH_MAX, "%s%s%s", head, *sub ? "/" : "", sub);
    if (!*head && !*sub)
        n = vx_snprintf(out, GRANT_PATH_MAX, "/");
    out[n < GRANT_PATH_MAX ? n : GRANT_PATH_MAX - 1] = '\0';
}

// What one wire or resource of a manifest is: a server's subtree, and where.
struct want {
    uint32_t server, rights;
    char tree[GRANT_PATH_MAX];
    char mount[MANIFEST_NAME_MAX + 8];
    const char *mount_long; // a mount line's path
    bool create;
    unsigned order;    // 0 before, 1, 2 after
    const char *words; // the service whose `grant` lines are its words
};

enum { WANTS = MANIFEST_WIRES_MAX + 6 };

static unsigned wants(int u, struct want *out)
{
    const struct manifest *m = L.unit[u].m;
    bool admin = manifest_has(m, MANIFEST_RES_LAUNCHER);
    // Executable Memory from a server only as the manifest says (§11.7).
    uint32_t all = NODE_ALL_RIGHTS & ~(m->loads ? 0 : NODE_RIGHTS_EXEC);
    unsigned n = 0;
    for (unsigned k = 0; k < m->wire_count; k++) {
        const struct manifest_wire *w = &m->wires[k];
        struct want *want = &out[n];
        *want = (struct want){.rights = all,
                              .create = w->flags & MANIFEST_CREATE,
                              .order = w->flags & MANIFEST_BEFORE  ? 0
                                       : w->flags & MANIFEST_AFTER ? 2
                                                                   : 1};
        int server = unit_named(w->service);
        if (server >= 0) {
            want->server = (uint32_t)server;
            subtree(want->tree, "", w->sub);
        } else if (!strcmp(w->service, "proc")) {
            want->server = SERVER_LAUNCHER;
            // Create: registering what it launches (§7.3).
            want->rights = NODE_RIGHTS_READ | NODE_RIGHTS_CREATE | (admin ? NODE_RIGHTS_WRITE : 0);
            subtree(want->tree, "/proc", w->sub);
        } else if (!strcmp(w->service, "srv")) {
            want->server = SERVER_LAUNCHER;
            // Create and remove: posting, and withdrawing its own (§5.2).
            want->rights =
                NODE_RIGHTS_READ | NODE_RIGHTS_ATTACH | NODE_RIGHTS_CREATE | NODE_RIGHTS_REMOVE;
            subtree(want->tree, "/srv", w->sub);
        } else if (!strcmp(w->service, "env")) {
            continue; // below, its own
        } else {
            continue; // optional, and not there
        }
        if (w->name) {
            size_t length = vx_snprintf(want->mount, sizeof want->mount, "/svc/%s", w->name);
            want->mount[length < sizeof want->mount ? length : sizeof want->mount - 1] = '\0';
        } else {
            want->mount_long = w->path;
        }
        want->words = w->service;
        n++;
    }
    // Its environment (system §7.1) and the trees its resources name.
    bool env = m->env_count;
    for (unsigned k = 0; k < m->wire_count; k++)
        env |= !strcmp(m->wires[k].service, "env");
    if (env) {
        out[n] = (struct want){
            .server = SERVER_LAUNCHER, .rights = NODE_RIGHTS_READ, .order = 1, .mount = "/env"};
        subtree(out[n].tree, "/env", m->service);
        n++;
    }
    if (admin) {
        out[n++] = (struct want){.server = SERVER_LAUNCHER,
                                 .rights = NODE_RIGHTS_READ | NODE_RIGHTS_WRITE,
                                 .order = 1,
                                 .tree = "/svc/launcher",
                                 .mount = "/svc/launcher"};
    }
    if (manifest_has(m, MANIFEST_RES_MACHINE)) {
        out[n++] = (struct want){.server = SERVER_LAUNCHER,
                                 .rights = NODE_RIGHTS_READ | NODE_RIGHTS_WRITE,
                                 .order = 1,
                                 .tree = "/svc/machine",
                                 .mount = "/svc/machine"};
    }
    // The node files: each resource's directory, all at /node (M05-1 §3.4).
    static const struct {
        enum manifest_resource resource;
        uint32_t rights;
        const char *tree;
    } node[] = {
        {MANIFEST_RES_NODE_KEY, NODE_RIGHTS_READ, "/node/key"},
        {MANIFEST_RES_NODE_TRUST, NODE_RIGHTS_READ | NODE_RIGHTS_WRITE, "/node/trust"},
        {MANIFEST_RES_NODE_NET, NODE_RIGHTS_READ, "/node/net"},
    };
    for (unsigned k = 0; k < sizeof node / sizeof *node; k++) {
        if (!manifest_has(m, node[k].resource))
            continue;
        out[n] = (struct want){
            .server = SERVER_LAUNCHER, .rights = node[k].rights, .order = 1, .mount = "/node"};
        subtree(out[n].tree, node[k].tree, "");
        n++;
    }
    return n;
}

// The records of an instance, before the servers are told of them.
static unsigned record(int u, struct job_write *write)
{
    static struct want want[WANTS];
    unsigned n = wants(u, want), writes = 0;
    for (unsigned i = 0; i < n; i++) {
        const struct want *w = &want[i];
        const char *words[MANIFEST_GRANT_WORDS_MAX];
        unsigned count = 0;
        const struct manifest *m = L.unit[u].m;
        for (unsigned g = 0; w->words && g < m->grant_count; g++) {
            if (strcmp(m->grants[g].service, w->words))
                continue;
            for (unsigned k = 0; k < m->grants[g].count; k++)
                words[count++] = m->words[m->grants[g].first + k];
        }
        uint64_t id =
            grant_add(&L.grants, w->server, client_of(u), w->tree, w->rights, words, count);
        if (!id) {
            vx_print("launcher: %s: no grant record for %s", L.unit[u].m->service, w->tree);
            continue;
        }
        if (w->server == SERVER_LAUNCHER) {
            nodeserve_grant(&L.serve, id, w->tree, w->rights);
        } else if (live(&L.unit[w->server]) && writes < MANIFEST_WIRES_MAX) {
            write[writes].server = (int)w->server;
            grant_line(write[writes++].text, grant_find(&L.grants, id));
        }
    }
    return writes;
}

// The badges of the records just made, as the child's namespace.
static void wire(int u, struct wiring *out)
{
    static struct want want[WANTS];
    unsigned n = wants(u, want);
    out->count = 0;
    for (unsigned order = 0; order < 3; order++) {
        for (unsigned i = 0; i < n; i++) {
            const struct want *w = &want[i];
            if (w->order != order || out->count == VX_LAUNCH_NS)
                continue;
            uint32_t at = out->count;
            size_t cursor = 0;
            const struct grant *g;
            while ((g = grant_next(&L.grants, w->server, &cursor))) {
                if (g->client == client_of(u) && g->rights == w->rights &&
                    !strcmp(g->path, w->tree))
                    break;
            }
            struct handle endpoint =
                w->server == SERVER_LAUNCHER ? L.endpoint : L.unit[w->server].endpoint;
            if (!g || vx_badge_create(endpoint, g->id, &out->badge[at]) != VX_OK)
                continue;
            const char *mount = w->mount_long ? w->mount_long : out->path[at];
            if (!w->mount_long)
                memcpy(out->path[at], w->mount, sizeof w->mount);
            out->ns[at] =
                (struct vx_ns_grant){.handle = out->badge[at], .path = mount, .create = w->create};
            out->count++;
        }
    }
}

// The job to be done before a unit can be launched.
void unit_job(int u, struct job *job)
{
    struct unit *unit = &L.unit[u];
    *job = (struct job){.kind = JOB_START, .unit = u, .instance = unit->instance};
    job->writes = record(u, job->write);
    size_t n = vx_snprintf(job->fetch, sizeof job->fetch, "/bin/%s", unit->m->program);
    job->fetch[n < sizeof job->fetch ? n : sizeof job->fetch - 1] = '\0';
}

void unit_path(int u, char name[VX_IMAGE_PATH_MAX])
{
    size_t n = vx_snprintf(name, VX_IMAGE_PATH_MAX, "bin/%s", L.unit[u].m->program);
    name[n < VX_IMAGE_PATH_MAX ? n : VX_IMAGE_PATH_MAX - 1] = '\0';
}

static void failed(int u, const char *why, enum vx_status status)
{
    struct unit *unit = &L.unit[u];
    vx_print("launcher: %s: %s answered %u", unit->m->service, why, status);
    super_started(&L.super, launcher_now(), u, unit->instance, SUPER_START_FAILED);
}

void unit_launch(int u)
{
    struct unit *unit = &L.unit[u];
    const struct manifest *m = unit->m;
    unit->start_due = false;
    if (unit->held_source >= 0) {
        dispatch_remove(&L.loop, unit->held_source);
        unit->held_source = -1;
    }
    if (unit->bootfs)
        record(u, nullptr); // it is wired to nothing that needs telling

    static struct wiring w;
    wire(u, &w);

    // Its arguments: the manifest's, then what it is to serve to whom (§5.1).
    static const char *args[MANIFEST_ARGS_MAX + 65];
    static char lines[64][COMMAND_MAX];
    unsigned count = 0;
    for (unsigned i = 0; i < m->arg_count; i++)
        args[count++] = m->args[i];
    size_t cursor = 0;
    const struct grant *g;
    for (unsigned i = 0; i < 64 && (g = grant_next(&L.grants, (uint32_t)u, &cursor)); i++) {
        grant_line(lines[i], g);
        args[count++] = lines[i];
    }

    struct vx_grant_spec grants[5];
    unsigned granted = 0;
    if (unit->bootfs) {
        grants[granted++] = (struct vx_grant_spec){
            VX_START_BOOT_IMAGE, L.boot_image, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    }
    if (manifest_has(m, MANIFEST_RES_DEBUGLOG)) {
        grants[granted++] = (struct vx_grant_spec){
            VX_START_LOG, L.log, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    }

    // Which slot firmware booted, and from which partition (M05-3 §2).
    struct handle facts = vx_startup_handle(VX_START_BOOT_FACTS);
    if (manifest_has(m, MANIFEST_RES_BOOTDATA) && facts.value) {
        grants[granted++] = (struct vx_grant_spec){
            VX_START_BOOT_FACTS, facts, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    }

    // The hardware service is given the lease on all hardware, and told where
    // the firmware's tables start (§7.3). Of the lease the launcher keeps only a reset.
    struct handle lease = {};
    static char rsdp_line[32];
    uint64_t rsdp = 0;
    if (manifest_has(m, MANIFEST_RES_MMIO) && vx_lease_root(&lease, &rsdp) == VX_OK) {
        size_t n = vx_snprintf(rsdp_line, sizeof rsdp_line, "rsdp %llu", (unsigned long long)rsdp);
        if (n < sizeof rsdp_line)
            args[count++] = rsdp_line;
        grants[granted++] =
            (struct vx_grant_spec){VX_START_LEASE, lease, VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE};
        // What it keeps: to reset the machine if the hardware service ends.
        if (!L.reset.value)
            (void)vx_trap_create(lease, UINT64_C(1) << VX_TRAP_RESET, &L.reset);
    }

    char name[VX_IMAGE_PATH_MAX];
    struct vx_program program = {
        .name = m->service,
        .args = args,
        .arg_count = count,
        .authorities = VX_AUTH_LOG | (unit->bootfs ? VX_AUTH_MINT_EXEC : 0),
        .max_priority =
            m->priority > SERVICE_MAX_PRIORITY ? (uint32_t)m->priority : SERVICE_MAX_PRIORITY,
        .priority = m->priority > 0 ? (uint32_t)m->priority : SERVICE_PRIORITY,
        .stack_pages = m->stack > 16 ? m->stack : 16,
        .budget_pages = manifest_has(m, MANIFEST_RES_MMIO) ? HARDWARE_BUDGET : SERVICE_BUDGET,
        .grants = grants,
        .grant_count = granted,
        .ns = w.ns,
        .ns_count = w.count,
        .export = unit->endpoint,
        .images = &L.images,
        .started = registering,
        .ctx = (void *)(uintptr_t)u,
        .status = &unit->status,
        .notes = &unit->notes,
    };
    const char *why = "its program";
    enum vx_status status = VX_OK;
    if (unit->bootfs) {
        unit_path(u, name);
        struct bootimg_entry entry;
        if (bootimg_find(L.image, L.image_size, name, &entry)) {
            program.elf = entry.data;
            program.elf_size = entry.size;
        } else {
            status = VX_INVALID;
        }
    } else if (unit_path(u, name), vx_images_find(&L.images, name)) {
        program.image = name;
    } else {
        status = VX_INVALID;
    }
    if (status == VX_OK)
        status = vx_launch(vx_self(), &program, &unit->domain, &why);
    for (uint32_t i = 0; i < w.count; i++)
        vx_close(&w.badge[i]);
    if (lease.value)
        vx_close(&lease);
    if (status != VX_OK) {
        failed(u, why, status);
        return;
    }
    unit->pid = ++L.next_pid;
    tree_process_add(u);
    tree_srv_add(u);
    super_started(&L.super, launcher_now(), u, unit->instance, SUPER_START_OK);
}

// ---- ending ----

void unit_kill(int u, uint64_t code)
{
    struct unit *unit = &L.unit[u];
    if (unit->fault_token.value) {
        fault_answer(unit, code);
    } else if (live(unit)) {
        vx_domain_kill(unit->domain, code);
    } else {
        // Waiting for the worker: it has not been launched.
        unit->start_due = false;
        super_ended(&L.super, launcher_now(), u, unit->instance, code, SUPER_KILLED);
    }
}

static void revoke_later(uint32_t server, uint64_t cookie)
{
    if (L.revokes < REVOKES_MAX)
        L.revoke[L.revokes++] = (struct revoke){server, cookie};
}

void unit_release(int u)
{
    struct unit *unit = &L.unit[u];
    unit->start_due = unit->shutdown_due = false;
    unit_probe_cancel(u);
    if (live(unit)) {
        struct vx_exit end = {};
        if (vx_exit_read(vx_self(), unit->domain, unit->status, &end) == VX_OK) {
            static const char *const causes[] = {"lives", "exited", "faulted", "was killed",
                                                 "was ended by a note"};
            vx_print("launcher: %s %s, code %llu%s%s", unit->m->service, causes[end.cause],
                     (unsigned long long)end.code, end.message[0] ? ": " : "", end.message);
        }
        vx_close(&unit->domain);
        vx_close(&unit->status);
        vx_close(&unit->notes);
    }
    if (unit->fault_token.value)
        vx_token_drop(&unit->fault_token);
    // All it was handed goes before there is another instance (§7.3).
    for (size_t i = 0; i < L.grants.capacity; i++) {
        const struct grant *g = &L.grants.record[i];
        if (!g->id || g->client != client_of(u))
            continue;
        if (g->server == SERVER_LAUNCHER)
            nodeserve_revoke(&L.serve, g->id);
        else
            revoke_later(g->server, g->id);
    }
    grant_drop_client(&L.grants, client_of(u));
    tree_process_remove(u);
    unit->instance = 0;
}

// ---- is it there ----

static void probed(void *ctx, uint64_t bits)
{
    (void)bits;
    int u = (int)(uintptr_t)ctx;
    struct unit *unit = &L.unit[u];
    struct vx_msg reply = {};
    unit->probe_source = -1; // the dispatcher took it away
    enum vx_status status = vx_call_result(unit->probe, &reply);
    for (uint32_t i = 0; status == VX_OK && i < reply.handles && i < reply.words; i++) {
        struct handle h = {reply.word[reply.words - reply.handles + i]};
        vx_close(&h);
    }
    vx_close(&unit->probe);
    if (status == VX_OK)
        super_answered(&L.super, launcher_now(), u, unit->probe_instance);
    launcher_pump();
}

void unit_probe_cancel(int u)
{
    struct unit *unit = &L.unit[u];
    if (unit->probe_source >= 0)
        dispatch_remove(&L.loop, unit->probe_source);
    unit->probe_source = -1;
    if (unit->probe.value)
        vx_close(&unit->probe);
}

// A call with no session, which every server's carriage refuses at once: that
// is an answer.
void unit_probe(int u)
{
    struct unit *unit = &L.unit[u];
    if (unit->probe.value)
        return; // the last one has not been answered
    static const struct vx_msg nothing = {};
    if (vx_call_start(unit->endpoint, &nothing, launcher_now() + PROBE_WAIT, &unit->probe) != VX_OK)
        return;
    unit->probe_instance = unit->instance;
    int id = dispatch_call(&L.loop, unit->probe, probed, (void *)(uintptr_t)u);
    if (id < 0)
        vx_close(&unit->probe);
    unit->probe_source = id < 0 ? -1 : id;
}

// ---- answering for one that is down ----

// Refused as a server refuses a session it does not know: the client hears
// that its call never ran (§5.1).
static void refuse_ready(void *ctx, uint64_t bits)
{
    (void)bits;
    struct unit *unit = ctx;
    for (unsigned n = 0; n < 16; n++) {
        VX_INCOMING(in);
        if (vx_recv(unit->endpoint, &in, 1, 0) != VX_OK)
            return;
        for (uint32_t i = 0; i < in.msg.handles && i < in.msg.words; i++) {
            struct handle h = {in.msg.word[in.msg.words - in.msg.handles + i]};
            vx_close(&h);
        }
        if (!in.token.value)
            continue;
        const struct vx_msg no = {
            .tag = session_tag(SESSION_REFUSED, 8), .words = 1, .word = {SESSION_NO_SESSION}};
        if (vx_reply(&in.token, &no) != VX_OK && in.token.value)
            vx_token_drop(&in.token);
    }
}

// While a restart is due, or it starts, calls wait for the next instance. Once
// it is to stay down the launcher answers, so that nobody waits for ever.
void units_hold(void)
{
    for (unsigned u = 0; u < L.units; u++) {
        struct unit *unit = &L.unit[u];
        if (!unit->endpoint.value)
            continue;
        enum super_state state = L.super.unit[u].state;
        bool down = state == SUPER_FAILED || state == SUPER_STOPPED || state == SUPER_REBUILD ||
                    (state == SUPER_EXITED && !super_restart_due(&L.super, (int)u));
        if (down && unit->held_source < 0) {
            int id = dispatch_add(&L.loop, unit->endpoint, 1, refuse_ready, unit);
            unit->held_source = id < 0 ? -1 : id;
        } else if (!down && unit->held_source >= 0) {
            dispatch_remove(&L.loop, unit->held_source);
            unit->held_source = -1;
        }
    }
}
