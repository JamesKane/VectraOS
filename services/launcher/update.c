// SPDX-License-Identifier: BSD-2-Clause
// Commit, rollback and reboot, and the trust list to the disk (M05-1 §3, M05-3
// §3.3). The loop never waits for `esp`: one more thread does, a call at a time.
#include <bootimg/bootimg.h>
#include <ns/ns.h>
#include <stdatomic.h>
#include <urt/startup.h>
#include "internal.h"
#include "nodefiles.h"
#include "panictext.h"
#include "update.h"
#include "warm.h"

#define ESP_WAIT (UINT64_C(60) * SUPER_SECOND)
#define REPLY_TIME SUPER_SECOND // for gate's reply to leave before the system stops
#define TRUST_MAX 8192
#define PANIC_TEXT_MAX (64u * 1024)

// What the thread is asked: write `data` to a file of esp, or nothing, then read
// another.
struct call {
    const char *write, *read; // under esp's root; null: none
    uint8_t data[TRUST_MAX];
    size_t n;
    // The answer.
    int32_t result;
    char text[2048];
    size_t got;
};

enum what { NOTHING, ASK_STATUS, RECORD, TRUST };
// The operation whose result `op` gives.
enum op { OP_NONE, OP_COMMIT, OP_ROLLBACK, OP_REBOOT, OP_AUTO };

static struct {
    struct vx_boot_facts facts;
    char build[20];
    char mode[12]; // of the record, as esp says
    int esp;       // its unit, or -1

    struct call call;
    enum what busy; // what the thread is doing
    struct handle signal;
    struct vx_thread thread;
    _Atomic bool done;

    bool want_status;
    enum op op; // waiting for the thread, or in it
    char command[32];
    bool running; // an operation has not ended
    char result[96];
    struct nodetree_source op_ready, stored_ready;

    uint8_t trust[TRUST_MAX]; // the latest not yet given to the thread
    size_t trust_n;
    bool trust_due, trust_pending;
    char stored[64];

    bool listening; // gate is, with an address
    struct dispatch_timer again, reboot_timer, status_timer;
    bool rebooting;
    uint16_t other;

    char *panic;
    size_t panic_n;
} u = {.esp = -1, .mode = "unknown", .build = "0", .stored = "none"};

static void feed(void);

static bool unconfirmed_boot(void)
{
    return u.facts.warm_boots || (u.facts.trial && !launcher_confirmed());
}

static void finish(const char *result)
{
    size_t n = vx_snprintf(u.result, sizeof u.result, "%s", result);
    u.result[n < sizeof u.result ? n : sizeof u.result - 1] = '\0';
    u.running = false;
    u.op = OP_NONE;
    nodetree_ready(L.tree, &u.op_ready);
}

static void stored(const char *result)
{
    size_t n = vx_snprintf(u.stored, sizeof u.stored, "%s", result);
    u.stored[n < sizeof u.stored ? n : sizeof u.stored - 1] = '\0';
    u.trust_pending = false;
    vx_print("launcher: the trust list: %s", u.stored);
    nodetree_ready(L.tree, &u.stored_ready);
}

// ---- the thread ----

static struct ns *ns;
static bool mounted;

static int32_t reach(const struct call *c, struct call *out)
{
    if (!mounted) {
        struct handle mine = {};
        if (vx_duplicate(L.unit[u.esp].admin, VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL,
                         &mine) != VX_OK ||
            ns_mount(ns, mine, "", "/esp", NS_REPLACE, 0) != 0)
            return NODE_ERROR_IO;
        mounted = true;
    }
    int32_t result = 0;
    if (c->write)
        result = ns_write_file(ns, c->write, c->data, c->n);
    // A command that was refused still says why.
    if (c->read) {
        int32_t read = ns_read_file(ns, c->read, out->text, sizeof out->text - 1, &out->got);
        if (read)
            out->got = 0;
        out->text[out->got] = '\0';
        result = result ? result : read;
    }
    return result;
}

static int talk(void *arg)
{
    (void)arg;
    ns = ns_new(&(struct ns_config){.self = vx_self(), .timeout = ESP_WAIT});
    if (!ns)
        vx_exits(2, "launcher: no memory");
    for (;;) {
        uint64_t bits = 0;
        if (vx_signal_wait(u.signal, 1, 0, 0, &bits) != VX_OK || !bits)
            continue;
        u.call.got = 0;
        u.call.text[0] = '\0';
        u.call.result = reach(&u.call, &u.call);
        // An esp that has restarted wants a new session.
        if (u.call.result && mounted) {
            (void)ns_unmount(ns, "/esp");
            mounted = false;
            // Reading again is safe; a write is not repeated.
            if (!u.call.write)
                u.call.result = reach(&u.call, &u.call);
        }
        atomic_store(&u.done, true);
        dispatch_wake(&L.loop);
    }
}

static void give(enum what what, const char *write, const void *data, size_t n, const char *read)
{
    u.busy = what;
    u.call.write = write;
    u.call.read = read;
    if (n)
        memcpy(u.call.data, data, n);
    u.call.n = n;
    atomic_store(&u.done, false);
    vx_signal_raise(u.signal, 1);
}

static void feed(void)
{
    if (u.busy != NOTHING || u.esp < 0)
        return;
    if (u.op != OP_NONE) {
        give(RECORD, "/esp/ctl", u.command, strlen(u.command), "/esp/ctl");
    } else if (u.trust_due) {
        u.trust_due = false;
        give(TRUST, "/esp/node/trust", u.trust, u.trust_n, nullptr);
    } else if (u.want_status) {
        u.want_status = false;
        give(ASK_STATUS, nullptr, nullptr, 0, "/esp/status");
    }
}

// ---- the operations ----

static void ask(enum op op, const char *command)
{
    u.op = op;
    size_t n = vx_snprintf(u.command, sizeof u.command, "%s", command);
    u.command[n < sizeof u.command ? n : sizeof u.command - 1] = '\0';
    feed();
}

static void do_reset(struct dispatch_timer *t)
{
    (void)t;
    // The disk is left with nothing half-written.
    if (u.busy != NOTHING || u.trust_due) {
        dispatch_timer_arm(&L.loop, &u.reboot_timer, launcher_now() + SUPER_SECOND / 10, 0,
                           do_reset);
        return;
    }
    vx_print("launcher: rebooting");
    u.rebooting = true;
    super_shutdown(&L.super, launcher_now());
    launcher_kick();
}

static void reboot_soon(void)
{
    dispatch_timer_arm(&L.loop, &u.reboot_timer, launcher_now() + REPLY_TIME, 0, do_reset);
}

void update_shutdown_done(void)
{
    if (!u.rebooting)
        return;
    vx_print("launcher: reset: asked for");
    if (L.reset.value)
        (void)vx_trap_call(L.reset, VX_TRAP_RESET, nullptr, 0);
    vx_exits(2, "a reset is due");
}

// Whether every service of the boot set runs (platform §4.2, auto).
static bool boot_set_up(void)
{
    for (unsigned i = 0; i < L.units; i++) {
        enum super_state state = L.super.unit[i].state;
        bool ended = state == SUPER_EXITED && L.unit[i].m->restart == MANIFEST_RESTART_NEVER;
        if (state != SUPER_RUNNING && state != SUPER_STOPPED && !ended)
            return false;
    }
    return true;
}

// Auto mode: commits once gate listens and the boot set is up.
static void automatic(struct dispatch_timer *t)
{
    (void)t;
    if (!u.listening || !u.facts.trial || u.facts.warm_boots || launcher_confirmed() ||
        strcmp(u.mode, "auto") != 0)
        return;
    if (!boot_set_up() || u.running) {
        dispatch_timer_arm(&L.loop, &u.again, launcher_now() + SUPER_SECOND, SUPER_SECOND / 10,
                           automatic);
        return;
    }
    u.running = true;
    ask(OP_AUTO, "commit auto");
}

// "ok\n" or an error's name, from esp's ctl.
static void recorded(const struct call *c)
{
    char said[32];
    size_t n = c->got;
    while (n && c->text[n - 1] == '\n')
        n--;
    n = n < sizeof said - 1 ? n : sizeof said - 1;
    memcpy(said, c->text, n);
    said[n] = '\0';
    bool ok = !c->result && !strcmp(said, "ok");
    enum op op = u.op;
    vx_print("launcher: esp: %s: %s", u.command, n ? said : "no answer");
    u.want_status = true;
    if (ok && (op == OP_COMMIT || op == OP_AUTO))
        launcher_boot_confirmed();
    if (ok && (op == OP_ROLLBACK || op == OP_REBOOT))
        reboot_soon();
    char line[96];
    size_t length = vx_snprintf(line, sizeof line, "%s%s", ok ? "" : "esp: ",
                                n ? said : "no answer");
    line[length < sizeof line ? length : sizeof line - 1] = '\0';
    finish(line);
}

static bool starts(const char *text, size_t n, const char *word, const char **rest, size_t *left)
{
    size_t w = strlen(word);
    if (n < w || memcmp(text, word, w) != 0)
        return false;
    *rest = text + w;
    *left = n - w;
    return true;
}

static bool number(const char *text, size_t n, uint32_t most, uint32_t *out)
{
    uint32_t v = 0;
    if (!n || n > 5)
        return false;
    for (size_t i = 0; i < n; i++) {
        if (text[i] < '0' || text[i] > '9')
            return false;
        v = v * 10 + (uint32_t)(text[i] - '0');
    }
    *out = v;
    return v <= most;
}

// One write to op.
static enum node_error command(const char *text, size_t n)
{
    const char *rest;
    size_t left;
    while (n && text[n - 1] == '\n')
        n--;
    if (n == 9 && !memcmp(text, "listening", 9)) {
        u.listening = true;
        automatic(&u.again);
        return NODE_OK;
    }
    // One at a time (M05-1 §3).
    if (u.running || u.rebooting || u.reboot_timer.armed)
        return NODE_ERROR_EXISTS;
    if (starts(text, n, "commit stamp=", &rest, &left)) {
        u.running = true;
        if (left != strlen(u.build) || memcmp(rest, u.build, left) != 0) {
            char line[96];
            size_t length =
                vx_snprintf(line, sizeof line, "stamp: the running build is %s", u.build);
            line[length < sizeof line ? length : sizeof line - 1] = '\0';
            finish(line);
        } else if (u.facts.warm_boots) {
            // The record is not touched: what runs is in no slot.
            launcher_boot_confirmed();
            finish("ok: this warm boot is confirmed, and no slot committed");
        } else if (u.esp < 0) {
            finish("esp: not here");
        } else {
            ask(OP_COMMIT, "commit host");
        }
        return NODE_OK;
    }
    if (n == 8 && !memcmp(text, "rollback", 8)) {
        u.running = true;
        if (u.esp < 0)
            finish("esp: not here");
        else
            ask(OP_ROLLBACK, "rollback");
        return NODE_OK;
    }
    if (n == 6 && !memcmp(text, "reboot", 6)) {
        u.running = true;
        reboot_soon();
        finish("ok");
        return NODE_OK;
    }
    uint32_t entry;
    if (starts(text, n, "reboot other ", &rest, &left) && number(rest, left, UINT16_MAX, &entry)) {
        u.running = true;
        char line[32];
        size_t length = vx_snprintf(line, sizeof line, "other %u", entry);
        line[length < sizeof line ? length : sizeof line - 1] = '\0';
        if (u.esp < 0)
            finish("esp: not here");
        else
            ask(OP_REBOOT, line);
        return NODE_OK;
    }
    return NODE_ERROR_INVALID;
}

// ---- the trust list ----

void node_file_written(const uint8_t *body, size_t n)
{
    if (n > sizeof u.trust)
        return;
    u.trust_pending = true;
    // Both slots read it: a boot not yet proved does not change it (M05-3 §3.4).
    if (unconfirmed_boot()) {
        stored("memory: this boot is unconfirmed");
        return;
    }
    if (u.esp < 0) {
        stored("memory: no esp");
        return;
    }
    memcpy(u.trust, body, n);
    u.trust_n = n;
    u.trust_due = true;
    feed();
}

// ---- what the thread answered ----

static void ask_status(struct dispatch_timer *t)
{
    (void)t;
    u.want_status = true;
    feed();
}

// "mode=M" in the record's line. False: it says none.
static bool read_mode(const char *text, size_t n)
{
    static const char *const modes[] = {"confirmed", "auto", "manual"};
    for (size_t i = 0; i + 5 < n; i++) {
        if (memcmp(text + i, "mode=", 5) != 0)
            continue;
        for (unsigned m = 0; m < 3; m++) {
            size_t length = strlen(modes[m]);
            if (n - i - 5 >= length && !memcmp(text + i + 5, modes[m], length))
                memcpy(u.mode, modes[m], length + 1);
        }
        return true;
    }
    return false;
}

void update_done(void)
{
    if (u.busy == NOTHING || !atomic_load(&u.done))
        return;
    enum what what = u.busy;
    u.busy = NOTHING;
    const struct call *c = &u.call;
    if (what == ASK_STATUS) {
        // esp may still be looking for its disk.
        if (!read_mode(c->text, c->got) && u.facts.trial)
            dispatch_timer_arm(&L.loop, &u.status_timer, launcher_now() + SUPER_SECOND,
                               SUPER_SECOND / 10, ask_status);
        // Manual: the host commits when it will; no deadline.
        if (u.facts.trial && !u.facts.warm_boots && !strcmp(u.mode, "manual"))
            launcher_deadline_drop();
        automatic(&u.again);
    } else if (what == RECORD) {
        recorded(c);
    } else if (what == TRUST && !u.trust_due) {
        stored(!c->result                        ? "persisted"
               : c->result == NODE_ERROR_DENIED ? "memory: esp refused it"
                                                 : "memory: the write failed");
    }
    feed();
}

// ---- the files ----

static enum node_error take(const char *from, size_t n, uint64_t offset, uint8_t *buffer,
                            uint32_t max, uint32_t *count)
{
    *count = 0;
    if (offset < n) {
        *count = n - offset < max ? (uint32_t)(n - offset) : max;
        memcpy(buffer, from + offset, *count);
    }
    return NODE_OK;
}

static enum node_error op_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                               uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    *count = 0;
    if (u.running)
        return NODE_ERROR_WOULD_BLOCK;
    char line[100];
    size_t n = vx_snprintf(line, sizeof line, "%s\n", u.result);
    return take(line, n < sizeof line ? n : sizeof line - 1, offset, buffer, max, count);
}

static enum node_error op_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset; // each write is one command
    char text[48];
    *count = 0;
    if (size > sizeof text)
        return NODE_ERROR_INVALID;
    memcpy(text, data, size);
    enum node_error e = command(text, size);
    if (e == NODE_OK)
        *count = size;
    return e;
}

static enum node_error stored_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                   uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    *count = 0;
    if (u.trust_pending)
        return NODE_ERROR_WOULD_BLOCK;
    char line[68];
    size_t n = vx_snprintf(line, sizeof line, "%s\n", u.stored);
    return take(line, n < sizeof line ? n : sizeof line - 1, offset, buffer, max, count);
}

static void boot_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    nodetree_printf(out,
                    "slot=%c\ntrial=%u\nwarm=%u\nconfirmed=%u\ndeadline=%llu\nmode=%s\nbuild=%s\nabi=%016llx\n",
                    u.facts.slot == 1 ? 'b' : 'a', u.facts.trial, u.facts.warm_boots,
                    unconfirmed_boot() ? 0u : 1u,
                    (unsigned long long)launcher_deadline_left(), u.mode, u.build,
                    (unsigned long long)support->abi_stamp);
}

static void panic_file(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_text_add(out, u.panic, u.panic_n);
}

static const struct nodetree_file_ops op_ops = {.read = op_read, .write = op_write};
static const struct nodetree_file_ops stored_ops = {.read = stored_read};

// ---- start ----

static void read_startup(void)
{
    uint64_t at = 0;
    struct handle facts = vx_startup_handle(VX_START_BOOT_FACTS);
    if (facts.value && vx_map(vx_self(), facts, 0, PAGE, 0, VX_MAP_READ, &at) == VX_OK) {
        memcpy(&u.facts, (const void *)(uintptr_t)at, sizeof u.facts);
        (void)vx_unmap(vx_self(), at, PAGE);
    }
    // The build of the running system, as vx stamped its boot image.
    struct bootimg_entry e;
    if (bootimg_find(L.image, L.image_size, "etc/stamp", &e) && e.size && e.size < sizeof u.build) {
        size_t n = e.size;
        while (n && e.data[n - 1] == '\n')
            n--;
        memcpy(u.build, e.data, n);
        u.build[n] = '\0';
    }
    struct handle record = vx_startup_handle(VX_START_PANIC_RECORD);
    struct vx_info_result info = {};
    if (record.value && vx_info(record, &info) == VX_OK &&
        vx_map(vx_self(), record, 0, info.a * PAGE, 0, VX_MAP_READ, &at) == VX_OK) {
        u.panic = vx_alloc(PANIC_TEXT_MAX);
        if (u.panic)
            u.panic_n = panic_text((const uint8_t *)(uintptr_t)at, info.a * PAGE, u.panic,
                                   PANIC_TEXT_MAX);
        (void)vx_unmap(vx_self(), at, info.a * PAGE);
    }
}

void update_setup(struct treenode *dir)
{
    read_startup();
    for (unsigned i = 0; i < L.units; i++) {
        if (!strcmp(L.unit[i].m->service, "esp") && L.unit[i].admin.value)
            u.esp = (int)i;
    }
    nodetree_add_text(dir, "boot", boot_text, nullptr, nullptr);
    nodetree_add_text(dir, "panic", panic_file, nullptr, nullptr);
    struct treenode *op = nodetree_add_file(dir, "op", &op_ops, nullptr);
    struct treenode *kept = nodetree_add_file(dir, "stored", &stored_ops, nullptr);
    if (!op || !kept)
        vx_exits(2, "launcher: no tree");
    nodetree_set_source(op, &u.op_ready);
    nodetree_set_source(kept, &u.stored_ready);
}

void update_start(void)
{
    if (u.esp < 0)
        return;
    if (vx_signal_create(&u.signal) != VX_OK ||
        vx_thread_spawn(&u.thread, talk, nullptr,
                        &(struct vx_thread_options){.stack_size = 256 * 1024}) != VX_OK)
        vx_exits(2, "launcher: no thread for esp");
    u.want_status = true;
    feed();
}
