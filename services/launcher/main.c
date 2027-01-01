// SPDX-License-Identifier: BSD-2-Clause
// The launcher (system §7.3): reads the manifests, checks them as a set, then
// does what lib/super says for as long as the system runs. Started with the boot
// image and the log (VX_START_BOOT_IMAGE, VX_START_LOG) and the authority to
// make executable memory.
#include <bootimg/bootimg.h>
#include <remoteset/remoteset.h>
#include "heartbeat.h"
#include "internal.h"
#include "update.h"
#include "warm.h"

struct launcher L;

uint64_t launcher_now(void)
{
    return L.loop.config.now(L.loop.config.ctx);
}

static const char *name_of(int u)
{
    return u < 0 ? "launcher" : L.unit[u].m->service;
}

static void say(const struct super_action *a)
{
    const char *name = name_of(a->unit);
    switch (a->log) {
    case SUPER_LOG_SILENT:
        vx_print("launcher: %s has not answered, and holds its users", name);
        break;
    case SUPER_LOG_SILENT_KILL:
        vx_print("launcher: %s never answered", name);
        break;
    case SUPER_LOG_ENDED:
        break; // unit_release said how
    case SUPER_LOG_FAILED:
        vx_print("launcher: %s failed: restarted too often", name);
        break;
    case SUPER_LOG_RETRY:
        vx_print("launcher: %s is tried again", name);
        break;
    case SUPER_LOG_KILL_REFUSED:
        vx_print("launcher: %s is the hardware service: not killed", name);
        break;
    case SUPER_LOG_SHUTDOWN_LATE:
        vx_print("launcher: %s did not take its shutdown line", name);
        break;
    case SUPER_LOG_NONE:
        break;
    }
}

static void act(const struct super_action *a)
{
    int u = a->unit;
    bool current = u >= 0 && L.unit[u].instance == a->instance;
    switch (a->kind) {
    case SUPER_ACT_START:
        L.unit[u].instance = a->instance;
        unit_start(u);
        break;
    case SUPER_ACT_PROBE:
    case SUPER_ACT_PING:
        if (current)
            unit_probe(u);
        break;
    case SUPER_ACT_KILL:
        if (current)
            unit_kill(u, a->code);
        break;
    case SUPER_ACT_RELEASE:
        if (current)
            unit_release(u);
        break;
    case SUPER_ACT_HOLD: // units_hold, from what super knows now
        break;
    case SUPER_ACT_HEARTBEAT:
        launcher_heartbeat_send();
        break;
    case SUPER_ACT_SHUTDOWN_WRITE:
        if (current)
            L.unit[u].shutdown_due = true;
        break;
    case SUPER_ACT_RESET:
        // The reset runs the quiesce list, which stops what its driver left
        // running. With no reset to ask for, the launcher's end ends the system.
        vx_print("launcher: reset: %s cannot go on", name_of(u));
        if (L.reset.value)
            (void)vx_trap_call(L.reset, VX_TRAP_RESET, nullptr, 0);
        vx_exits(2, "a reset is due");
    case SUPER_ACT_LAUNCH_DONE:
        L.exit_code = a->code;
        vx_print("launcher: the launch is done, code %llu", (unsigned long long)a->code);
        super_shutdown(&L.super, launcher_now());
        break;
    case SUPER_ACT_SHUTDOWN_DONE:
        vx_print("launcher: all is stopped");
        warm_shutdown_done();
        update_shutdown_done();
        vx_exits(L.exit_code, "stopped");
    case SUPER_ACT_LOG:
        say(a);
        break;
    }
}

static void deadline_fire(struct dispatch_timer *t)
{
    (void)t;
    super_tick(&L.super, launcher_now());
    launcher_pump();
}

void launcher_pump(void)
{
    struct super_action a;
    do {
        while (super_next(&L.super, &a))
            act(&a);
    } while (worker_feed());
    units_hold();
    uint64_t at = super_next_deadline(&L.super);
    if (at == SUPER_NEVER)
        dispatch_timer_cancel(&L.loop, &L.deadline);
    else
        dispatch_timer_arm(&L.loop, &L.deadline, at, SUPER_SECOND / 100, deadline_fire);
}

static void soon_fire(struct dispatch_timer *t)
{
    (void)t;
    launcher_pump();
}

void launcher_kick(void)
{
    dispatch_timer_arm(&L.loop, &L.soon, 0, 0, soon_fire);
}

// ---- the manifests ----

#define MANIFEST_DIR "manifests/"

static const struct manifest *manifests[MANIFEST_SET_MAX];
static const char *programs[MANIFEST_SET_MAX];

[[noreturn]] static void stop(const struct manifest_error *e)
{
    vx_print("launcher: %s:%u: %s", e->file, e->line, e->message);
    vx_exits(1, "a bad manifest");
}

// The name of an entry under a directory of the image, as a string, or null.
static const char *under(const struct bootimg_entry *e, const char *dir)
{
    size_t n = strlen(dir);
    if (e->name_length <= n || memcmp(e->name, dir, n))
        return nullptr;
    char *name = vx_alloc(e->name_length - n + 1);
    if (!name)
        vx_exits(2, "launcher: no memory");
    memcpy(name, e->name + n, e->name_length - n);
    return name;
}

static size_t read_manifests(unsigned *program_count)
{
    size_t count = 0;
    struct bootimg_entry e;
    for (uint32_t i = 0; bootimg_entry(L.image, L.image_size, i, &e); i++) {
        const char *program = under(&e, "bin/");
        if (program && *program_count < MANIFEST_SET_MAX)
            programs[(*program_count)++] = program;
        if (!under(&e, MANIFEST_DIR))
            continue;
        char *file = vx_alloc(e.name_length + 1);
        struct manifest *m = vx_alloc(sizeof *m);
        char *scratch = vx_alloc((size_t)e.size + 1);
        if (!file || !m || !scratch || count == MANIFEST_SET_MAX)
            vx_exits(2, "launcher: too many manifests");
        memcpy(file, e.name, e.name_length);
        struct manifest_error error;
        if (!manifest_parse(m, file, (const char *)e.data, e.size, scratch, &error))
            stop(&error);
        manifests[count++] = m;
    }
    return count;
}

static int unit_of(const char *service)
{
    for (unsigned i = 0; i < L.units; i++) {
        if (!strcmp(L.unit[i].m->service, service))
            return (int)i;
    }
    return -1;
}

static void add_dep(struct unit *unit, int on, bool optional)
{
    for (unsigned i = 0; i < unit->deps; i++) {
        if (unit->dep[i].unit == on) {
            unit->dep[i].optional &= optional;
            return;
        }
    }
    unit->dep[unit->deps++] = (struct super_dep){(uint16_t)on, optional};
}

static void add_units(void)
{
    static const char *const builtins[] = {"env", "proc", "srv"};
#define NAME_OF(name) #name,
    static const char *const remote[] = {REMOTE_SET_SERVICES(NAME_OF)};
#undef NAME_OF
    const unsigned remotes = sizeof remote / sizeof *remote;
    unsigned program_count = 0;
    size_t count = read_manifests(&program_count);
    static uint16_t order[MANIFEST_SET_MAX];
    struct manifest_error error;
    const struct manifest_world world = {.builtins = builtins,
                                         .builtin_count = 3,
                                         .programs = programs,
                                         .program_count = program_count,
                                         .remote = remote,
                                         .remote_count = remotes};
    if (!count)
        vx_exits(1, "launcher: no manifests in the boot image");
    if (!manifest_set_check(manifests, count, &world, order, &error))
        stop(&error);
    if (count > UNITS_MAX)
        vx_exits(1, "launcher: more services than it can run");
    // Units in start order, so that lib/super's indices are too.
    for (size_t i = 0; i < count; i++) {
        struct unit *unit = &L.unit[i];
        unit->m = manifests[order[i]];
        unit->bootfs = manifest_has(unit->m, MANIFEST_RES_BOOTFS);
        unit->probe_source = unit->held_source = -1;
    }
    L.units = (unsigned)count;
    int bootfs = -1;
    for (unsigned i = 0; i < L.units; i++) {
        if (L.unit[i].bootfs)
            bootfs = (int)i;
    }
    if (bootfs < 0)
        vx_exits(1, "launcher: no service has 'resource bootfs'");

    for (unsigned i = 0; i < L.units; i++) {
        struct unit *unit = &L.unit[i];
        const struct manifest *m = unit->m;
        for (unsigned k = 0; k < m->wire_count; k++) {
            int on = unit_of(m->wires[k].service);
            if (on >= 0)
                add_dep(unit, on, m->wires[k].flags & MANIFEST_OPTIONAL);
        }
        // Every other program comes from bootfs.
        if (!unit->bootfs)
            add_dep(unit, bootfs, false);
        if (m->exports) {
            if (vx_endpoint_create(&unit->endpoint) != VX_OK ||
                vx_duplicate(unit->endpoint, VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL,
                             &unit->admin) != VX_OK)
                vx_exits(2, "launcher: no endpoint");
        }
        unsigned flags = 0;
        if (m->exports)
            flags |= SUPER_EXPORTS;
        if (m->until)
            flags |= SUPER_UNTIL;
        if (manifest_has(m, MANIFEST_RES_MMIO))
            flags |= SUPER_HARDWARE;
        for (unsigned r = 0; r < remotes; r++) {
            if (!strcmp(m->service, remote[r]))
                flags |= SUPER_REMOTE;
        }
        if (m->app)
            flags |= SUPER_APP;
        if (m->shutdown_file)
            flags |= SUPER_SHUTDOWN_LINE;
        static const enum super_restart restarts[] = {SUPER_RESTART_NEVER, SUPER_RESTART_ON_FAILURE,
                                                      SUPER_RESTART_ALWAYS};
        if (super_add(&L.super, &(struct super_unit_config){.restart = restarts[m->restart],
                                                            .flags = flags,
                                                            .deps = unit->dep,
                                                            .dep_count = unit->deps}) != (int)i)
            vx_exits(2, "launcher: too many services");
    }
}

// The loop was woken: one of the two threads has finished.
static void woken(void *ctx)
{
    worker_done(ctx);
    update_done();
}

int vx_main(void)
{
    L.boot_image = vx_startup_handle(VX_START_BOOT_IMAGE);
    L.log = vx_startup_handle(VX_START_LOG);
    struct vx_info_result info;
    uint64_t at = 0;
    if (vx_info(L.boot_image, &info) != VX_OK ||
        vx_map(vx_self(), L.boot_image, 0, info.a * PAGE, 0, VX_MAP_READ, &at) != VX_OK)
        vx_exits(1, "launcher: no boot image");
    L.image = (const uint8_t *)(uintptr_t)at;
    L.image_size = info.a * PAGE;

    super_init(&L.super);
    grant_table_init(&L.grants, L.grant_record, GRANT_RECORDS);
    add_units();
    if (dispatch_init(&L.loop, &(struct dispatch_config){.woken = woken}) != VX_OK ||
        vx_endpoint_create(&L.kernel) != VX_OK ||
        dispatch_add(&L.loop, L.kernel, 1, kernel_ready, nullptr) < 0)
        vx_exits(2, "launcher: no loop");
    tree_setup();
    worker_start();
    update_start();
    vx_print("launcher: %u services", L.units);
    super_boot(&L.super, launcher_now());
    launcher_pump();
    dispatch_run(&L.loop);
    vx_exits(3, "launcher: the loop ended");
}
