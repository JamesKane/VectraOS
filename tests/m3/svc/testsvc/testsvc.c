// SPDX-License-Identifier: BSD-2-Clause
// What the launcher starts in its boot tests (M03 exit criteria; system §7.3).
// The first argument chooses the part: a server, one that stops answering, one
// that never answers, one that faults, a hardware service that does not start,
// those that check what they see from their own namespaces, and the programs
// the checker launches itself. It loads liburt (system §11.1).
#include <drvclass/block.h>
#include <launch/launch.h>
#include <node/client.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <port/kit.h>
#include <rt/format.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)

static uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("testsvc: line %d failed", __LINE__);                                         \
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

// Forever if ms is 0.
static void nap(uint64_t ms)
{
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        vx_signal_wait(never, 1, ms ? now() + ms * MS : 0, 0, &bits);
    vx_close(&never);
}

static bool is(const char *a, const char *b)
{
    return strlen(a) == strlen(b) && !memcmp(a, b, strlen(a));
}

// ---- the server ----

static struct {
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    uint64_t nonce;
} server;

static void greeting(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "hello %llu", (unsigned long long)server.nonce);
}

static struct dispatch_timer hang_timer;

static void hang(struct dispatch_timer *t);

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // From any client, and once this call has been answered: what asks has seen
    // what it needed to see of the server first.
    if (is(vx_arg(1), "hang-asked") && n == 4 && !memcmp(text, "hang", 4)) {
        dispatch_timer_arm(&server.loop, &hang_timer, now(), 0, hang);
        return NODE_OK;
    }
    bool holder = !nodetree_session_grant(nodetree_caller(server.tree));
    if (holder && n == 3 && !memcmp(text, "bye", 3)) {
        vx_print("testsvc: took its shutdown line");
        return NODE_OK;
    }
    return holder ? nodeserve_command(&server.serve, text, n) : NODE_ERROR_DENIED;
}

// ---- the one that stops answering ----

static void hang(struct dispatch_timer *t)
{
    (void)t;
    vx_print("testsvc: stops answering");
    nap(0);
}

static int serve(void)
{
    if (vx_random_read(&server.nonce, sizeof server.nonce) != VX_OK)
        return 2;
    server.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!server.tree)
        return 2;
    struct treenode *root = nodetree_root(server.tree);
    nodetree_add_text(root, "greeting", greeting, nullptr, nullptr);
    nodetree_add_text(root, "ctl", nullptr, control, nullptr);
    if (dispatch_init(&server.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&server.serve,
                        &(struct nodeserve_config){.self = vx_self(),
                                                   .endpoint = vx_startup_handle(VX_START_EXPORT),
                                                   .tree = server.tree,
                                                   .dispatcher = &server.loop}) != VX_OK)
        return 3;
    for (unsigned i = 2; vx_arg(i); i++)
        nodeserve_command(&server.serve, vx_arg(i), strlen(vx_arg(i)));
    // Ready, and answering for long enough that the launcher has sent beats.
    if (is(vx_arg(1), "hang"))
        dispatch_timer_arm(&server.loop, &hang_timer, now() + 4000 * MS, 0, hang);
    return dispatch_run(&server.loop) == VX_OK ? 0 : 4;
}

// ---- the one that faults ----

[[gnu::noinline]] static void fall(volatile uint32_t *at, unsigned depth)
{
    if (depth)
        fall(at, depth - 1);
    else
        *at = 1;
    __asm__ volatile(""); // not a tail call: each depth keeps its frame
}

// ---- looking ----

// A whole file as a string; false if it cannot be read.
static bool text_of(struct ns *ns, const char *path, char *out, size_t size)
{
    size_t got = 0;
    int32_t result = ns_read_file(ns, path, out, size - 1, &got);
    out[result ? 0 : got] = '\0';
    return !result;
}

static bool contains(const char *text, const char *want)
{
    size_t n = strlen(want);
    for (; *text; text++) {
        size_t i = 0;
        while (i < n && text[i] == want[i])
            i++;
        if (i == n)
            return true;
    }
    return false;
}

// What is bound to happen is waited for, however slow the machine: the runner's
// own limit is the only watchdog. A turn of such a wait, which says now and then
// what is still awaited, so that a run the runner ends shows it.
static void awaiting(const char *what)
{
    static uint64_t next;
    if (now() >= next) {
        if (next)
            vx_print("testsvc: still waiting for '%s'", what);
        next = now() + 10000 * MS;
    }
    nap(20);
}

// Whether the launcher's status holds a line beginning so, as it is now.
static bool has_status(struct ns *ns, const char *want)
{
    static char status[4096];
    return text_of(ns, "/svc/launcher/status", status, sizeof status) && contains(status, want);
}

static void wait_status(struct ns *ns, const char *want)
{
    while (!has_status(ns, want))
        awaiting(want);
}

static int32_t tell(struct ns *ns, const char *path, const char *line)
{
    return ns_write_file(ns, path, line, strlen(line));
}

static void verdict(const char *name)
{
    static uint32_t before;
    vx_print("vx-check: m3.%s %s", name, failures == before ? "pass" : "fail");
    before = failures;
}

// ---- the default boot's check ----

// The log through the namespace: the launcher's first line is in it.
static bool log_holds(struct ns *ns, const char *want)
{
    static char text[4096];
    struct ns_file *f;
    int32_t opened = ns_open(ns, "/svc/log/log", &f);
    if (opened) {
        vx_print("testsvc: open the log: %d", opened);
        return false;
    }
    // A line may lie across two reads: the end of one is kept.
    size_t kept = 0;
    uint32_t got = 0;
    bool found = false;
    while (!found && !ns_read(f, 0, text + kept, sizeof text - kept - 1, 0, &got) && got) {
        text[kept + got] = '\0';
        found = contains(text, want);
        size_t all = kept + got;
        kept = all < 128 ? all : 128;
        memmove(text, text + all - kept, kept);
    }
    ns_close(f);
    return found;
}

struct found {
    struct ns *ns;
    bool self;
};

static void see_process(void *ctx, const char *name, enum node_kind kind)
{
    struct found *f = ctx;
    if (kind != NODE_KIND_DIRECTORY)
        return;
    char path[64], text[256];
    size_t n = vx_snprintf(path, sizeof path, "/proc/%s/status", name);
    path[n] = '\0';
    if (text_of(f->ns, path, text, sizeof text) && contains(text, "up ")) {
        n = vx_snprintf(path, sizeof path, "/proc/%s/args", name);
        path[n] = '\0';
        f->self = text_of(f->ns, path, text, sizeof text) && is(text, "testsvc up\n");
    }
}

// For what another program has yet to say.
static void wait_log(struct ns *ns, const char *want)
{
    while (!log_holds(ns, want))
        awaiting(want);
}

// The generation of devmgr's latest "bound NAME" event, 0 if it has none.
static uint64_t last_bound(struct ns *ns, const char *name)
{
    static char text[4096];
    char want[48];
    size_t n = vx_snprintf(want, sizeof want, "bound %s\n", name);
    want[n] = '\0';
    uint64_t latest = 0;
    if (!text_of(ns, "/svc/devmgr/events", text, sizeof text))
        return 0;
    for (const char *c = text; *c;) {
        uint64_t generation = 0;
        while (*c >= '0' && *c <= '9')
            generation = generation * 10 + (uint64_t)(*c++ - '0');
        if (*c == ' ' && !strncmp(c + 1, want, n))
            latest = generation;
        while (*c && *c++ != '\n') {
        }
    }
    return latest;
}

// A driver of the device started after the one whose event was `before`.
static void wait_bound(struct ns *ns, const char *name, uint64_t before)
{
    while (last_bound(ns, name) <= before)
        awaiting(name);
}

// ---- a disk, by its port (M4) ----

#define SECOND_NS UINT64_C(1000000000)

static void see_name(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    char (*names)[32] = ctx;
    for (unsigned i = 0; i < 4; i++) {
        if (!names[i][0] && strlen(name) < 32) {
            memcpy(names[i], name, strlen(name) + 1);
            return;
        }
    }
}

// One request and its completion.
static bool transfer(struct port *p, uint32_t op, uint64_t sector, unsigned buffer, uint32_t offset,
                     uint32_t length)
{
    struct queue_cqe done = {};
    return port_submit(p, op, sector, buffer, offset, length, sector + 1) &&
           port_wait(p, &done, 0) && done.tag == sector + 1 && !done.status && done.count == length;
}

// The test disk among dev/block's names: opened, its first sector in buffer 0.
static void open_disk(struct ns *ns, struct port *p, char *name, uint8_t **at)
{
    static char names[4][32];
    for (;; awaiting("the test disk")) {
        memset(names, 0, sizeof names);
        if (ns_list(ns, "/svc/devmgr/dev/block", see_name, names))
            continue;
        for (unsigned i = 0; i < 4 && names[i][0]; i++) {
            static char path[64];
            if (memcmp(names[i], "block", 5))
                continue;
            vx_snprintf(path, sizeof path, "/svc/devmgr/dev/block/%s", names[i]);
            struct handle service = {};
            unsigned buffer;
            if (ns_connect(ns, path, &service) || port_open(p, vx_self(), service) != 0)
                continue;
            if (port_buffer(p, 2, &buffer, at) == 0 && transfer(p, 1, 0, buffer, 0, 512) &&
                !memcmp(*at, "VECTRA-DISK", 11)) {
                memcpy(name, names[i], 32);
                return;
            }
            port_close(p);
            vx_close(&service);
        }
    }
}

static void check_disk(struct ns *ns)
{
    static struct port p;
    static char name[32], line[48];
    uint8_t *at = nullptr;
    uint64_t sectors = 0, size = 0, flags = 0;
    open_disk(ns, &p, name, &at);
    EXPECT(port_info(&p, &sectors, &size, &flags) == 0 && sectors == 2048 && size == 512);
    // Written from one place in the buffer, read back to another, across a page.
    for (unsigned i = 0; i < 1024; i++)
        at[3584 + i] = (uint8_t)(i * 7 + 1);
    EXPECT(transfer(&p, 2, 8, 0, 3584, 1024) && transfer(&p, 3, 9, 0, 0, 0));
    memset(at, 0, 1024);
    EXPECT(transfer(&p, 1, 8, 0, 0, 1024) && at[0] == 1 && at[1023] == (uint8_t)(1023 * 7 + 1));
    struct queue_cqe done = {};
    EXPECT(port_submit(&p, 1, sectors, 0, 0, 512, 5) && port_wait(&p, &done, 0) &&
           done.status == PORT_ERROR_INVALID);
    verdict("port.disk");

    // With writes at the device: what a boot that provokes a panic does it on.
    for (unsigned i = 0; i < PORT_DEPTH; i++)
        EXPECT(port_submit(&p, 2, 16 + i, 0, 0, 512, i));
    (void)vx_log_write(1, "test: panic.now", 15);
    for (unsigned i = 0; i < PORT_DEPTH; i++)
        EXPECT(port_wait(&p, &done, 0) && !done.status);

#if VX_DEBUG
    // A device that does not answer: the request fails at its deadline, the
    // device is reset and works again.
    vx_snprintf(line, sizeof line, "stall %s", name);
    EXPECT(tell(ns, "/svc/devmgr/ctl", line) == 0);
    wait_log(ns, "virtio-blk: told to stall");
    EXPECT(port_submit(&p, 1, 8, 0, 0, 512, 6) && port_wait(&p, &done, 0) && done.tag == 6 &&
           done.status == PORT_ERROR_TIMED_OUT);
    EXPECT(transfer(&p, 1, 8, 0, 0, 512) && at[0] == 1);
    verdict("port.deadline");
#endif

#if VX_DEBUG
    // A running driver's DMA goes astray, behind a unit: the request fails, the
    // device is reset and works again.
    static char trusted[512];
    EXPECT(text_of(ns, "/svc/devmgr/trust", trusted, sizeof trusted));
    vx_snprintf(line, sizeof line, "%s unconfined", name);
    if (!contains(trusted, line)) {
        vx_snprintf(line, sizeof line, "stray %s", name);
        EXPECT(tell(ns, "/svc/devmgr/ctl", line) == 0);
        wait_log(ns, "virtio-blk: told to stray");
        EXPECT(port_submit(&p, 1, 8, 0, 0, 512, 8) && port_wait(&p, &done, 0) && done.tag == 8 &&
               done.status == PORT_ERROR_IO);
        // The unit's record may come after the device's completion, and the
        // reset for it with it: what is at the device then fails. Only after
        // the reset is the next request's fate the device's.
        wait_log(ns, "virtio-blk: reset after a fault");
        EXPECT(transfer(&p, 1, 8, 0, 0, 512) && at[0] == 1);
        verdict("port.stray");
    }
#endif

    // The driver is ended and started again; the client comes back to it and
    // finds what it wrote. The new driver is the one opened: the old one may
    // still answer for a while.
    uint64_t before = last_bound(ns, name);
    vx_snprintf(line, sizeof line, "restart %s", name);
    EXPECT(tell(ns, "/svc/devmgr/ctl", line) == 0);
    // With a session open on it: what is owed comes back, gone or done.
    EXPECT(port_submit(&p, 1, 8, 0, 0, 512, 7) && port_wait(&p, &done, 0) && done.tag == 7 &&
           (!done.status || done.status == PORT_ERROR_GONE));
    port_close(&p);
    wait_bound(ns, name, before);
    open_disk(ns, &p, name, &at);
    EXPECT(transfer(&p, 1, 8, 0, 0, 1024) && at[0] == 1);
    port_close(&p);
    verdict("port.restart");

#if VX_DEBUG
    // Killed with writes at its device, not asked to stop: each comes back, and
    // the next instance has the disk (drivers §5).
    open_disk(ns, &p, name, &at);
    before = last_bound(ns, name);
    for (unsigned i = 0; i < PORT_DEPTH; i++)
        EXPECT(port_submit(&p, 2, 32 + i, 0, 0, 512, i));
    vx_snprintf(line, sizeof line, "kill %s", name);
    EXPECT(tell(ns, "/svc/devmgr/ctl", line) == 0);
    for (unsigned i = 0; i < PORT_DEPTH; i++)
        EXPECT(port_wait(&p, &done, 0) && (!done.status || done.status == PORT_ERROR_GONE));
    port_close(&p);
    wait_bound(ns, name, before);
    open_disk(ns, &p, name, &at);
    EXPECT(transfer(&p, 1, 8, 0, 0, 1024) && at[0] == 1);
    port_close(&p);
    verdict("port.kill");
#endif
}

// An ARP request to the user network's gateway, and its answer.
// An NVMe disk by its GPT's disk GUID: opened, its header in buffer 0.
static void open_by_guid(struct ns *ns, struct port *p, const char *guid, char *name, uint8_t **at)
{
    static char names[4][32];
    for (;; awaiting("the NVMe disks")) {
        memset(names, 0, sizeof names);
        if (ns_list(ns, "/svc/devmgr/dev/block", see_name, names))
            continue;
        for (unsigned i = 0; i < 4 && names[i][0]; i++) {
            static char path[64];
            if (memcmp(names[i], "block", 5))
                continue;
            vx_snprintf(path, sizeof path, "/svc/devmgr/dev/block/%s", names[i]);
            struct handle service = {};
            unsigned buffer;
            if (ns_connect(ns, path, &service) || port_open(p, vx_self(), service) != 0)
                continue;
            if (port_buffer(p, 2, &buffer, at) == 0 && transfer(p, 1, 1, buffer, 0, 512) &&
                !memcmp(*at, "EFI PART", 8) && !memcmp(*at + 56, guid, 16)) {
                memcpy(name, names[i], 32);
                return;
            }
            port_close(p);
            vx_close(&service);
        }
    }
}

// One write that must be refused, and what is there read back as it was.
static bool refused(struct port *p, uint8_t *at, uint64_t block, unsigned count, int32_t with)
{
    struct queue_cqe done = {};
    if (!transfer(p, 1, block, 0, 0, count * 512))
        return false;
    memcpy(at + 4096, at, (size_t)count * 512);
    for (unsigned i = 0; i < count * 512; i++)
        at[i] ^= 0x5a;
    if (!port_submit(p, 2, block, 0, 0, count * 512, 9) || !port_wait(p, &done, 0) ||
        done.tag != 9 || done.status != with)
        return false;
    return transfer(p, 1, block, 0, 0, count * 512) && !memcmp(at, at + 4096, (size_t)count * 512);
}

// The write gate, and the driver's own reset (M07-1 §7). The boot disk's ESP
// is the ESP service's; nothing here writes what the gate permits.
static void check_nvme(struct ns *ns)
{
    static struct port boot, other;
    static char name[32], spare[32];
    uint8_t *at = nullptr, *there = nullptr;
    uint64_t sectors = 0, size = 0, flags = 0, record = 0;
    open_by_guid(ns, &boot, "VectraOS disk 01", name, &at);
    EXPECT(port_info(&boot, &sectors, &size, &flags) == 0 && size == 512 &&
           !(flags & BLOCK_F_READ_ONLY));
    // The record partition's first block, from the second entry.
    EXPECT(transfer(&boot, 1, 2, 0, 0, 512));
    memcpy(&record, at + 128 + 32, 8);
    const uint64_t one[] = {
        0, 1, 2, 33, 2047, record + 1, record + 1023, record + 1025, record + 2047, sectors - 1};
    for (unsigned i = 0; i < sizeof one / sizeof *one; i++)
        EXPECT(refused(&boot, at, one[i], 1, PORT_ERROR_DENIED));
    // Across two ranges that may each be written.
    EXPECT(refused(&boot, at, record - 1, 2, PORT_ERROR_DENIED));
    EXPECT(refused(&boot, at, record, 2, PORT_ERROR_DENIED));

    // Another disk: nothing of it, and it says so.
    open_by_guid(ns, &other, "VectraOS disk 02", spare, &there);
    EXPECT(port_info(&other, &sectors, &size, &flags) == 0 && flags & BLOCK_F_READ_ONLY);
    const uint64_t another[] = {0, 1, 2048, sectors - 1};
    for (unsigned i = 0; i < sizeof another / sizeof *another; i++)
        EXPECT(refused(&other, there, another[i], 1, PORT_ERROR_UNSUPPORTED));
    port_close(&boot);
    verdict("nvme.gate");

#if VX_DEBUG
    // Silent: the request fails at its deadline, and the controller is reset.
    static char line[48];
    struct queue_cqe done = {};
    vx_snprintf(line, sizeof line, "stall %s", spare);
    EXPECT(tell(ns, "/svc/devmgr/ctl", line) == 0);
    wait_log(ns, "nvme: told to stall");
    EXPECT(port_submit(&other, 1, 1, 0, 0, 512, 6) && port_wait(&other, &done, 0) &&
           done.tag == 6 && done.status == PORT_ERROR_TIMED_OUT);
    EXPECT(transfer(&other, 1, 1, 0, 0, 512) && !memcmp(there, "EFI PART", 8));
    verdict("nvme.deadline");

    static char trusted[512];
    EXPECT(text_of(ns, "/svc/devmgr/trust", trusted, sizeof trusted));
    vx_snprintf(line, sizeof line, "%s unconfined", spare);
    if (!contains(trusted, line)) {
        vx_snprintf(line, sizeof line, "stray %s", spare);
        EXPECT(tell(ns, "/svc/devmgr/ctl", line) == 0);
        wait_log(ns, "nvme: told to stray");
        EXPECT(port_submit(&other, 1, 1, 0, 0, 512, 8) && port_wait(&other, &done, 0) &&
               done.tag == 8 && done.status == PORT_ERROR_IO);
        wait_log(ns, "nvme: VXOTHER: reset after a DMA fault");
        EXPECT(transfer(&other, 1, 1, 0, 0, 512) && !memcmp(there, "EFI PART", 8));
        verdict("nvme.stray");
    }
#endif
    port_close(&other);
    // The one the run waits for: every check before it passed too.
    vx_print("vx-check: m3.nvme.done %s", failures ? "fail" : "pass");
}

static void check_net(struct ns *ns)
{
    static struct port p;
    struct handle service = {};
    unsigned buffer = 0;
    uint8_t *at = nullptr;
    uint64_t mac = 0, mtu = 0, link = 0;
    [[maybe_unused]] bool open = false; // read by an assert
    while (ns_connect(ns, "/svc/devmgr/dev/net/net0", &service) ||
           port_open(&p, vx_self(), service))
        awaiting("net0");
    EXPECT(port_info(&p, &mac, &mtu, &link) == 0 && mac && mtu == 1514 && link == 1);
    EXPECT(port_buffer(&p, 2, &buffer, &at) == 0);
    // Receives first: three places of 2 KiB; the frame goes from the fourth.
    for (unsigned i = 0; i < 3; i++)
        EXPECT(port_submit(&p, 1, 0, buffer, i * 2048, 2048, i));
    uint8_t *f = at + 3 * 2048;
    static const uint8_t arp[] = {0x08, 0x06, 0, 1, 0x08, 0, 6, 4, 0, 1};
    memset(f, 0, 60);
    memset(f, 0xff, 6);
    for (unsigned i = 0; i < 6; i++)
        f[6 + i] = f[22 + i] = (uint8_t)(mac >> (8 * i));
    memcpy(f + 12, arp, sizeof arp);
    memcpy(f + 28, (const uint8_t[]){10, 0, 2, 15}, 4);
    memcpy(f + 38, (const uint8_t[]){10, 0, 2, 2}, 4);
    EXPECT(port_submit(&p, 2, 0, buffer, 3 * 2048, 60, 10));
    bool sent = false, answered = false;
    struct queue_cqe done = {};
    while (!(sent && answered) && port_wait(&p, &done, 0)) {
        if (done.tag == 10) {
            sent = !done.status && done.count == 60;
        } else if (!done.status && done.count >= 42 && done.tag < 3) {
            const uint8_t *r = at + done.tag * 2048;
            // A reply, from the address asked for.
            answered |=
                r[12] == 0x08 && r[13] == 0x06 && r[21] == 2 && r[31] == 2 && !memcmp(r, f + 6, 6);
        }
        // Posted again: whatever else the network says takes a place too.
        if (done.tag < 3 && !done.status && !answered)
            EXPECT(port_submit(&p, 1, 0, buffer, (uint32_t)done.tag * 2048, 2048, done.tag));
    }
    EXPECT(sent && answered);
    // A machine with no unit in front lists what is not confined (§3.8).
    static char trust[512];
    EXPECT(text_of(ns, "/svc/devmgr/trust", trust, sizeof trust));
#if defined(__x86_64__)
    EXPECT(contains(trust, "net0 unconfined"));
#else
    EXPECT(!contains(trust, "unconfined"));
#endif
    port_close(&p); // with receives still posted
    vx_close(&service);
    verdict("port.net");

#if VX_DEBUG
    // A driver that falls silent is ended and started again (drivers §5), and
    // what was at its device comes back.
    open =
        !ns_connect(ns, "/svc/devmgr/dev/net/net0", &service) && !port_open(&p, vx_self(), service);
    EXPECT(open);
    if (!open)
        return;
    EXPECT(port_buffer(&p, 1, &buffer, &at) == 0 && port_submit(&p, 1, 0, buffer, 0, 2048, 1));
    uint64_t before = last_bound(ns, "net0");
    EXPECT(tell(ns, "/svc/devmgr/ctl", "hang net0") == 0);
    EXPECT(port_wait(&p, &done, 0) && done.status == PORT_ERROR_GONE);
    port_close(&p);
    vx_close(&service);
    // A new driver is bound, and answers.
    wait_bound(ns, "net0", before);
    while (ns_connect(ns, "/svc/devmgr/dev/net/net0", &service) ||
           port_open(&p, vx_self(), service))
        awaiting("net0");
    port_close(&p);
    vx_close(&service);
    verdict("port.hang");

    // Unplugged (§4.4): what was posted fails, the name goes and stays gone.
    open =
        !ns_connect(ns, "/svc/devmgr/dev/net/net0", &service) && !port_open(&p, vx_self(), service);
    EXPECT(open);
    if (!open)
        return;
    EXPECT(port_buffer(&p, 1, &buffer, &at) == 0);
    EXPECT(port_submit(&p, 1, 0, buffer, 0, 2048, 1));
    EXPECT(tell(ns, "/svc/devmgr/ctl", "unplug net0") == 0);
    EXPECT(port_wait(&p, &done, 0) && done.status);
    port_close(&p);
    vx_close(&service);
    // The name goes once devmgr has heard of its driver's end.
    for (;; awaiting("net0 to go")) {
        struct handle h = {};
        bool gone = ns_connect(ns, "/svc/devmgr/dev/net/net0", &h) != 0;
        vx_close(&h);
        if (gone)
            break;
    }
    static char text[4096];
    EXPECT(text_of(ns, "/svc/devmgr/events", text, sizeof text) && contains(text, "removed net0"));
    verdict("port.unplug");
#endif
}

static int up(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    struct found f = {.ns = ns};
    EXPECT(ns_list(ns, "/proc", see_process, &f) == 0 && f.self);
    char text[256];
    EXPECT(text_of(ns, "/proc/memory", text, sizeof text) && contains(text, "free "));
    verdict("launcher.boot");
    EXPECT(log_holds(ns, "text='launcher: "));
    verdict("log.readable");
    // QEMU's virtio disk, whichever of its two ids it has.
    static char devices[2048];
    EXPECT(text_of(ns, "/svc/devmgr/status", devices, sizeof devices) &&
           contains(devices, "ids=1af4:"));
    verdict("devmgr.listed");
    // The test disk's driver, started by devmgr, has read it.
    wait_log(ns, "virtio-blk.read pass");
    // Behind a unit the driver then provokes its faults: wait for the last.
    if (text_of(ns, "/svc/devmgr/status", devices, sizeof devices) &&
        contains(devices, "dma=confined"))
        wait_log(ns, "iommu.recovered ");
    verdict("devmgr.driver");
    check_disk(ns);
    check_net(ns);
    // Without `loads` a server's files are read, never run (§11.7).
    struct handle memory = {};
    uint64_t size;
    EXPECT(ns_memory(ns, "/boot/bin/testsvc", true, &memory, &size) == NODE_ERROR_DENIED);
    EXPECT(ns_memory(ns, "/boot/bin/testsvc", false, &memory, &size) == 0);
    vx_close(&memory);
    verdict("launcher.no-executable-without-loads");
    return failures ? 1 : 0;
}

// ---- the supervision scenario ----

static void check_silent(struct ns *ns)
{
    // The one that never answers holds its user, and nobody else. That its user
    // starts only after it was killed is the runner's to see in the log: a slow
    // machine may bring this program up after that. That no one else is held
    // while it is silent is test_super's, on its own clock.
    wait_status(ns, "bystander running");
    static char status[4096];
    EXPECT(text_of(ns, "/svc/launcher/status", status, sizeof status));
    EXPECT(!contains(status, "mute starting") || contains(status, "muteuser absent"));
    verdict("launcher.silent-holds-its-users");
}

static void check_namespace(struct ns *ns)
{
    struct ns_stat s;
    EXPECT(ns_stat(ns, "/boot/bin/testsvc", &s) == 0);
    EXPECT(ns_stat(ns, "/boot/lib", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/boot/manifests", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/boot/ctl", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/svc/bystander", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/svc/machine/ctl", &s) == NODE_ERROR_NOT_FOUND);
    // The badge has the echo's tree and no right over its grants.
    EXPECT(tell(ns, "/svc/echo/ctl", "revoke 1") == NODE_ERROR_DENIED);
    char text[64];
    EXPECT(text_of(ns, "/env/GREETING", text, sizeof text) && is(text, "hi"));
    verdict("launcher.namespace-confined");
}

static void check_restart(struct ns *ns)
{
    char first[64], second[64];
    EXPECT(text_of(ns, "/svc/echo/greeting", first, sizeof first) && contains(first, "hello "));
    EXPECT(tell(ns, "/svc/launcher/ctl", "kill echo") == 0);
    wait_status(ns, "restarts 1\n");
    // The next batch with no side effect succeeds, against the new instance.
    EXPECT(text_of(ns, "/svc/echo/greeting", second, sizeof second) && contains(second, "hello "));
    EXPECT(!is(first, second));
    verdict("launcher.restart");

    // Five restarts in 30 s, and the sixth end is the last.
    for (unsigned i = 2; i <= 6; i++) {
        char want[32];
        size_t n = vx_snprintf(want, sizeof want, "echo running restarts %u", i - 1);
        want[n] = '\0';
        wait_status(ns, want);
        EXPECT(tell(ns, "/svc/launcher/ctl", "kill echo") == 0);
        n = vx_snprintf(want, sizeof want, i < 6 ? "restarts %u" : "echo failed restarts 5", i);
        want[n] = '\0';
        if (i == 6)
            wait_status(ns, want);
    }
    // It stays down, and its client is told rather than left waiting.
    nap(500);
    EXPECT(has_status(ns, "echo failed restarts 5"));
    EXPECT(!text_of(ns, "/svc/echo/greeting", second, sizeof second));
    EXPECT(tell(ns, "/svc/launcher/ctl", "restart echo") == 0);
    wait_status(ns, "echo running");
    EXPECT(text_of(ns, "/svc/echo/greeting", second, sizeof second) && contains(second, "hello "));
    verdict("launcher.sixth-restart-fails");
}

static void check_crash(struct ns *ns)
{
    static char text[8192];
    wait_status(ns, "crasher exited");
    EXPECT(text_of(ns, "/svc/launcher/crash/1", text, sizeof text));
    EXPECT(contains(text, "crash=user") && contains(text, "program=testsvc"));
    EXPECT(contains(text, "exception=unmapped address=0x10 "));
    EXPECT(contains(text, "[registers]") && contains(text, "[backtrace]"));
    EXPECT(contains(text, "\n3 0x") && contains(text, " testsvc+0x"));
    EXPECT(contains(text, "[objects]") && contains(text, " r-x "));
    if (failures)
        vx_print("testsvc: %s", text);
    verdict("launcher.crash-record");
}

struct processes {
    struct ns *ns;
    bool echo;
};

static void see_echo(void *ctx, const char *name, enum node_kind kind)
{
    struct processes *p = ctx;
    if (kind != NODE_KIND_DIRECTORY)
        return;
    char path[64], text[256];
    size_t n = vx_snprintf(path, sizeof path, "/proc/%s/status", name);
    path[n] = '\0';
    if (!text_of(p->ns, path, text, sizeof text) || !contains(text, "echo "))
        return;
    EXPECT(contains(text, " running "));
    n = vx_snprintf(path, sizeof path, "/proc/%s/args", name);
    path[n] = '\0';
    p->echo = text_of(p->ns, path, text, sizeof text) && is(text, "testsvc echo\n");
}

static void check_proc(struct ns *ns)
{
    struct processes p = {.ns = ns};
    EXPECT(ns_list(ns, "/proc", see_echo, &p) == 0 && p.echo);
    char text[256];
    EXPECT(text_of(ns, "/proc/memory", text, sizeof text) && contains(text, "total "));
    struct ns_file *f;
    uint32_t got = 0;
    EXPECT(ns_open(ns, "/proc/cpu", &f) == 0);
    EXPECT(ns_read(f, 0, text, sizeof text - 1, 0, &got) == 0 && got > 5 &&
           !memcmp(text, "busy ", 5));
    ns_close(f);
    verdict("launcher.proc");
}

// /srv/echo hands out a connection of its own.
static void check_srv(struct ns *ns)
{
    struct ns_file *f;
    struct wire_client *client;
    uint32_t fid;
    EXPECT(ns_open(ns, "/srv/echo", &f) == 0);
    EXPECT(ns_file_session(f, &client, &fid) == 0);
    static struct node_builder b;
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    node_build(&b);
    node_build_export(&b, fid);
    const struct node_batch_reply *out = nullptr;
    EXPECT(node_build_call(&b, client, &reply, &out, 0) == 0 && !out->failure);
    struct handle service = out ? wire_take(&reply.handles, out->handle) : (struct handle){};
    wire_message_release(&reply);
    ns_close(f);
    EXPECT(service.value);
    EXPECT(ns_mount(ns, service, "", "/posted", NS_REPLACE, 0) == 0);
    char text[64];
    EXPECT(text_of(ns, "/posted/greeting", text, sizeof text) && contains(text, "hello "));
    verdict("launcher.srv");
}

static void check_after(struct ns *ns)
{
    // The hardware service that does not start: retried, failed, no reset.
    wait_status(ns, "hwfail failed restarts 5");
    EXPECT(has_status(ns, "bystander running"));
    verdict("launcher.hardware-start-failure");
    // The silent one is killed at its deadline, and then its user starts.
    wait_status(ns, "mute exited");
    wait_status(ns, "muteuser exited");
    verdict("launcher.silent-killed");
}

// ---- programs of the checker's own (§7.1 to §7.3, §5.2) ----

static void kid_note(const char *note)
{
    if (is(note, "interrupt"))
        vx_exits(7, "interrupted");
}

// Takes notes, then posts a tree of its own on /srv: what it posts says it is
// ready for them.
static int noted(void)
{
    struct ns *ns = ns_from_startup();
    struct handle endpoint = {}, badge = {};
    if (!ns || vx_notify(kid_note) != VX_OK || vx_endpoint_create(&endpoint) != VX_OK ||
        vx_badge_create(endpoint, 1, &badge) != VX_OK)
        return 2;
    server.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!server.tree)
        return 2;
    nodetree_add_text(nodetree_root(server.tree), "greeting", greeting, nullptr, nullptr);
    if (dispatch_init(&server.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&server.serve, &(struct nodeserve_config){.self = vx_self(),
                                                                  .endpoint = endpoint,
                                                                  .tree = server.tree,
                                                                  .dispatcher = &server.loop}) !=
            VX_OK ||
        nodeserve_grant(&server.serve, 1, "/", NODE_RIGHTS_READ) != VX_OK ||
        ns_post(ns, "/srv", "kid", badge, (struct handle){}, (struct handle){}) != 0)
        return 3;
    return dispatch_run(&server.loop) == VX_OK ? 0 : 4;
}

struct kid {
    struct ns *ns;
    struct handle domain, status, notes;
};

static enum vx_status enrol(void *ctx, struct handle domain)
{
    struct kid *k = ctx;
    return vx_proc_register(k->ns, "kid", domain, k->status, k->notes) ? VX_INVALID : VX_OK;
}

// Launches this program again with the part `what`, registered with the
// launcher, with /srv if the checker's.
static bool launch(struct ns *ns, struct vx_images *images, const char *what, struct kid *k)
{
    *k = (struct kid){.ns = ns};
    static struct ns_member member[16];
    uint32_t members = ns_members(ns, member, 16);
    struct vx_ns_grant srv = {};
    for (uint32_t i = 0; i < members && i < 16; i++) {
        if (is(member[i].path, "/srv"))
            srv = (struct vx_ns_grant){
                .handle = member[i].service, .path = "/srv", .subpath = member[i].subpath};
    }
    const char *args[] = {what};
    const struct vx_program program = {.image = "bin/testsvc",
                                       .name = "kid",
                                       .args = args,
                                       .arg_count = 1,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 5,
                                       .budget_pages = 512,
                                       .ns = &srv,
                                       .ns_count = srv.handle.value ? 1 : 0,
                                       .images = images,
                                       .started = enrol,
                                       .ctx = k,
                                       .status = &k->status,
                                       .notes = &k->notes};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &k->domain, &why);
    if (status != VX_OK)
        vx_print("testsvc: %s: %s answered %u", what, why, status);
    return status == VX_OK;
}

// How it ended.
static struct vx_exit end_of(struct kid *k)
{
    struct vx_exit end = {};
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(k->domain, 0, &s) == VX_OK);
    vx_exit_read(vx_self(), k->domain, k->status, &end);
    vx_close(&k->domain);
    vx_close(&k->status);
    vx_close(&k->notes);
    return end;
}

struct listed {
    struct ns *ns;
    const char *name; // the process's
    uint64_t pid;     // the highest of that name
    unsigned count;
};

static void see_listed(void *ctx, const char *name, enum node_kind kind)
{
    struct listed *l = ctx;
    if (kind != NODE_KIND_DIRECTORY)
        return;
    char path[64], text[256];
    size_t n = vx_snprintf(path, sizeof path, "/proc/%s/status", name);
    path[n] = '\0';
    size_t want = strlen(l->name);
    if (!text_of(l->ns, path, text, sizeof text) || memcmp(text, l->name, want) ||
        text[want] != ' ')
        return;
    uint64_t pid = 0;
    for (const char *c = name; *c; c++)
        pid = pid * 10 + (uint64_t)(*c - '0');
    l->pid = pid > l->pid ? pid : l->pid;
    l->count++;
}

static bool to_process(struct ns *ns, uint64_t pid, const char *file, const char *text)
{
    char path[64];
    size_t n = vx_snprintf(path, sizeof path, "/proc/%llu/%s", (unsigned long long)pid, file);
    path[n] = '\0';
    return !tell(ns, path, text);
}

static struct listed find(struct ns *ns, const char *name)
{
    struct listed l = {.ns = ns, .name = name};
    ns_list(ns, "/proc", see_listed, &l);
    return l;
}

// The one process of that name, once the last to have it has gone from /proc.
static struct listed find_one(struct ns *ns, const char *name)
{
    for (;; awaiting(name)) {
        struct listed l = find(ns, name);
        if (l.count == 1)
            return l;
    }
}

static _Atomic uint32_t noted_self;

static void own_note(const char *note)
{
    if (is(note, "interrupt"))
        atomic_fetch_add(&noted_self, 1);
}

static void wait_posted(struct ns *ns)
{
    struct ns_stat s;
    while (ns_stat(ns, "/srv/kid", &s))
        awaiting("/srv/kid");
}

// The connection /srv/kid hands out, mounted at /kid.
static bool reach_posted(struct ns *ns)
{
    struct ns_file *f;
    struct wire_client *client;
    uint32_t fid;
    if (ns_open(ns, "/srv/kid", &f))
        return false;
    static struct node_builder b;
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    struct handle service = {};
    const struct node_batch_reply *out = nullptr;
    if (!ns_file_session(f, &client, &fid)) {
        node_build(&b);
        node_build_export(&b, fid);
        if (!node_build_call(&b, client, &reply, &out, 0) && !out->failure)
            service = wire_take(&reply.handles, out->handle);
    }
    wire_message_release(&reply);
    ns_close(f);
    return service.value && !ns_mount(ns, service, "", "/kid", NS_REPLACE, 0);
}

static void check_children(struct ns *ns)
{
    static struct vx_images images;
    EXPECT(vx_images_from_ns(&images, vx_self(), ns, "/bin/testsvc") == 0);

    // A fault of a program of ours leaves a record, and the map has its
    // libraries.
    struct kid k;
    EXPECT(launch(ns, &images, "kid-fault", &k));
    struct vx_exit end = end_of(&k);
    EXPECT(end.cause == VX_CAUSE_KILLED || end.cause == VX_CAUSE_FAULT);
    static char text[8192];
    EXPECT(text_of(ns, "/svc/launcher/crash/2", text, sizeof text));
    EXPECT(contains(text, "program=kid") && contains(text, " liburt.so+0x"));
    EXPECT(contains(text, " testsvc+0x") && contains(text, " r-x "));
    if (failures)
        vx_print("testsvc: %s", text);
    verdict("launcher.child-crash-record");

    // One that handles no notes ends at the first, with the note as message;
    // `kill` ends one too.
    EXPECT(launch(ns, &images, "kid-deaf", &k));
    struct listed l = find_one(ns, "kid");
    EXPECT(to_process(ns, l.pid, "note", "go away"));
    end = end_of(&k);
    EXPECT(end.cause == VX_EXIT_NOTE && is(end.message, "go away"));
    EXPECT(launch(ns, &images, "kid-deaf", &k));
    l = find_one(ns, "kid");
    EXPECT(to_process(ns, l.pid, "ctl", "kill"));
    end = end_of(&k);
    EXPECT(end.cause == VX_CAUSE_KILLED);
    verdict("launcher.notes");

    // A program posts on /srv, and a note to the group reaches it, its parent
    // and the rest.
    EXPECT(vx_notify(own_note) == VX_OK);
    struct kid deaf;
    EXPECT(launch(ns, &images, "kid-noted", &k));
    wait_posted(ns);
    char greeted[64];
    EXPECT(reach_posted(ns) && text_of(ns, "/kid/greeting", greeted, sizeof greeted) &&
           contains(greeted, "hello "));
    // A taken name is refused while its server lives.
    struct handle mine = {}, badge = {};
    EXPECT(vx_endpoint_create(&mine) == VX_OK && vx_badge_create(mine, 1, &badge) == VX_OK);
    EXPECT(ns_post(ns, "/srv", "kid", badge, (struct handle){}, (struct handle){}) ==
           NODE_ERROR_EXISTS);
    // What the launcher would map for a registered program is checked: a
    // status page that could be taken away under it is refused.
    struct handle domain = {}, loose = {};
    EXPECT(vx_domain_create(VX_AUTH_LOG, 5, 64, &domain) == VX_OK);
    EXPECT(vx_mem_create(1, VX_MEM_RESIZABLE, 4, &loose) == VX_OK);
    EXPECT(vx_proc_register(ns, "loose", domain, loose, (struct handle){}) == NODE_ERROR_INVALID);
    vx_domain_kill(domain, 0);
    vx_close(&domain);
    vx_close(&loose);
    verdict("launcher.posted");

    EXPECT(launch(ns, &images, "kid-deaf", &deaf));
    struct listed self = find_one(ns, "check");
    EXPECT(to_process(ns, self.pid, "notepg", "interrupt"));
    end = end_of(&k);
    EXPECT(end.cause == VX_CAUSE_EXIT && end.code == 7);
    end = end_of(&deaf);
    EXPECT(end.cause == VX_EXIT_NOTE);
    while (!atomic_load(&noted_self))
        awaiting("its own note");
    EXPECT(atomic_load(&noted_self) == 1);
    verdict("launcher.process-group");

    // The dead server's name is free again, and the post is withdrawn by its
    // poster.
    EXPECT(vx_badge_create(mine, 2, &badge) == VX_OK);
    EXPECT(ns_post(ns, "/srv", "kid", badge, (struct handle){}, (struct handle){}) == 0);
    struct ns_stat s;
    EXPECT(ns_stat(ns, "/srv/kid", &s) == 0);
    EXPECT(ns_remove(ns, "/srv/kid") == 0 && ns_stat(ns, "/srv/kid", &s) == NODE_ERROR_NOT_FOUND);
    vx_close(&mine);
    verdict("launcher.post-ends-with-server");
    vx_images_close(&images);
}

static int checker(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    check_silent(ns);
    check_namespace(ns);
    check_restart(ns);
    check_crash(ns);
    check_proc(ns);
    check_srv(ns);
    check_children(ns);
    check_after(ns);
    ns_free(ns);
    return failures ? 1 : 0;
}

// gate stops answering when a service it needs does (M05-1 §4.2). Its status is
// read once it answers, then the service is asked to hang, and gate's status is
// read until it answers no longer. The call that finds out takes ns's 30 s.
static int gate_silent(const char *needed)
{
    struct ns *ns = ns_from_startup();
    static char text[256];
    if (!ns || !needed)
        return 2;
    size_t got = 0;
    while (ns_read_file(ns, "/svc/gate/status", text, sizeof text, &got))
        awaiting("gate's status");
    char path[64];
    size_t n = vx_snprintf(path, sizeof path, "/svc/%s/ctl", needed);
    path[n] = '\0';
    int32_t asked = tell(ns, path, "hang");
    if (asked) {
        vx_print("testsvc: ask %s to hang: %d", needed, asked);
        vx_print("vx-check: m5.gate.silent fail");
        return 1;
    }
    // One read that fails is the finding. It takes all of ns's deadlines, over a
    // minute of the run's three: a second one to be sure left the runner's limit
    // too little.
    while (!ns_read_file(ns, "/svc/gate/status", text, sizeof text, &got))
        awaiting("gate to stop answering");
    vx_print("vx-check: m5.gate.silent pass");
    nap(0); // the runner ends the run: gate says its line in its own time
    return 0;
}

int vx_main(void)
{
    const char *part = vx_arg(1);
    if (!part)
        return 2;
    if (is(part, "echo") || is(part, "hang") || is(part, "hang-asked"))
        return serve();
    if (is(part, "kid-fault")) {
        vx_free((void *)16); // faults inside liburt
        return 0;
    }
    if (is(part, "kid-deaf"))
        nap(0);
    if (is(part, "kid-noted"))
        return noted();
    if (is(part, "gate-silent"))
        return gate_silent(vx_arg(2));
    // Keeps the launch going: the runner ends it once the watchdog has refused.
    if (is(part, "linger"))
        nap(0);
    // Says that it started, which the runner looks for after what it waited on.
    if (is(part, "held")) {
        vx_print("testsvc: muteuser starts");
        return 0;
    }
    if (is(part, "mute") || is(part, "idle"))
        nap(0);
    if (is(part, "crash")) {
        fall((volatile uint32_t *)16, 3);
        return 0;
    }
    if (is(part, "nostart"))
        vx_exits(1, "no hardware to drive");
    if (is(part, "up"))
        return up();
    // The system's own boot, with the disks (M07-1): then waits, as the run
    // ends with what it said.
    if (is(part, "nvme")) {
        struct ns *ns = ns_from_startup();
        if (!ns)
            return 2;
        check_nvme(ns);
        nap(0);
    }
    if (is(part, "check"))
        return checker();
    return 2;
}
