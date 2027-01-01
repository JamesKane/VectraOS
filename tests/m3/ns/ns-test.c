// SPDX-License-Identifier: BSD-2-Clause
// The system layer between domains (M03 exit criteria; system §4, §5, §7.1):
// bootfs serves the boot image; a program gets a namespace, reads files and
// cannot reach what it was not handed; programs are loaded from bootfs by one
// that may not make memory executable; a server is killed and started again
// behind the same endpoint; a held read is cancelled and dropped. Exits 0 if
// all is well.
//
// The program launches itself again as the other parts, told apart by its name.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <node/bulk.h>
#include <node/client.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
#define ALL_RIGHTS                                                                                 \
    (NODE_RIGHTS_READ | NODE_RIGHTS_WRITE | NODE_RIGHTS_CREATE | NODE_RIGHTS_REMOVE |              \
     NODE_RIGHTS_EXEC | NODE_RIGHTS_ATTACH)
#define CANARY 66u // canary-main's exit code: its code and its library's ran
#define BADGE_SERVER 7u

static uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("ns-test %s: line %d failed", vx_arg(0), __LINE__);                           \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static uint64_t now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

static uint64_t soon(void)
{
    return now() + NEVER_MS * MS;
}

static bool is(const char *a, const char *b)
{
    return strlen(a) == strlen(b) && !memcmp(a, b, strlen(a));
}

// A file holds exactly this text.
static bool holds(struct ns *ns, const char *path, const char *text)
{
    char buffer[128];
    size_t got = 0;
    int32_t result = ns_read_file(ns, path, buffer, sizeof buffer, &got);
    if (result)
        vx_print("ns-test: %s: %d", path, result);
    return !result && got == strlen(text) && !memcmp(buffer, text, got);
}

struct names {
    const char *want;
    uint32_t count;
    bool seen;
};

static void see(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    struct names *n = ctx;
    n->count++;
    n->seen = n->seen || is(name, n->want);
}

static uint32_t list(struct ns *ns, const char *path, const char *want, bool *seen)
{
    struct names n = {.want = want};
    EXPECT(ns_list(ns, path, see, &n) == 0);
    *seen = n.seen;
    return n.count;
}

// ---- the confined program ----

// What one walk from a directory's own fid answers, past the library's cleaning.
static int32_t raw_walk(struct ns *ns, const char *dir, const char *name)
{
    struct ns_file *f;
    EXPECT(ns_open(ns, dir, &f) == 0);
    struct wire_client *client;
    uint32_t fid;
    EXPECT(ns_file_session(f, &client, &fid) == 0);
    static struct node_builder b;
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    node_build(&b);
    node_build_walk(&b, fid, 900, "");
    b.name[0] = (struct wire_string){strlen(name), name};
    b.arg[0].walk.names = (struct node_string_vector){1, b.name};
    const struct node_batch_reply *out;
    int32_t result = node_build_call(&b, client, &reply, &out, soon());
    if (!result)
        result = node_reply_error(out);
    wire_message_release(&reply);
    ns_close(f);
    return result;
}

static int confined(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    EXPECT(is(ns_cwd(ns), "/bin") && ns_sealed(ns));
    bool seen;
    EXPECT(list(ns, "/", "bin", &seen) == 1 && seen);
    EXPECT(list(ns, "/bin", "canary-main", &seen) > 1 && seen);

    // Files of the boot image, by an absolute and a relative path.
    struct ns_stat s;
    EXPECT(ns_stat(ns, "canary-main", &s) == 0 && s.qid.kind == NODE_KIND_FILE && s.size > 64);
    static uint8_t bytes[64];
    struct ns_file *f;
    uint32_t got = 0;
    EXPECT(ns_open(ns, "/bin/canary-main", &f) == 0);
    EXPECT(ns_read(f, 0, bytes, sizeof bytes, 0, &got) == 0 && got == sizeof bytes);
    EXPECT(!memcmp(bytes, "\177ELF", 4));
    // The badge's rights: nothing is written through it.
    EXPECT(ns_write(f, 0, "x", 1, 0, &got) == NODE_ERROR_DENIED);
    ns_close(f);

    // Its memory runs and cannot be written; a second asking is the same bytes.
    struct handle memory;
    uint64_t size = 0, at = 0;
    EXPECT(ns_memory(ns, "/bin/canary-main", true, &memory, &size) == 0 && size == s.size);
    EXPECT(vx_map(vx_self(), memory, 0, VX_PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK);
    EXPECT(vx_map(vx_self(), memory, 0, VX_PAGE_SIZE, 0, VX_MAP_READ, &at) == VX_OK);
    EXPECT(!memcmp((const void *)(uintptr_t)at, bytes, sizeof bytes));
    EXPECT(vx_close(&memory) == VX_OK);

    // It was handed bin/ of the image, and nothing else of it.
    EXPECT(ns_stat(ns, "/lib/ld", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/bin/../lib/ld", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "../ctl", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/bin/ctl", &s) == NODE_ERROR_NOT_FOUND);
    // Nor past the library: the server has no "..", and fid 0 is bin/.
    EXPECT(raw_walk(ns, "/bin", "..") == NODE_ERROR_BAD_NAME);
    EXPECT(raw_walk(ns, "/bin", "lib") == NODE_ERROR_NOT_FOUND);
    EXPECT(raw_walk(ns, "/bin", "canary-main") == 0);
    // Sealed: nothing new is attached, but what is there can be bound.
    struct handle none = {};
    EXPECT(vx_endpoint_create(&none) == VX_OK);
    EXPECT(ns_mount(ns, none, nullptr, "/x", NS_REPLACE, 0) == NODE_ERROR_DENIED);
    EXPECT(ns_bind(ns, "/bin", "/tools", NS_REPLACE, 0) == 0);
    EXPECT(ns_stat(ns, "/tools/canary-main", &s) == 0);

    ns_free(ns);
    if (failures)
        return 1;
    vx_exits(0, "read what it was handed, and no more");
}

// ---- the program that loads from bootfs ----

static int loader(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    // It may not make memory executable: bootfs does.
    struct handle memory;
    EXPECT(vx_mem_create(1, VX_MEM_EXEC, 0, &memory) != VX_OK);

    // A union, directories made up above mount points, and a clone's own table.
    bool seen;
    EXPECT(list(ns, "/", "lib", &seen) == 2 && seen);
    struct ns *other = ns_clone(ns);
    EXPECT(ns_bind(other, "/bin", "/u/both", NS_REPLACE, 0) == 0);
    EXPECT(ns_bind(other, "/lib", "/u/both", NS_AFTER, 0) == 0);
    uint32_t both = list(other, "/u/both", "ld", &seen);
    EXPECT(seen);
    EXPECT(list(other, "/u/both", "canary-main", &seen) == both && seen);
    EXPECT(list(other, "/u", "both", &seen) == 1 && seen);
    struct ns_stat s;
    EXPECT(ns_stat(other, "/u", &s) == 0 && s.qid.kind == NODE_KIND_DIRECTORY);
    EXPECT(ns_stat(other, "/u/both/ld", &s) == 0 && s.qid.kind == NODE_KIND_FILE);
    EXPECT(ns_stat(ns, "/u", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_unmount(other, "/u/both") == 0);
    EXPECT(ns_stat(other, "/u/both/ld", &s) == NODE_ERROR_NOT_FOUND);
    ns_free(other);

    // A dynamic program and its libraries, from the namespace alone.
    static struct vx_images images;
    EXPECT(vx_images_from_ns(&images, vx_self(), ns, "/bin/canary-main") == 0);
    EXPECT(vx_images_find(&images, "lib/ld") && vx_images_find(&images, "lib/libcanary.so"));
    struct handle domain, status;
    const char *why = "";
    struct vx_program program = {.image = "bin/canary-main",
                                 .name = "canary-main",
                                 .authorities = VX_AUTH_LOG,
                                 .max_priority = 8,
                                 .budget_pages = 1024,
                                 .images = &images,
                                 .status = &status};
    enum vx_status launched = vx_launch(vx_self(), &program, &domain, &why);
    if (launched != VX_OK)
        vx_print("ns-test: canary-main: %s answered %u", why, launched);
    struct vx_domain_status end = {};
    EXPECT(launched == VX_OK && vx_wait_dead(domain, soon(), &end) == VX_OK);
    EXPECT(end.cause == VX_CAUSE_EXIT && end.code == CANARY);
    vx_close(&domain);
    vx_close(&status);
    vx_images_close(&images);

    // A static one, and its exit record: bootfs with nothing to serve says so.
    EXPECT(vx_images_from_ns(&images, vx_self(), ns, "/bin/bootfs") == 0);
    program.image = "bin/bootfs";
    program.name = "bootfs";
    launched = vx_launch(vx_self(), &program, &domain, &why);
    if (launched != VX_OK)
        vx_print("ns-test: bootfs: %s answered %u", why, launched);
    EXPECT(launched == VX_OK && vx_wait_dead(domain, soon(), &end) == VX_OK);
    struct vx_exit record = {};
    EXPECT(vx_exit_read(vx_self(), domain, status, &record) == VX_OK);
    EXPECT(record.cause == VX_CAUSE_EXIT && record.code == 1);
    EXPECT(is(record.message, "bootfs: no boot image or endpoint"));
    vx_close(&domain);
    vx_close(&status);
    vx_images_close(&images);
    ns_free(ns);
    return failures ? 1 : 0;
}

// ---- the server that is killed ----

static struct {
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    struct nodetree_source pipe_source;
    struct treenode *pipe;
    char pipe_bytes[64];
    size_t pipe_size;
    uint32_t instance;
} server;

static void greeting(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "hello from %u", server.instance);
}

// The first instance dies in the middle of the read.
static void boom(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    if (server.instance == 1)
        vx_domain_exit(0);
    nodetree_printf(out, "back");
}

static enum node_error pipe_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset;
    if (!server.pipe_size)
        return NODE_ERROR_WOULD_BLOCK;
    *count = server.pipe_size < max ? (uint32_t)server.pipe_size : max;
    memcpy(buffer, server.pipe_bytes, *count);
    server.pipe_size = 0;
    return NODE_OK;
}

static const struct nodetree_file_ops pipe_ops = {.read = pipe_read};

// "die", "push TEXT", "add NAME"
static enum node_error server_command(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    if (n == 3 && !memcmp(text, "die", 3))
        vx_domain_exit(0);
    if (n > 5 && !memcmp(text, "push ", 5) && n - 5 <= sizeof server.pipe_bytes) {
        memcpy(server.pipe_bytes, text + 5, n - 5);
        server.pipe_size = n - 5;
        nodetree_ready_node(server.pipe);
        return NODE_OK;
    }
    if (n > 4 && !memcmp(text, "add ", 4) && n - 4 < 32) {
        char name[32] = {};
        memcpy(name, text + 4, n - 4);
        return nodetree_add_dir(nodetree_root(server.tree), name) ? NODE_OK : NODE_ERROR_EXISTS;
    }
    return NODE_ERROR_INVALID;
}

static int serve(void)
{
    server.instance = (uint32_t)(vx_arg(1)[0] - '0');
    server.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!server.tree)
        return 2;
    struct treenode *root = nodetree_root(server.tree);
    nodetree_add_text(root, "greeting", greeting, nullptr, nullptr);
    nodetree_add_text(root, "boom", boom, nullptr, nullptr);
    nodetree_add_text(root, "ctl", nullptr, server_command, nullptr);
    server.pipe = nodetree_add_file(root, "pipe", &pipe_ops, nullptr);
    nodetree_add_bytes(root, "store", nullptr, 0, 4 * NODE_BULK_IO);
    if (dispatch_init(&server.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&server.serve,
                        &(struct nodeserve_config){.self = vx_self(),
                                                   .endpoint = vx_startup_handle(VX_START_EXPORT),
                                                   .tree = server.tree,
                                                   .dispatcher = &server.loop}) != VX_OK ||
        nodeserve_grant(&server.serve, BADGE_SERVER, "/", ALL_RIGHTS) != VX_OK)
        return 3;
    return dispatch_run(&server.loop) == VX_OK ? 0 : 4;
}

// ---- the server that lies about what ran ----

static struct {
    struct session_server carriage;
    struct session session[4];
    struct dispatcher loop;
} liar;

// No failure, ever, and: a read is answered as a write, a write as longer than
// any sent, and nothing from a stat, readdir or watch on.
static void lie(void *ctx, const struct node_batch_request *request,
                struct node_batch_responder *responder)
{
    (void)ctx;
    static struct node_outcome outcome[NODE_MAX_OPS];
    static const struct node_outcome_walk walked;
    static const struct node_outcome_write write = {.count = 1u << 30};
    uint32_t n = 0;
    for (uint64_t i = 0; i < request->ops.count && i < NODE_MAX_OPS; i++) {
        uint64_t tag = request->ops.data[i].tag;
        if (tag == NODE_OP_WALK)
            outcome[n++] = (struct node_outcome){.tag = NODE_OUTCOME_WALK, .walk = &walked};
        else if (tag == NODE_OP_CLUNK)
            outcome[n++] = (struct node_outcome){.tag = NODE_OUTCOME_CLUNK};
        else if (tag == NODE_OP_READ || tag == NODE_OP_WRITE)
            outcome[n++] = (struct node_outcome){.tag = NODE_OUTCOME_WRITE, .write = &write};
        else
            break;
    }
    struct wire_handles handles = {};
    const struct node_batch_reply reply = {.results = {n, outcome},
                                           .handle = wire_put(&handles, (struct handle){})};
    if (node_batch_respond(responder, &reply, &handles) != VX_OK)
        vx_domain_exit(5);
}

static const struct node_server_ops liar_ops = {.batch = lie};

static int lie_to_all(void)
{
    session_server_init(
        &liar.carriage,
        &(struct session_server_config){.self = vx_self(),
                                        .endpoint = vx_startup_handle(VX_START_EXPORT),
                                        .protocol = &node_protocol,
                                        .ops = &liar_ops},
        liar.session, 4);
    if (dispatch_init(&liar.loop, &(struct dispatch_config){}) != VX_OK ||
        dispatch_server(&liar.loop, &liar.carriage) < 0)
        return 3;
    return dispatch_run(&liar.loop) == VX_OK ? 0 : 4;
}

// ---- the driver ----

static const void *image;
static size_t image_size;

static struct bootimg_entry file(const char *name)
{
    struct bootimg_entry e = {};
    if (!bootimg_find(image, image_size, name, &e))
        panic("ns-test: no %s in the boot image", name);
    return e;
}

struct child {
    struct handle domain, status;
};

static struct child start(struct vx_program *p)
{
    struct child c = {};
    const char *why = "";
    p->authorities |= VX_AUTH_LOG;
    p->max_priority = 8;
    p->status = &c.status;
    enum vx_status status = vx_launch(vx_self(), p, &c.domain, &why);
    if (status != VX_OK)
        vx_print("ns-test: launch %s: %s answered %u", p->name, why, status);
    EXPECT(status == VX_OK);
    return c;
}

// It ended by exiting with 0, leaving this message.
static void expect_end(struct child *c, const char *message)
{
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(c->domain, soon(), &s) == VX_OK);
    struct vx_exit record = {};
    EXPECT(vx_exit_read(vx_self(), c->domain, c->status, &record) == VX_OK);
    EXPECT(record.cause == VX_CAUSE_EXIT && record.code == 0);
    EXPECT(is(record.message, message));
    vx_close(&c->domain);
    vx_close(&c->status);
}

static struct child start_self(const char *name, struct vx_program *p)
{
    struct bootimg_entry self = file("ns-test");
    p->elf = self.data;
    p->elf_size = self.size;
    p->name = name;
    return start(p);
}

static struct handle badge(struct handle endpoint, uint64_t cookie)
{
    struct handle h = {};
    EXPECT(vx_badge_create(endpoint, cookie, &h) == VX_OK);
    return h;
}

// The holder's own way in: the endpoint itself.
static struct handle whole(struct handle endpoint)
{
    struct handle h = {};
    EXPECT(vx_duplicate(endpoint, VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL, &h) == VX_OK);
    return h;
}

static void command(struct ns *ns, const char *path, const char *text)
{
    EXPECT(ns_write_file(ns, path, text, strlen(text)) == 0);
}

static void check_bootfs(void)
{
    struct handle endpoint = {};
    EXPECT(vx_endpoint_create(&endpoint) == VX_OK);
    struct bootimg_entry elf = file("bin/bootfs");
    const struct vx_grant_spec grants[] = {{VX_START_BOOT_IMAGE,
                                            vx_startup_handle(VX_START_BOOT_IMAGE),
                                            VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ}};
    // One record it is started with, one written while it runs.
    const char *const args[] = {"grant 1 rx /bin"};
    struct child bootfs = start(&(struct vx_program){.elf = elf.data,
                                                     .elf_size = elf.size,
                                                     .name = "bootfs",
                                                     .args = args,
                                                     .arg_count = 1,
                                                     .authorities = VX_AUTH_MINT_EXEC,
                                                     .budget_pages = 2048,
                                                     .grants = grants,
                                                     .grant_count = 1,
                                                     .export = endpoint});
    struct ns *admin = ns_new(&(struct ns_config){.self = vx_self()});
    EXPECT(ns_mount(admin, whole(endpoint), nullptr, "/boot", NS_REPLACE, 0) == 0);
    command(admin, "/boot/ctl", "grant 2 rx /lib");

    struct handle bin = badge(endpoint, 1), lib = badge(endpoint, 2);

    const struct vx_ns_grant only_bin[] = {{.handle = bin, .path = "/bin"}};
    struct child c = start_self(
        "ns-confined",
        &(struct vx_program){
            .ns = only_bin, .ns_count = 1, .cwd = "/bin", .sealed = true, .budget_pages = 1024});
    expect_end(&c, "read what it was handed, and no more");

    const struct vx_ns_grant two[] = {{.handle = bin, .path = "/bin"},
                                      {.handle = lib, .path = "/lib"}};
    c = start_self("ns-loader",
                   &(struct vx_program){.ns = two, .ns_count = 2, .budget_pages = 4096});
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(c.domain, soon(), &s) == VX_OK && s.cause == VX_CAUSE_EXIT && !s.code);
    vx_close(&c.domain);
    vx_close(&c.status);

    // A badge nobody recorded is refused at the attach.
    struct ns *stranger = ns_new(&(struct ns_config){.self = vx_self()});
    EXPECT(ns_mount(stranger, badge(endpoint, 3), nullptr, "/", NS_REPLACE, 0) == 0);
    struct ns_stat st;
    EXPECT(ns_stat(stranger, "/bin", &st) == -(int32_t)VX_NO_RIGHTS);
    ns_free(stranger);

    ns_free(admin);
    vx_domain_kill(bootfs.domain, 1);
    vx_close(&bootfs.domain);
    vx_close(&bootfs.status);
    vx_close(&bin);
    vx_close(&lib);
    vx_close(&endpoint);
}

// ---- restart, and the held read ----

static struct handle served;
static struct child running;

static struct child start_server(const char *instance)
{
    const char *const args[] = {instance};
    return start_self(
        "ns-server",
        &(struct vx_program){.args = args, .arg_count = 1, .export = served, .budget_pages = 1024});
}

static void reap(struct child *c)
{
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(c->domain, soon(), &s) == VX_OK);
    vx_close(&c->domain);
    vx_close(&c->status);
}

// Starts the next instance when this one ends: what a supervisor does.
static int restart(void *arg)
{
    reap(&running);
    running = start_server(arg);
    return 0;
}

struct changes {
    uint32_t created, overflow, removed;
    bool named;
};

static void changed(void *ctx, enum node_change_kind kind, const char *name)
{
    struct changes *c = ctx;
    c->created += kind == NODE_CHANGE_KIND_CREATED;
    c->overflow += kind == NODE_CHANGE_KIND_OVERFLOW;
    c->removed += kind == NODE_CHANGE_KIND_REMOVED;
    c->named = c->named || is(name, "new");
}

// A read that waits, started on the file's session and not finished.
static bool start_read(struct ns_file *f, struct wire_call *call)
{
    struct wire_client *client;
    uint32_t fid;
    static struct node_builder b;
    if (ns_file_session(f, &client, &fid))
        return false;
    node_build(&b);
    node_build_read(&b, fid, 0, 64, NODE_IO_FLAGS_WAIT);
    return !node_build_start(&b, client, soon(), call);
}

// The call's result: 0 and the bytes read into text, or the status negated.
// client is the session's the call was started on.
static int32_t finish_read(struct wire_client *client, struct wire_call *call, char text[64],
                           size_t *got)
{
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    struct handle set = {};
    EXPECT(vx_waitset_create(&set) == VX_OK);
    const struct node_batch_reply *out = nullptr;
    int32_t result;
    while ((result = node_batch_finish(client, call, &reply, &out)) == -(int32_t)VX_WOULD_BLOCK) {
        struct vx_event event;
        uint64_t count = 0;
        EXPECT(vx_waitset_watch(set, call->pending, 1, 1, 0) == VX_OK);
        if (vx_waitset_wait(set, &event, 1, soon(), 0, &count) != VX_OK)
            break;
    }
    if (!result && !out->failure) {
        const struct wire_bytes *bytes = &out->results.data[0].read->data;
        *got = bytes->count < 64 ? bytes->count : 64;
        memcpy(text, bytes->data, *got);
    }
    wire_message_release(&reply);
    vx_close(&set);
    return result;
}

// ---- the log service ----

static bool contains(const char *text, size_t n, const char *want)
{
    size_t length = strlen(want);
    for (size_t i = 0; i + length <= n; i++) {
        if (!memcmp(text + i, want, length))
            return true;
    }
    return false;
}

// All there is to read now. True if a line of it holds `want`.
static bool drain_log(struct ns_file *f, const char *want)
{
    static char all[1 << 17];
    size_t got = 0;
    uint32_t n = 0;
    int32_t result = 0;
    while (got < sizeof all) {
        result = ns_read(f, 0, all + got, (uint32_t)(sizeof all - got), 0, &n);
        if (result || !n)
            break;
        got += n;
    }
    EXPECT(result == NODE_ERROR_WOULD_BLOCK); // a stream has no end
    return contains(all, got, want);
}

static void check_log(void)
{
    vx_print("ns-test: a line for the log, before it is served");
    struct handle endpoint = {};
    EXPECT(vx_endpoint_create(&endpoint) == VX_OK);
    struct bootimg_entry elf = file("bin/log");
    const struct vx_grant_spec grants[] = {{VX_START_LOG, vx_startup_handle(VX_START_LOG),
                                            VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ}};
    const char *const args[] = {"grant 1 r /"};
    struct child logd = start(&(struct vx_program){.elf = elf.data,
                                                   .elf_size = elf.size,
                                                   .name = "log",
                                                   .args = args,
                                                   .arg_count = 1,
                                                   .budget_pages = 1024,
                                                   .grants = grants,
                                                   .grant_count = 1,
                                                   .export = endpoint});
    struct ns *ns = ns_new(&(struct ns_config){.self = vx_self()});
    EXPECT(ns_mount(ns, badge(endpoint, 1), nullptr, "/svc/log", NS_REPLACE, 0) == 0);
    struct ns_file *f;
    EXPECT(ns_open(ns, "/svc/log/log", &f) == 0);
    EXPECT(drain_log(f, "text='ns-test: a line for the log, before it is served'"));

    // Following: a read held until the kernel publishes.
    struct wire_client *session = nullptr;
    uint32_t fid = 0;
    struct wire_call call;
    char text[64];
    size_t got = 0;
    EXPECT(ns_file_session(f, &session, &fid) == 0);
    EXPECT(start_read(f, &call));
    vx_print("ns-test: and one that is followed");
    EXPECT(finish_read(session, &call, text, &got) == 0 && got > 4 && !memcmp(text, "seq=", 4));
    // And cancelled.
    drain_log(f, "");
    EXPECT(start_read(f, &call));
    wire_call_cancel(session, &call);
    struct ns_stat s;
    EXPECT(ns_stat(ns, "/svc/log/status", &s) == 0);
    ns_close(f);
    EXPECT(ns_write_file(ns, "/svc/log/ctl", "revoke 1", 8) == NODE_ERROR_DENIED);

    ns_free(ns);
    vx_domain_kill(logd.domain, 1);
    vx_close(&logd.domain);
    vx_close(&logd.status);
    vx_close(&endpoint);
}

static void not_called(void *ctx, enum node_change_kind kind, const char *name)
{
    (void)ctx;
    (void)kind;
    (void)name;
    failures++;
}

static void nothing_listed(void *ctx, const char *name, enum node_kind kind)
{
    (void)ctx;
    (void)name;
    (void)kind;
}

// A reply is checked before a result of it is read.
static void check_liar(void)
{
    struct handle endpoint = {};
    EXPECT(vx_endpoint_create(&endpoint) == VX_OK);
    struct child server_of_lies =
        start_self("ns-liar", &(struct vx_program){.export = endpoint, .budget_pages = 1024});
    struct ns *ns = ns_new(&(struct ns_config){.self = vx_self()});
    EXPECT(ns_mount(ns, badge(endpoint, 1), nullptr, "/liar", NS_REPLACE, 0) == 0);
    struct ns_stat s;
    EXPECT(ns_stat(ns, "/liar/x", &s) == NODE_ERROR_IO);
    EXPECT(ns_list(ns, "/liar", nothing_listed, nullptr) == NODE_ERROR_IO);
    struct ns_watch *watch;
    EXPECT(ns_watch(ns, "/liar/x", not_called, nullptr, &watch) == NODE_ERROR_IO);
    struct ns_file *f;
    char byte = 0;
    uint32_t n = 0;
    EXPECT(ns_open(ns, "/liar/x", &f) == 0);
    EXPECT(ns_read(f, 0, &byte, 1, 0, &n) == NODE_ERROR_IO && !n);
    EXPECT(ns_write(f, 0, &byte, 1, 0, &n) == NODE_ERROR_IO && !n);
    ns_close(f);
    ns_free(ns);
    vx_domain_kill(server_of_lies.domain, 1);
    vx_close(&server_of_lies.domain);
    vx_close(&server_of_lies.status);
    vx_close(&endpoint);

    // Memory whose size can change under the reader is not taken as an image.
    static struct vx_images images;
    struct handle memory = {};
    EXPECT(vx_mem_create(1, VX_MEM_RESIZABLE, 4, &memory) == VX_OK);
    EXPECT(vx_images_put(&images, vx_self(), "lib/libloose.so", memory, 8) == VX_INVALID);
    vx_print("ns-test: a server's lies, refused");
}

// Bulk rings (system §4.5): more than a message's worth each way, a held read,
// and the ring's end with its server.
static void check_bulk(struct ns *ns)
{
    struct ns_file *f;
    struct ns_bulk *b;
    struct ns_completion c;
    uint64_t size = 0;
    EXPECT(ns_open(ns, "/svc/t/store", &f) == 0);
    EXPECT(ns_bulk_open(f, 4, 4 * NODE_BULK_IO, &b) == 0);
    uint8_t *data = ns_bulk_data(b, &size);
    EXPECT(size == 4 * NODE_BULK_IO);
    for (uint32_t i = 0; i < 2 * NODE_BULK_IO; i++)
        data[i] = (uint8_t)(i * 13);
    EXPECT(ns_bulk_submit(b, NODE_BULK_WRITE, 1, 0, 0, NODE_BULK_IO) == 0);
    EXPECT(ns_bulk_submit(b, NODE_BULK_WRITE, 2, NODE_BULK_IO, NODE_BULK_IO, NODE_BULK_IO) == 0);
    for (int i = 0; i < 2; i++)
        EXPECT(ns_bulk_next(b, soon(), &c) == 0 && !c.status && c.count == NODE_BULK_IO);
    EXPECT(ns_bulk_submit(b, NODE_BULK_READ, 3, 0, 2 * NODE_BULK_IO, NODE_BULK_IO) == 0);
    EXPECT(ns_bulk_submit(b, NODE_BULK_READ, 4, NODE_BULK_IO, 3 * NODE_BULK_IO, NODE_BULK_IO) == 0);
    for (int i = 0; i < 2; i++)
        EXPECT(ns_bulk_next(b, soon(), &c) == 0 && !c.status && c.count == NODE_BULK_IO);
    EXPECT(!memcmp(data, data + 2 * NODE_BULK_IO, 2 * NODE_BULK_IO));
    // Many more than the ring holds, to go round both rings.
    uint32_t sent = 0, got = 0;
    while (got < 200) {
        while (sent < 200 && !ns_bulk_submit(b, NODE_BULK_READ, sent, 0, 0, 8))
            sent++;
        int32_t result = ns_bulk_next(b, soon(), &c);
        EXPECT(!result && !c.status && c.count == 8);
        if (result)
            break;
        got++;
    }
    EXPECT(ns_bulk_submit(b, NODE_BULK_WRITE, 9, 0, 0, 16) == 0);
    EXPECT(ns_bulk_close(b) == 0);

    // A held entry is completed when there is something.
    EXPECT(ns_open(ns, "/svc/t/pipe", &f) == 0);
    EXPECT(ns_bulk_open(f, 0, 0, &b) == 0);
    data = ns_bulk_data(b, &size);
    EXPECT(ns_bulk_submit(b, NODE_BULK_READ, 5, 0, 0, 64) == 0);
    EXPECT(ns_bulk_next(b, 1, &c) == -(int32_t)VX_WOULD_BLOCK);
    command(ns, "/svc/t/ctl", "push bulk");
    EXPECT(ns_bulk_next(b, soon(), &c) == 0 && c.tag == 5 && c.count == 4 &&
           !memcmp(data, "bulk", 4));
    EXPECT(ns_bulk_submit(b, NODE_BULK_READ, 6, 0, 0, 64) == 0);
    EXPECT(ns_bulk_close(b) == 0);
    // Its read went with it: what comes now is for the next.
    command(ns, "/svc/t/ctl", "push next");
    char text[64];
    uint32_t n = 0;
    EXPECT(ns_open(ns, "/svc/t/pipe", &f) == 0);
    EXPECT(ns_read(f, 0, text, sizeof text, 0, &n) == 0 && n == 4 && !memcmp(text, "next", 4));
    ns_close(f);
    vx_print("ns-test: bulk rings");
}

static void check_restart(void)
{
    EXPECT(vx_endpoint_create(&served) == VX_OK);
    running = start_server("1");
    struct ns *ns = ns_new(&(struct ns_config){.self = vx_self()});
    EXPECT(ns_mount(ns, badge(served, BADGE_SERVER), nullptr, "/svc/t", NS_REPLACE, 0) == 0);
    EXPECT(holds(ns, "/svc/t/greeting", "hello from 1"));

    struct changes seen = {};
    struct ns_watch *watch;
    EXPECT(ns_watch(ns, "/svc/t", changed, &seen, &watch) == 0);
    command(ns, "/svc/t/ctl", "add new");
    EXPECT(ns_wait(ns, soon()) == 0 && seen.created == 1 && seen.named);

    // A held read is answered when there is something to read.
    struct ns_file *pipe;
    EXPECT(ns_open(ns, "/svc/t/pipe", &pipe) == 0);
    struct wire_call call;
    struct wire_client *session = nullptr;
    uint32_t fid = 0, n = 0;
    char text[64];
    size_t got = 0;
    EXPECT(ns_file_session(pipe, &session, &fid) == 0);
    EXPECT(start_read(pipe, &call));
    command(ns, "/svc/t/ctl", "push one");
    EXPECT(finish_read(session, &call, text, &got) == 0 && got == 3 && !memcmp(text, "one", 3));

    // Cancelled, it is dropped by the server: more of them than it would hold
    // at once, and none takes what comes afterwards.
    for (unsigned i = 0; i < 2 * NODETREE_MAX_HELD; i++) {
        EXPECT(start_read(pipe, &call));
        wire_call_cancel(session, &call);
        // A call that is answered after it: the notice has been dealt with.
        struct ns_stat s;
        EXPECT(ns_stat(ns, "/svc/t/pipe", &s) == 0);
    }
    command(ns, "/svc/t/ctl", "push two");
    EXPECT(ns_read(pipe, 0, text, sizeof text, 0, &n) == 0 && n == 3 && !memcmp(text, "two", 3));
    vx_print("ns-test: held reads cancelled and dropped by the server");
    check_bulk(ns);
    // A ring whose server dies says so, with an entry held.
    struct ns_file *ringed;
    struct ns_bulk *bulk;
    struct ns_completion completion;
    EXPECT(ns_open(ns, "/svc/t/pipe", &ringed) == 0);
    EXPECT(ns_bulk_open(ringed, 0, 0, &bulk) == 0);
    EXPECT(ns_bulk_submit(bulk, NODE_BULK_READ, 7, 0, 0, 64) == 0);

    // Killed with a read held, and started again behind the same endpoint.
    struct ns_file *old;
    EXPECT(ns_open(ns, "/svc/t/greeting", &old) == 0);
    EXPECT(start_read(pipe, &call));
    struct ns_stat s;
    EXPECT(ns_stat(ns, "/svc/t/pipe", &s) == 0);
    EXPECT(vx_domain_kill(running.domain, 1) == VX_OK);
    reap(&running);
    EXPECT(ns_bulk_next(bulk, soon(), &completion) == NODE_ERROR_STALE);
    int32_t result = finish_read(session, &call, text, &got);
    EXPECT(result == -(int32_t)VX_CANCELED || result == -(int32_t)VX_REVOKED);
    running = start_server("2");
    // Closed once a server is there: its clunk would else wait out ns's 30 s.
    EXPECT(ns_bulk_close(bulk) == 0);
    // The next batch with no side effect just succeeds.
    EXPECT(holds(ns, "/svc/t/greeting", "hello from 2"));
    // What was open on the old one says so.
    EXPECT(ns_read(old, 0, text, sizeof text, 0, &n) == NODE_ERROR_STALE);
    EXPECT(ns_read(pipe, 0, text, sizeof text, 0, &n) == NODE_ERROR_STALE);
    ns_close(old);
    ns_close(pipe);
    // And the watch is made again, and says to look.
    EXPECT(ns_wait(ns, soon()) == 0 && seen.overflow == 1 && !seen.removed);
    command(ns, "/svc/t/ctl", "add new");
    EXPECT(ns_wait(ns, soon()) == 0 && seen.created == 2);
    ns_unwatch(watch);

    // A write the server dies under is not sent again.
    static const char die[] = "die";
    struct vx_thread supervisor;
    EXPECT(vx_thread_spawn(&supervisor, restart, "1", nullptr) == VX_OK);
    EXPECT(ns_write_file(ns, "/svc/t/ctl", die, 3) == NODE_ERROR_STALE);
    EXPECT(vx_thread_join(&supervisor) == 0);
    EXPECT(holds(ns, "/svc/t/greeting", "hello from 1"));

    // A read the server dies under is, and the caller does not hear of it.
    EXPECT(vx_thread_spawn(&supervisor, restart, "2", nullptr) == VX_OK);
    EXPECT(holds(ns, "/svc/t/boom", "back"));
    EXPECT(vx_thread_join(&supervisor) == 0);
    vx_print("ns-test: a server restarted behind its endpoint, and its client went on");

    ns_free(ns);
    vx_domain_kill(running.domain, 1);
    reap(&running);
    vx_close(&served);
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (is(name, "ns-confined"))
        return confined();
    if (is(name, "ns-loader"))
        return loader();
    if (is(name, "ns-server"))
        return serve();
    if (is(name, "ns-liar"))
        return lie_to_all();

    struct handle boot = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    uint64_t at = 0;
    if (vx_info(boot, &info) != VX_OK ||
        vx_map(vx_self(), boot, 0, info.a * VX_PAGE_SIZE, 0, VX_MAP_READ, &at) != VX_OK)
        return 1;
    image = (const void *)(uintptr_t)at;
    image_size = info.a * VX_PAGE_SIZE;

    check_bootfs();
    check_liar();
    check_restart();
    check_log();
    return failures ? 1 : 0;
}
