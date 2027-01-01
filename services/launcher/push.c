// SPDX-License-Identifier: BSD-2-Clause
// Pushed files and pushed programs (M05-2; system §11.6, §11.7; remote loop R10,
// R12). /svc/launcher/push:
//
//   ctl    "begin stamp=S ITEM...", "commit", "abort", "warmboot", "confirm"
//   data   the items' bytes, one after another; closing it abandons them
//   run    the program to run and its arguments, each NUL-terminated; out must
//          be open first
//   out    what it prints, then the end; closing it kills the program
//   exit   "code=N cause=N message=..." once out has ended
//
// A push goes into memory of the launcher's own. It becomes a program only at
// commit, when every length, hash, build stamp and manifest has been checked,
// and then the writable mapping is gone before the handle loses MAP_WRITE, and
// nothing else ever had a handle (§11.6). Kernel and boot image go to the warm
// boot's files instead.
//
// A pushed program has no namespace, no boot image and no log memory. It has
// what its manifest names, if it has one, which lib/pushcheck holds to the log
// and the network; it may always write to the log, which is its output here.
#include <manifest/manifest.h>
#include <pushcheck/pushcheck.h>
#include <pushwire/pushwire.h>
#include <sha256/sha256.h>
#include "push.h"
#include "warm.h"

#define STORE_MAX 16
#define OUT_BYTES (64u * 1024)
#define COMMAND_BYTES 4096
#define POLL (SUPER_SECOND / 100)
#define WARM_DELAY (SUPER_SECOND / 2) // for the reply to leave before the stop
#define PUSH_CLIENT (UNITS_MAX + 1u)  // of the grant records of a run
#define RUN_BUDGET 4096               // pages
#define RUN_PRIORITY 4                // below a service's
#define RUN_MAX_PRIORITY 5
#define RUN_STACK 16
#define MANIFEST_BYTES 4096

// ---- what has been pushed ----

struct stored {
    char name[PUSH_NAME_MAX];
    struct handle memory; // no MAP_WRITE
    uint64_t size;
    uint8_t hash[32];
};

static struct stored store[STORE_MAX];

static struct stored *stored_named(const char *name)
{
    for (unsigned i = 0; i < STORE_MAX; i++) {
        if (store[i].memory.value && !strcmp(store[i].name, name))
            return &store[i];
    }
    return nullptr;
}

// ---- staging ----

struct piece {
    struct push_item item;
    enum push_kind kind;
    struct handle memory; // none for the warm boot's
    uint8_t *at;
    struct sha256 hash;
    uint64_t have;
};

// Each open of data and out has a number. A stage or a run belongs to the open
// that was last made when it began, and only that open's end ends it: a close
// that comes late is of nothing.
static uintptr_t opens, data_latest, out_latest; // 0: none, or taken

static struct {
    bool busy;
    uintptr_t owner; // of data
    unsigned count, current;
    struct piece piece[PUSH_ITEMS_MAX];
} stage;

static uint64_t pages_of(uint64_t size)
{
    return (size + PAGE - 1) / PAGE;
}

static unsigned warm_index(enum push_kind kind)
{
    return kind == PUSH_KERNEL ? WARM_KERNEL : kind == PUSH_BOOTFS ? WARM_BOOTFS : WARM_CMDLINE;
}

static bool is_warm(enum push_kind kind)
{
    return kind == PUSH_KERNEL || kind == PUSH_BOOTFS || kind == PUSH_CMDLINE;
}

static void abandon(void)
{
    for (unsigned i = 0; i < stage.count; i++) {
        struct piece *p = &stage.piece[i];
        if (p->at)
            (void)vx_unmap(vx_self(), (uintptr_t)p->at, pages_of(p->item.size) * PAGE);
        if (p->memory.value)
            vx_close(&p->memory);
        if (stage.busy && is_warm(p->kind))
            warm_discard(warm_index(p->kind));
        *p = (struct piece){};
    }
    stage.busy = false;
    stage.count = stage.current = 0;
}

// This build, as every image of it says.
static void own_stamp(char out[17])
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    size_t n = vx_snprintf(out, 17, "%016llx", (unsigned long long)support->abi_stamp);
    out[n < 17 ? n : 16] = '\0';
}

// "stamp=S ITEM...", words apart by one space.
static enum node_error begin(char *words)
{
    abandon();
    if (!data_latest)
        return NODE_ERROR_INVALID; // nothing would abandon it
    stage.owner = data_latest;
    data_latest = 0;
    char stamp[17];
    own_stamp(stamp);
    char *item = words;
    while (*item && *item != ' ')
        item++;
    if (*item)
        *item++ = '\0';
    if (strncmp(words, "stamp=", 6))
        return NODE_ERROR_INVALID;
    if (strcmp(words + 6, stamp)) {
        vx_print("launcher: push refused: built for %s, this system is %s", words + 6, stamp);
        return NODE_ERROR_UNSUPPORTED;
    }
    uint64_t total = 0;
    stage.busy = true;
    while (*item) {
        char *next = item;
        while (*next && *next != ' ')
            next++;
        if (*next)
            *next++ = '\0';
        if (stage.count == PUSH_ITEMS_MAX)
            goto bad;
        struct piece *p = &stage.piece[stage.count];
        if (!push_item_parse(item, &p->item))
            goto bad;
        p->kind = push_kind_of(p->item.name);
        for (unsigned i = 0; i < stage.count; i++) {
            if (!strcmp(stage.piece[i].item.name, p->item.name))
                goto bad;
        }
        stage.count++;
        sha256_init(&p->hash);
        if (is_warm(p->kind)) {
            warm_discard(warm_index(p->kind));
        } else {
            total += p->item.size;
            uint64_t at = 0;
            if (total > PUSH_TOTAL_MAX ||
                (p->kind == PUSH_MANIFEST && p->item.size >= MANIFEST_BYTES) ||
                vx_mem_create(pages_of(p->item.size), VX_MEM_EXEC, 0, &p->memory) != VX_OK ||
                vx_map(vx_self(), p->memory, 0, pages_of(p->item.size) * PAGE, 0,
                       VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK) {
                abandon();
                return NODE_ERROR_NO_SPACE;
            }
            p->at = (uint8_t *)(uintptr_t)at;
        }
        item = next;
    }
    if (stage.count)
        return NODE_OK;
bad:
    abandon();
    return NODE_ERROR_INVALID;
}

static enum node_error take(const uint8_t *data, uint32_t size)
{
    if (!stage.busy)
        return NODE_ERROR_INVALID;
    while (size) {
        if (stage.current == stage.count)
            goto bad;
        struct piece *p = &stage.piece[stage.current];
        uint64_t left = p->item.size - p->have;
        uint32_t n = size < left ? size : (uint32_t)left;
        sha256_update(&p->hash, data, n);
        if (is_warm(p->kind)) {
            enum node_error e = warm_stage(warm_index(p->kind), p->have, data, n);
            if (e != NODE_OK) {
                abandon();
                return e;
            }
        } else {
            memcpy(p->at + p->have, data, n);
        }
        p->have += n;
        data += n;
        size -= n;
        if (p->have == p->item.size)
            stage.current++;
    }
    return NODE_OK;
bad:
    abandon();
    return NODE_ERROR_NO_SPACE;
}

static bool manifest_allowed(const struct piece *p)
{
    static char scratch[MANIFEST_BYTES + 1];
    static struct manifest m;
    struct manifest_error error;
    const char *program = p->item.name + strlen("manifests/");
    if (!manifest_parse(&m, p->item.name, (const char *)p->at, p->item.size, scratch, &error)) {
        vx_print("launcher: push refused: %s:%u: %s", p->item.name, error.line, error.message);
        return false;
    }
    const char *why = push_manifest_refused(&m, program);
    if (why)
        vx_print("launcher: push refused: %s asks for %s", p->item.name, why);
    return !why;
}

// All of it, or none.
static enum node_error commit(void)
{
    if (!stage.busy)
        return NODE_ERROR_INVALID;
    char stamp[17], theirs[17];
    own_stamp(stamp);
    enum node_error e = NODE_OK;
    unsigned needed = 0;
    uint8_t hash[PUSH_ITEMS_MAX][32];
    for (unsigned i = 0; !e && i < stage.count; i++) {
        struct piece *p = &stage.piece[i];
        sha256_final(&p->hash, hash[i]);
        if (p->have != p->item.size || memcmp(hash[i], p->item.sha256, 32)) {
            vx_print("launcher: push refused: %s is not what was announced", p->item.name);
            e = NODE_ERROR_IO;
        } else if ((p->kind == PUSH_BIN || p->kind == PUSH_LIB) &&
                   (!push_stamp_find(p->at, p->item.size, theirs) || strcmp(theirs, stamp))) {
            vx_print("launcher: push refused: %s is not of this build", p->item.name);
            e = NODE_ERROR_UNSUPPORTED;
        } else if (p->kind == PUSH_MANIFEST && !manifest_allowed(p)) {
            e = NODE_ERROR_DENIED;
        }
        needed += !is_warm(p->kind) && !stored_named(p->item.name);
    }
    unsigned free = 0;
    for (unsigned i = 0; i < STORE_MAX; i++)
        free += !store[i].memory.value;
    if (!e && needed > free)
        e = NODE_ERROR_NO_SPACE;
    for (unsigned i = 0; !e && i < stage.count; i++) {
        struct piece *p = &stage.piece[i];
        if (is_warm(p->kind))
            continue;
        // No writable mapping, then no right to make one.
        if (vx_unmap(vx_self(), (uintptr_t)p->at, pages_of(p->item.size) * PAGE) != VX_OK ||
            vx_attenuate(p->memory, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ |
                                        VX_R_MEMORY_MAP_EXEC) != VX_OK) {
            e = NODE_ERROR_IO;
            break;
        }
        p->at = nullptr;
        struct stored *s = stored_named(p->item.name);
        for (unsigned k = 0; !s && k < STORE_MAX; k++) {
            if (!store[k].memory.value)
                s = &store[k];
        }
        if (s->memory.value)
            vx_close(&s->memory);
        *s = (struct stored){.memory = p->memory, .size = p->item.size};
        memcpy(s->name, p->item.name, sizeof s->name);
        memcpy(s->hash, hash[i], 32);
        p->memory = (struct handle){};
    }
    if (e) {
        abandon();
        return e;
    }
    uint64_t total = 0;
    for (unsigned i = 0; i < stage.count; i++)
        total += stage.piece[i].item.size;
    vx_print("launcher: pushed %u files, %llu bytes", stage.count, (unsigned long long)total);
    stage.busy = false; // the warm boot's files stay
    abandon();
    return NODE_OK;
}

// ---- the program that runs ----

static const struct ring_shape log_shape = {.flags = RING_OVERWRITE,
                                            .slot_size = VX_LOG_SLOT_SIZE,
                                            .slot_count = VX_LOG_SLOTS,
                                            .format = VX_LOG_FORMAT};

static struct {
    enum { IDLE, WIRING, RUNNING, ENDED } state;
    uint32_t serial; // of its child entry
    uintptr_t owner; // of out
    struct handle domain, status;
    uint64_t id; // as log records name it
    struct ring_reader log;
    uint64_t lost;
    char out[OUT_BYTES];
    size_t have;
    bool cut;
    char exit[VX_EXIT_MESSAGE_MAX + 64];
    struct nodetree_source source;
    struct dispatch_timer poll;

    // what it is launched from
    char name[PUSH_PROGRAM_MAX + 1];
    static_assert(VX_LAUNCH_NS >= 2);
    char words[COMMAND_BYTES];
    const char *arg[32];
    uint32_t args;
    struct manifest manifest;
    char scratch[MANIFEST_BYTES + 1];
    struct handle badge[4];
    char mount[4][MANIFEST_NAME_MAX + 8];
    struct vx_ns_grant ns[4];
    uint32_t wired;
    struct job_write write[4];
    unsigned writes;
    bool job_due;
} run;

// The grants of the run go with it, as a service's do with its instance.
static void unwire(void)
{
    for (size_t i = 0; i < L.grants.capacity; i++) {
        const struct grant *g = &L.grants.record[i];
        if (!g->id || g->client != PUSH_CLIENT)
            continue;
        if (g->server == SERVER_LAUNCHER)
            nodeserve_revoke(&L.serve, g->id);
        else if (L.revokes < REVOKES_MAX)
            L.revoke[L.revokes++] = (struct revoke){g->server, g->id};
    }
    grant_drop_client(&L.grants, PUSH_CLIENT);
    for (unsigned i = 0; i < run.wired; i++) {
        if (run.badge[i].value)
            vx_close(&run.badge[i]);
    }
    run.wired = run.writes = 0;
    run.job_due = false;
}

static void say(const char *text, size_t n)
{
    if (n > sizeof run.out - run.have) {
        run.cut = true;
        return;
    }
    memcpy(run.out + run.have, text, n);
    run.have += n;
}

// What the program has written to the log since the last look.
static void drain_log(void)
{
    struct vx_log_record r;
    bool any = false;
    while (ring_read(&run.log, &r)) {
        if (r.domain != (uint32_t)run.id)
            continue;
        say(r.text, r.length < sizeof r.text ? r.length : sizeof r.text);
        say("\n", 1);
        any = true;
    }
    if (run.log.dropped != run.lost) {
        run.lost = run.log.dropped;
        run.cut = true;
    }
    if (any)
        nodetree_ready(L.tree, &run.source);
}

static void poll_fire(struct dispatch_timer *t)
{
    if (run.state != RUNNING)
        return;
    drain_log();
    dispatch_timer_arm(&L.loop, t, launcher_now() + POLL, POLL / 4, poll_fire);
}

static void ended(const char *exit)
{
    size_t n = vx_snprintf(run.exit, sizeof run.exit, "%s", exit);
    run.exit[n < sizeof run.exit ? n : sizeof run.exit - 1] = '\0';
    if (run.cut)
        say("[output was lost]\n", 18);
    run.state = ENDED;
    dispatch_timer_cancel(&L.loop, &run.poll);
    unwire();
    nodetree_ready(L.tree, &run.source);
    launcher_kick();
}

void push_child_ended(const struct child *c)
{
    if (run.state != RUNNING || c->serial != run.serial)
        return;
    struct vx_exit end = {};
    (void)vx_exit_read(vx_self(), run.domain, run.status, &end);
    drain_log();
    for (char *m = end.message; *m; m++) {
        if (*m < ' ' || *m > '~')
            *m = '?';
    }
    char text[sizeof run.exit];
    size_t n = vx_snprintf(text, sizeof text, "code=%llu cause=%u message=%s",
                           (unsigned long long)end.code, end.cause, end.message);
    text[n < sizeof text ? n : sizeof text - 1] = '\0';
    vx_print("launcher: %s ran: %s", run.name, text);
    vx_close(&run.domain);
    vx_close(&run.status);
    ended(text);
}

// Registered as a child of nobody, so that its faults are recorded and it is
// listed and may be killed like any other.
static enum vx_status registering(void *ctx, struct handle domain)
{
    struct handle *pages = ctx; // status, notes, as vx_launch made them
    struct handle d = {}, s = {}, n = {};
    if (vx_duplicate(domain, VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL, &d) !=
            VX_OK ||
        vx_duplicate(pages[0], VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE, &s) !=
            VX_OK ||
        vx_duplicate(pages[1], VX_R_GRANT | VX_R_INSPECT | VX_R_SIGNAL_RAISE, &n) != VX_OK) {
        if (d.value)
            vx_close(&d);
        if (s.value)
            vx_close(&s);
        return VX_INVALID;
    }
    if (child_add(-1, run.name, d, s, n) != NODE_OK)
        return VX_LIMIT;
    run.serial = L.next_child;
    return VX_OK;
}

static void launch(void)
{
    static struct vx_images images;
    char path[PUSH_NAME_MAX];
    size_t n = vx_snprintf(path, sizeof path, "bin/%s", run.name);
    path[n < sizeof path ? n : sizeof path - 1] = '\0';
    // The program and what was pushed as libraries, which come first, then the
    // system's loader and libraries, for a program that is linked to them.
    images.count = 0;
    for (unsigned i = 0; i < STORE_MAX; i++) {
        const struct stored *s = &store[i];
        if (!s->memory.value || (strncmp(s->name, "lib/", 4) && strcmp(s->name, path)) ||
            images.count == VX_IMAGES_MAX)
            continue;
        struct vx_image *image = &images.image[images.count];
        *image = (struct vx_image){.size = s->size};
        memcpy(image->path, s->name, sizeof s->name);
        memcpy(image->hash, s->hash, 32);
        if (vx_duplicate(s->memory,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_EXEC,
                         &image->memory) == VX_OK)
            images.count++;
    }
    // The worker is idle: its job for this run is what led here.
    for (unsigned i = 0; i < L.images.count && images.count < VX_IMAGES_MAX; i++) {
        const struct vx_image *s = &L.images.image[i];
        if (strncmp(s->path, "lib/", 4) || vx_images_find(&images, s->path))
            continue;
        struct vx_image *image = &images.image[images.count];
        *image = *s;
        if (vx_duplicate(s->memory,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_EXEC,
                         &image->memory) == VX_OK)
            images.count++;
    }
    struct handle made[2] = {}; // status, notes
    struct vx_program program = {.image = path,
                                 .name = run.name,
                                 .args = run.arg,
                                 .arg_count = run.args,
                                 .authorities = VX_AUTH_LOG,
                                 .max_priority = RUN_MAX_PRIORITY,
                                 .priority = RUN_PRIORITY,
                                 .stack_pages = RUN_STACK,
                                 .budget_pages = RUN_BUDGET,
                                 .ns = run.ns,
                                 .ns_count = run.wired,
                                 .images = &images,
                                 .started = registering,
                                 .ctx = made,
                                 .status = &made[0],
                                 .notes = &made[1]};
    // The log so far is not its output.
    struct vx_log_record r;
    while (ring_read(&run.log, &r))
        ;
    run.lost = run.log.dropped;
    const char *why = "";
    run.state = RUNNING;
    enum vx_status status = vx_launch(vx_self(), &program, &run.domain, &why);
    vx_images_close(&images);
    for (unsigned i = 0; i < run.wired; i++)
        vx_close(&run.badge[i]);
    struct vx_info_result info = {};
    if (status == VX_OK)
        status = vx_info(run.domain, &info);
    if (status != VX_OK) {
        vx_print("launcher: %s: %s answered %u", run.name, why, status);
        if (run.domain.value) {
            vx_domain_kill(run.domain, 1);
            vx_close(&run.domain);
        }
        if (made[0].value)
            vx_close(&made[0]);
        if (made[1].value)
            vx_close(&made[1]);
        ended("code=126 cause=1 message=it did not start");
        return;
    }
    run.id = info.a;
    run.status = made[0];
    vx_close(&made[1]);
    dispatch_timer_arm(&L.loop, &run.poll, launcher_now() + POLL, POLL / 4, poll_fire);
}

// The badges of the manifest's `use` lines, and the lines their servers are to
// be told. False: a service is not there, or no room.
static bool wire_run(void)
{
    const struct manifest *m = &run.manifest;
    for (unsigned k = 0; k < m->wire_count; k++) {
        const struct manifest_wire *w = &m->wires[k];
        int server = -1;
        for (unsigned u = 0; u < L.units; u++) {
            if (!strcmp(L.unit[u].m->service, w->service))
                server = (int)u;
        }
        if (server < 0 || !L.unit[server].endpoint.value || run.wired == 4)
            return false;
        const char *words[MANIFEST_GRANT_WORDS_MAX];
        unsigned count = 0;
        for (unsigned g = 0; g < m->grant_count; g++) {
            if (strcmp(m->grants[g].service, w->service))
                continue;
            for (unsigned i = 0; i < m->grants[g].count; i++)
                words[count++] = m->words[m->grants[g].first + i];
        }
        struct job_write *write = &run.write[run.writes];
        if (badge_for((uint32_t)server, PUSH_CLIENT, "/",
                      NODE_ALL_RIGHTS & ~(uint32_t)NODE_RIGHTS_EXEC, words, count,
                      &run.badge[run.wired], write))
            return false;
        if (write->server >= 0)
            run.writes++;
        size_t n = vx_snprintf(run.mount[run.wired], sizeof run.mount[0], "/svc/%s", w->name);
        run.mount[run.wired][n < sizeof run.mount[0] ? n : sizeof run.mount[0] - 1] = '\0';
        run.ns[run.wired] =
            (struct vx_ns_grant){.handle = run.badge[run.wired], .path = run.mount[run.wired]};
        run.wired++;
    }
    return true;
}

static enum node_error start_run(const uint8_t *data, uint32_t size)
{
    if (run.state == RUNNING || run.state == WIRING)
        return NODE_ERROR_EXISTS;
    if (!size || size > sizeof run.words || data[size - 1])
        return NODE_ERROR_INVALID;
    memcpy(run.words, data, size);
    size_t n = strlen(run.words);
    if (!push_program_valid(run.words, n))
        return NODE_ERROR_INVALID;
    memcpy(run.name, run.words, n + 1);
    run.args = 0;
    for (size_t at = n + 1; at < size; at += strlen(run.words + at) + 1) {
        if (run.args == 32)
            return NODE_ERROR_INVALID;
        run.arg[run.args++] = run.words + at;
    }
    char path[PUSH_NAME_MAX];
    size_t k = vx_snprintf(path, sizeof path, "bin/%s", run.name);
    path[k < sizeof path ? k : sizeof path - 1] = '\0';
    if (!stored_named(path))
        return NODE_ERROR_NOT_FOUND;
    if (!out_latest)
        return NODE_ERROR_INVALID; // nothing would kill it
    run.have = 0;
    run.cut = false;
    run.exit[0] = '\0';
    run.manifest = (struct manifest){};
    k = vx_snprintf(path, sizeof path, "manifests/%s", run.name);
    path[k < sizeof path ? k : sizeof path - 1] = '\0';
    const struct stored *file = stored_named(path);
    if (file) {
        uint64_t at = 0;
        struct manifest_error error;
        static char text[MANIFEST_BYTES];
        if (vx_map(vx_self(), file->memory, 0, pages_of(file->size) * PAGE, 0, VX_MAP_READ, &at) !=
            VX_OK)
            return NODE_ERROR_NO_SPACE;
        memcpy(text, (const void *)(uintptr_t)at, file->size);
        (void)vx_unmap(vx_self(), at, pages_of(file->size) * PAGE);
        if (!manifest_parse(&run.manifest, path, text, file->size, run.scratch, &error) ||
            push_manifest_refused(&run.manifest, run.name))
            return NODE_ERROR_DENIED;
    }
    if (!wire_run()) {
        unwire();
        return NODE_ERROR_NOT_FOUND;
    }
    // The worker tells the servers of the badges and gets the loader and the
    // libraries from bootfs; then the program starts.
    run.owner = out_latest;
    out_latest = 0;
    run.state = WIRING;
    run.job_due = true;
    launcher_kick();
    return NODE_OK;
}

bool push_job(struct job *job)
{
    if (!run.job_due)
        return false;
    run.job_due = false;
    *job = (struct job){.kind = JOB_PUSH, .writes = run.writes};
    memcpy(job->write, run.write, run.writes * sizeof *run.write);
    return true;
}

void push_job_done(void)
{
    if (run.state == WIRING && !run.job_due)
        launch();
}

static void stop_run(void)
{
    // Nobody is left to tell: its end is not waited for, so that the next run
    // is not refused while it dies. Its child entry goes when it has.
    if (run.state == RUNNING) {
        vx_domain_kill(run.domain, 1);
        vx_close(&run.domain);
        vx_close(&run.status);
        dispatch_timer_cancel(&L.loop, &run.poll);
        vx_print("launcher: %s: killed, its host is gone", run.name);
    }
    if (run.state == RUNNING || run.state == WIRING)
        unwire();
    if (run.state != ENDED)
        run.state = IDLE;
}

// ---- the files ----

static struct dispatch_timer warm_due;

static void warm_fire(struct dispatch_timer *t)
{
    (void)t;
    warm_go();
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    static char line[COMMAND_BYTES + 1];
    if (n > COMMAND_BYTES)
        return NODE_ERROR_INVALID;
    memcpy(line, text, n);
    line[n] = '\0';
    if (!strncmp(line, "begin ", 6))
        return begin(line + 6);
    if (!strcmp(line, "commit"))
        return commit();
    if (!strcmp(line, "abort")) {
        abandon();
        return NODE_OK;
    }
    if (!strcmp(line, "warmboot")) {
        if (stage.busy)
            return NODE_ERROR_EXISTS;
        // Checked now, so that the answer is true; begun once it has left.
        enum node_error e = warm_prepare();
        if (e == NODE_OK)
            dispatch_timer_arm(&L.loop, &warm_due, launcher_now() + WARM_DELAY, POLL, warm_fire);
        return e;
    }
    if (!strcmp(line, "confirm")) {
        // A trial slot's commit writes the record, which is the ESP service's.
        if (!warm_count())
            return NODE_ERROR_UNSUPPORTED;
        launcher_boot_confirmed();
        return NODE_OK;
    }
    return NODE_ERROR_UNSUPPORTED;
}

// Each open says nothing; what matters is its end.
static enum node_error data_opened(void *ctx, void **open)
{
    (void)ctx;
    data_latest = ++opens;
    *open = (void *)data_latest;
    return NODE_OK;
}

static enum node_error out_opened(void *ctx, void **open)
{
    (void)ctx;
    out_latest = ++opens;
    *open = (void *)out_latest;
    return NODE_OK;
}

static void data_closed(void *ctx, void *open)
{
    (void)ctx;
    if ((uintptr_t)open == data_latest)
        data_latest = 0;
    if (stage.busy && (uintptr_t)open == stage.owner)
        abandon();
}

static void out_closed(void *ctx, void *open)
{
    (void)ctx;
    if ((uintptr_t)open == out_latest)
        out_latest = 0;
    if ((uintptr_t)open == run.owner)
        stop_run();
}

static enum node_error data_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                  uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)offset; // a stream
    *count = 0;
    // An empty write only opens the file.
    if (size && (uintptr_t)open != stage.owner)
        return NODE_ERROR_INVALID;
    enum node_error e = size ? take(data, size) : NODE_OK;
    if (e == NODE_OK)
        *count = size;
    return e;
}

static enum node_error run_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                 uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)open;
    *count = 0;
    if (offset)
        return NODE_ERROR_INVALID;
    enum node_error e = start_run(data, size);
    if (e == NODE_OK)
        *count = size;
    return e;
}

static enum node_error out_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset; // a stream
    *count = 0;
    if (run.have) {
        *count = run.have < max ? (uint32_t)run.have : max;
        memcpy(buffer, run.out, *count);
        run.have -= *count;
        memmove(run.out, run.out + *count, run.have);
        return NODE_OK;
    }
    return run.state == RUNNING || run.state == WIRING ? NODE_ERROR_WOULD_BLOCK : NODE_OK;
}

static void exit_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "%s\n", run.exit);
}

static const struct nodetree_file_ops data_ops = {
    .open = data_opened, .close = data_closed, .write = data_write};
static const struct nodetree_file_ops run_ops = {.write = run_write};
static const struct nodetree_file_ops out_ops = {
    .open = out_opened, .close = out_closed, .read = out_read};

void push_setup(struct treenode *launcher)
{
    struct treenode *dir = nodetree_add_dir(launcher, "push");
    struct treenode *data = dir ? nodetree_add_file(dir, "data", &data_ops, nullptr) : nullptr;
    struct treenode *start = dir ? nodetree_add_file(dir, "run", &run_ops, nullptr) : nullptr;
    struct treenode *out = dir ? nodetree_add_file(dir, "out", &out_ops, nullptr) : nullptr;
    if (!data || !start || !out || !nodetree_add_text(dir, "ctl", nullptr, control, nullptr) ||
        !nodetree_add_text(dir, "exit", exit_text, nullptr, nullptr))
        vx_exits(2, "launcher: no tree");
    nodetree_set_rights(data, NODE_RIGHTS_WRITE);
    nodetree_set_rights(start, NODE_RIGHTS_WRITE);
    nodetree_set_rights(out, NODE_RIGHTS_READ);
    nodetree_set_source(out, &run.source);

    struct vx_info_result info = {};
    uint64_t at = 0;
    if (vx_info(L.log, &info) != VX_OK ||
        vx_map(vx_self(), L.log, 0, info.a * PAGE, 0, VX_MAP_READ, &at) != VX_OK ||
        !ring_reader_attach(&run.log, (void *)(uintptr_t)at, info.a * PAGE, &log_shape))
        vx_print("launcher: a pushed program's output cannot be read");
}
