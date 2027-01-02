// SPDX-License-Identifier: BSD-2-Clause
// The ESP service (M05-3): lib/espcore over the boot disk, as a Node tree. One
// thread, requests served in the order they come, each waiting for its blocks.
// A client holds a file only as its grant words allow:
//
//     status            status  the slot, the record, why read-only
//     slot/ctl          update  "begin ...", "stage", "abort"; read: the result
//     slot/new/NAME     update  the files of an update, sequential
//     ctl               commit  "commit host|auto", "rollback", "other N"
//     node/NAME         node    key, trust, net
//     store/NAME        store   grants, lock, installs
//     loader/ctl, new   loader  "begin SIZE:SHA256", "swap", "abort"; the loader
#include <dispatch/dispatch.h>
#include <node/tree.h>
#include <nodeserve/nodeserve.h>
#include <abi/abi.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/startup.h>
#include "esp.h"

#define MS UINT64_C(1000000)

static struct {
    struct esp esp;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    struct ns *ns;
    // The open fid that began the upload in progress: its going ends it.
    struct control *owner;
    char result[16]; // of the last command on ctl

    struct esp_boot boot;
    bool open; // the disk has been found
} s;

uint64_t esp_now(void)
{
    return s.loop.config.now(s.loop.config.ctx);
}

static bool granted(const char *word)
{
    struct nodetree_session *who = nodetree_caller(s.tree);
    // The endpoint's holder, the launcher, has the whole tree.
    return !who || !nodetree_session_grant(who) || nodeserve_has_word(&s.serve, who, word);
}

static enum node_error error_of(enum esp_error e)
{
    switch (e) {
    case ESP_OK:
        return NODE_OK;
    case ESP_NO_ROOM:
        return NODE_ERROR_NO_SPACE;
    case ESP_UNKNOWN_NAME:
        return NODE_ERROR_NOT_FOUND;
    case ESP_UNCONFIRMED:
    case ESP_READ_ONLY:
        return NODE_ERROR_DENIED;
    case ESP_IO_ERROR:
        return NODE_ERROR_IO;
    default:
        return NODE_ERROR_INVALID;
    }
}

static enum node_error take(const uint8_t *from, size_t n, uint64_t offset, uint8_t *buffer,
                            uint32_t max, uint32_t *count)
{
    *count = 0;
    if (offset < n) {
        *count = n - offset < max ? (uint32_t)(n - offset) : max;
        memcpy(buffer, from + offset, *count);
    }
    return NODE_OK;
}

static bool line_is(const char *text, size_t n, const char *word)
{
    return strlen(word) == n && !memcmp(text, word, n);
}

// "word rest": the rest, or null.
static const char *after(const char *text, size_t n, const char *word, size_t *rest)
{
    size_t w = strlen(word);
    if (n <= w || memcmp(text, word, w) != 0 || text[w] != ' ')
        return nullptr;
    *rest = n - w - 1;
    return text + w + 1;
}

// ---- status ----

static void status_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    static char text[2048];
    if (granted("status"))
        nodetree_text_add(out, text, esp_status(&s.esp, text, sizeof text));
}

// ---- the record: ctl ----

static void ctl_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    if (granted("commit"))
        nodetree_printf(out, "%s\n", s.result);
}

static enum node_error ctl_command(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The launcher's grant records come to ctl too (system §5.1).
    struct nodetree_session *who = nodetree_caller(s.tree);
    if (!who || !nodetree_session_grant(who)) {
        enum node_error served = nodeserve_command(&s.serve, text, n);
        if (served != NODE_ERROR_UNSUPPORTED)
            return served;
    }
    if (!granted("commit"))
        return NODE_ERROR_DENIED;
    enum esp_error e = ESP_INVALID;
    size_t rest = 0;
    const char *arg;
    if (line_is(text, n, "commit host")) {
        e = esp_commit(&s.esp, false);
    } else if (line_is(text, n, "commit auto")) {
        e = esp_commit(&s.esp, true);
    } else if (line_is(text, n, "rollback")) {
        e = esp_rollback(&s.esp);
    } else if ((arg = after(text, n, "other", &rest))) {
        uint32_t entry = 0;
        bool ok = rest && rest <= 5;
        for (size_t i = 0; ok && i < rest; i++) {
            ok = arg[i] >= '0' && arg[i] <= '9';
            entry = entry * 10 + (uint32_t)(arg[i] - '0');
        }
        if (ok && entry <= UINT16_MAX)
            e = esp_other(&s.esp, (uint16_t)entry);
    }
    size_t len = vx_snprintf(s.result, sizeof s.result, "%s", esp_error_name(e));
    s.result[len < sizeof s.result ? len : sizeof s.result - 1] = '\0';
    vx_print("esp: %.*s: %s", (int)(n < 32 ? n : 32), text, s.result);
    return error_of(e);
}

// ---- uploads: slot/ and loader/ ----

// An open ctl of one of the two: what it last asked for came to.
struct control {
    bool loader;
    enum esp_error result;
};

static enum node_error control_open(void *ctx, void **open)
{
    struct control *c = vx_alloc(sizeof *c);
    if (!c)
        return NODE_ERROR_IO;
    *c = (struct control){.loader = ctx != nullptr};
    *open = c;
    return NODE_OK;
}

static void control_close(void *ctx, void *open)
{
    (void)ctx;
    if (s.owner == open) {
        if (s.esp.upload != ESP_IDLE)
            vx_print("esp: an update was abandoned");
        esp_abort(&s.esp);
        s.owner = nullptr;
    }
    vx_free(open);
}

static enum node_error control_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                    uint32_t max, uint32_t *count)
{
    struct control *c = open;
    *count = 0;
    if (!granted(ctx ? "loader" : "update"))
        return NODE_ERROR_DENIED;
    char line[24];
    size_t n = vx_snprintf(line, sizeof line, "%s\n", esp_error_name(c->result));
    return take((const uint8_t *)line, n < sizeof line ? n : sizeof line - 1, offset, buffer, max,
                count);
}

static enum node_error control_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                     uint32_t size, uint32_t *count)
{
    (void)offset; // each write is one command
    struct control *c = open;
    *count = 0;
    if (!granted(ctx ? "loader" : "update"))
        return NODE_ERROR_DENIED;
    // One copy is judged: the caller may share the memory.
    static char text[4096];
    size_t n = size;
    if (n > sizeof text)
        return NODE_ERROR_INVALID;
    memcpy(text, data, n);
    while (n && text[n - 1] == '\n')
        n--;
    size_t rest = 0;
    const char *arg = after(text, n, "begin", &rest);
    enum esp_error e = ESP_INVALID;
    if (arg) {
        e = c->loader ? esp_loader_begin(&s.esp, arg, rest) : esp_begin(&s.esp, arg, rest);
        if (e == ESP_OK)
            s.owner = c;
    } else if (s.owner != c) {
        e = line_is(text, n, "abort") ? ESP_OK : ESP_INVALID;
    } else if (line_is(text, n, "abort")) {
        esp_abort(&s.esp);
        e = ESP_OK;
    } else if (!c->loader && line_is(text, n, "stage")) {
        e = esp_stage(&s.esp);
    } else if (c->loader && line_is(text, n, "swap")) {
        e = esp_loader_swap(&s.esp);
    }
    if (s.owner == c && s.esp.upload == ESP_IDLE)
        s.owner = nullptr;
    c->result = e;
    vx_print("esp: %s %.*s: %s", c->loader ? "loader" : "update", (int)(n < 5 ? n : 5), text,
             esp_error_name(e));
    if (e != ESP_OK)
        return error_of(e);
    *count = size;
    return NODE_OK;
}

// The bytes of one file of the upload in progress. A failure is the owner's to
// read.
static enum node_error new_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                 uint32_t size, uint32_t *count)
{
    (void)open;
    const char *name = ctx; // null: the loader
    *count = 0;
    if (!granted(name ? "update" : "loader"))
        return NODE_ERROR_DENIED;
    static uint8_t piece[ESP_IO];
    uint32_t n = size < sizeof piece ? size : (uint32_t)sizeof piece;
    memcpy(piece, data, n);
    enum esp_error e = name ? esp_write(&s.esp, name, offset, piece, n)
                            : esp_loader_write(&s.esp, offset, piece, n);
    if (e != ESP_OK) {
        if (s.owner)
            s.owner->result = e;
        return error_of(e);
    }
    *count = n;
    return NODE_OK;
}

// ---- node/ and store/ ----

static bool pair_granted(unsigned pair)
{
    return granted(pair < ESP_NODE_PAIRS ? "node" : "store");
}

static uint64_t pair_size(void *ctx)
{
    unsigned pair = (unsigned)(uintptr_t)ctx;
    const uint8_t *body;
    size_t n = 0;
    return pair_granted(pair) && esp_pair_read(&s.esp, pair, &body, &n) == ESP_OK ? n : 0;
}

static enum node_error pair_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)open;
    unsigned pair = (unsigned)(uintptr_t)ctx;
    const uint8_t *body;
    size_t n = 0;
    *count = 0;
    if (!pair_granted(pair))
        return NODE_ERROR_DENIED;
    enum esp_error e = esp_pair_read(&s.esp, pair, &body, &n);
    return e == ESP_OK ? take(body, n, offset, buffer, max, count) : error_of(e);
}

// One write is the whole new contents.
static enum node_error pair_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                  uint32_t size, uint32_t *count)
{
    (void)open;
    unsigned pair = (unsigned)(uintptr_t)ctx;
    *count = 0;
    if (!pair_granted(pair))
        return NODE_ERROR_DENIED;
    if (offset)
        return NODE_ERROR_INVALID;
    static uint8_t body[ESP_PAIR_MAX];
    if (size > sizeof body)
        return NODE_ERROR_NO_SPACE;
    memcpy(body, data, size);
    enum esp_error e = esp_pair_write(&s.esp, pair, body, size);
    vx_print("esp: %s: %s", esp_pair_name(pair), esp_error_name(e));
    if (e != ESP_OK)
        return error_of(e);
    *count = size;
    return NODE_OK;
}

static const struct nodetree_file_ops control_ops = {
    .read = control_read, .write = control_write, .open = control_open, .close = control_close};
static const struct nodetree_file_ops new_ops = {.write = new_write};
static const struct nodetree_file_ops pair_ops = {
    .size = pair_size, .read = pair_read, .write = pair_write, .pure = true};

static bool make_tree(void)
{
    static char *const slot_files[] = {"boot.efi", "kernel.elf", "bootfs.img", "cmdline"};
    struct treenode *root = nodetree_root(s.tree);
    struct treenode *slot = nodetree_add_dir(root, "slot"),
                    *loader = nodetree_add_dir(root, "loader"),
                    *node = nodetree_add_dir(root, "node"),
                    *store = nodetree_add_dir(root, "store");
    struct treenode *fresh = slot ? nodetree_add_dir(slot, "new") : nullptr;
    if (!fresh || !loader || !node || !store ||
        !nodetree_add_text(root, "status", status_text, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", ctl_text, ctl_command, nullptr) ||
        !nodetree_add_file(slot, "ctl", &control_ops, nullptr) ||
        !nodetree_add_file(loader, "ctl", &control_ops, "loader") ||
        !nodetree_add_file(loader, "new", &new_ops, nullptr))
        return false;
    for (unsigned i = 0; i < sizeof slot_files / sizeof *slot_files; i++) {
        if (!nodetree_add_file(fresh, slot_files[i], &new_ops, slot_files[i]))
            return false;
    }
    for (unsigned p = 0; p < ESP_PAIRS; p++) {
        const char *name = esp_pair_name(p) + (p < ESP_NODE_PAIRS ? 5 : 6); // past the directory
        if (!nodetree_add_file(p < ESP_NODE_PAIRS ? node : store, name, &pair_ops,
                               (void *)(uintptr_t)p))
            return false;
    }
    return true;
}

// ---- start ----

static bool read_facts(struct esp_boot *boot)
{
    struct handle facts = vx_startup_handle(VX_START_BOOT_FACTS);
    uint64_t at = 0;
    struct vx_boot_facts f;
    if (!facts.value || vx_map(vx_self(), facts, 0, VX_PAGE_SIZE, 0, VX_MAP_READ, &at) != VX_OK)
        return false;
    memcpy(&f, (const void *)(uintptr_t)at, sizeof f);
    (void)vx_unmap(vx_self(), at, VX_PAGE_SIZE);
    *boot = (struct esp_boot){
        .slot = f.slot == 0   ? SLOT_A
                : f.slot == 1 ? SLOT_B
                              : (enum slot_id)2,
        .trial = f.trial != 0,
        .warm_boots = f.warm_boots,
#if defined(__aarch64__)
        .arm64 = true,
#endif
    };
    memcpy(boot->partition, f.boot_partition, 16);
    return true;
}

#if VX_DEBUG
// With the argument "cut", which only a test's manifest gives: the update that
// says tries=N stops for good when step N of it is done, and says so, for the
// power to be cut there (M05-3 §4.1; tools/vx/gatetest.c).
static bool cutting;

static void cut(const struct esp *e, unsigned step)
{
    if (e->upload > ESP_UPDATE || step != e->tries)
        return;
    vx_print("esp: test: cut here, after step %u", step);
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        (void)vx_signal_wait(never, 1, UINT64_MAX, 0, &bits);
}
#endif

// Looks for the disk, outside any handler, and opens it once found. Until then
// every caller is answered, with "read-only: looking", and the launcher's grant
// lines are taken: nothing waits for a driver that is not up yet.
static void find(void)
{
    struct esp_disk disk = {};
    struct esp_place place = {};
    const char *why = "";
    // Said once: a board with no disk driver looks for as long as it is up.
    static bool said;
    if (!said)
        vx_print("esp: looking");
    said = true;
    bool no_writes = false;
    if (!disk_find(s.ns, s.boot.partition, &disk, &place, &no_writes, &why))
        return;
    vx_print("esp: found");
    s.open = true;
    esp_open(&s.esp, &disk, &s.boot, &place);
    // A disk whose driver takes no writes (M07-1 §3.5): say so, and try none.
    if (no_writes)
        s.esp.read_only = "the disk takes no writes";
#if VX_DEBUG
    s.esp.step = cutting ? cut : nullptr;
#endif
    vx_print("esp: slot %c%s%s", s.boot.slot == SLOT_B ? 'b' : 'a',
             s.esp.read_only ? ", read-only: " : "", s.esp.read_only ? s.esp.read_only : "");
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    if (!endpoint.value)
        vx_exits(1, "esp: no endpoint");
    if (!read_facts(&s.boot))
        vx_exits(1, "esp: no boot facts");
    s.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!s.tree || !make_tree() || dispatch_init(&s.loop, &(struct dispatch_config){}) != VX_OK ||
        !(s.ns = ns_from_startup()))
        vx_exits(2, "esp: cannot set up");
    // Until it is found: nothing is read or written.
    s.esp.boot = s.boot;
    s.esp.disk.block_size = SLOT_SECTOR;
    s.esp.read_only = "looking for the boot disk";
    if (nodeserve_start(&s.serve, &(struct nodeserve_config){.self = vx_self(),
                                                             .endpoint = endpoint,
                                                             .tree = s.tree,
                                                             .dispatcher = &s.loop}) != VX_OK)
        vx_exits(2, "esp: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
#if VX_DEBUG
        if (!strcmp(vx_arg(i), "cut")) {
            cutting = true;
            continue;
        }
#endif
        if (nodeserve_command(&s.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("esp: refused '%s'", vx_arg(i));
    }
    for (;;) {
        if (!s.open)
            find();
        enum vx_status status = dispatch_step(&s.loop, s.open ? 0 : esp_now() + 100 * MS);
        if (status != VX_OK && status != VX_TIMED_OUT && status != VX_WOULD_BLOCK)
            break;
    }
    vx_exits(3, "esp: the loop ended");
}
