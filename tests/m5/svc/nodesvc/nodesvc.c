// SPDX-License-Identifier: BSD-2-Clause
// The services of tests/m5/scenarios/node: a per-client server that says what
// words its caller was granted, a client granted some, one granted none, and
// the holders of the node files (M05-1 §3.4, S8, S9). The files are the ones
// tools/vx puts in that scenario's image.
#include <node/client.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)

static uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("nodesvc: line %d failed", __LINE__);                                         \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static void verdict(const char *name)
{
    static uint32_t before;
    vx_print("vx-check: m5.%s %s", name, failures == before ? "pass" : "fail");
    before = failures;
}

// ---- the per-client server ----

static struct {
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
} server;

// The words of whoever reads, each in brackets, or "none".
static void words(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    const struct nodetree_session *who = nodetree_caller(server.tree);
    size_t at = 0;
    const char *word;
    bool any = false;
    while ((word = nodeserve_word(&server.serve, who, &at))) {
        nodetree_printf(out, "[%s]", word);
        any = true;
    }
    if (!any)
        nodetree_printf(out, "none");
    nodetree_printf(out, " server=%u",
                    (unsigned)nodeserve_has_word(&server.serve, who, "role=server"));
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The grants are the launcher's alone.
    if (nodetree_session_grant(nodetree_caller(server.tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&server.serve, text, n);
}

static int clerk(void)
{
    server.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!server.tree)
        return 2;
    struct treenode *root = nodetree_root(server.tree);
    nodetree_add_text(root, "words", words, nullptr, nullptr);
    nodetree_add_text(root, "ctl", nullptr, control, nullptr);
    if (dispatch_init(&server.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&server.serve,
                        &(struct nodeserve_config){.self = vx_self(),
                                                   .endpoint = vx_startup_handle(VX_START_EXPORT),
                                                   .tree = server.tree,
                                                   .dispatcher = &server.loop}) != VX_OK)
        return 3;
    for (unsigned i = 2; vx_arg(i); i++) {
        if (nodeserve_command(&server.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("nodesvc: refused '%s'", vx_arg(i));
    }
    return dispatch_run(&server.loop) == VX_OK ? 0 : 4;
}

// ---- the clients ----

static void nap(uint64_t ms)
{
    struct handle never = {};
    uint64_t bits;
    const volatile struct vx_support *s = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = s->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    ticks = __builtin_ia32_rdtsc();
#endif
    uint64_t now = ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
    if (vx_signal_create(&never) == VX_OK)
        vx_signal_wait(never, 1, now + ms * MS, 0, &bits);
    vx_close(&never);
}

// The bytes of a file, NUL after them; -1 if it cannot be read.
static int64_t bytes_of(struct ns *ns, const char *path, char *out, size_t size)
{
    size_t got = 0;
    int32_t result = ns_read_file(ns, path, out, size - 1, &got);
    out[result ? 0 : got] = '\0';
    return result ? -1 : (int64_t)got;
}

static bool reads(struct ns *ns, const char *path, const char *want)
{
    static char text[512];
    int64_t n = bytes_of(ns, path, text, sizeof text);
    bool ok = n == (int64_t)strlen(want) && !memcmp(text, want, strlen(want));
    if (!ok)
        vx_print("nodesvc: %s holds %lld bytes: '%s'", path, (long long)n, text);
    return ok;
}

// What is bound to happen is waited for, however slow the machine: the runner's
// own limit is the only watchdog. A turn of such a wait, which says now and then
// what is still awaited, so that a run the runner ends shows it.
static void awaiting(const char *what, unsigned *turns)
{
    if (++*turns % 500 == 0)
        vx_print("nodesvc: still waiting for '%s'", what);
    nap(20);
}

// Whether the launcher's status comes to hold a line beginning so.
static bool wait_status(struct ns *ns, const char *want)
{
    static char text[4096];
    for (unsigned turns = 0;; awaiting(want, &turns)) {
        if (bytes_of(ns, "/svc/launcher/status", text, sizeof text) < 0)
            continue;
        size_t n = strlen(want);
        for (const char *at = text; *at; at++) {
            if (!strncmp(at, want, n))
                return true;
        }
    }
}

#define KEY "the newer of the two key copies!"
#define TRUST "key=00 role=admin name=host\n"
#define GRANTED "[proto=noise-ik][role=server][two words][it's #1] server=1"

// Has node-key, and is granted words of the clerk's.
static int keyed(struct ns *ns)
{
    struct ns_stat s;
    EXPECT(reads(ns, "/node/key", KEY));
    EXPECT(ns_stat(ns, "/node/trust", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/node/net", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_write_file(ns, "/node/key", "x", 1) == NODE_ERROR_DENIED);
    EXPECT(reads(ns, "/node/key", KEY));
    verdict("node.key");
    // From the ctl line: the clerk was running when this began.
    EXPECT(reads(ns, "/svc/clerk/words", GRANTED));
    verdict("grant.words");
    // From the start arguments: a new clerk, once the other client is done.
    EXPECT(wait_status(ns, "bare exited"));
    EXPECT(ns_write_file(ns, "/svc/launcher/ctl", "kill clerk", 10) == 0);
    EXPECT(wait_status(ns, "clerk running restarts 1"));
    EXPECT(reads(ns, "/svc/clerk/words", GRANTED));
    verdict("grant.words-after-restart");
    return failures ? 1 : 0;
}

// Uses the clerk with no grant, and has no resource.
static int bare(struct ns *ns)
{
    struct ns_stat s;
    EXPECT(reads(ns, "/svc/clerk/words", "none server=0"));
    verdict("grant.none");
    EXPECT(ns_stat(ns, "/node", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/node/key", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_stat(ns, "/svc/clerk/ctl", &s) == 0);
    EXPECT(ns_write_file(ns, "/svc/clerk/ctl", "revoke 1", 8) == NODE_ERROR_DENIED);
    verdict("node.not-given");
    return failures ? 1 : 0;
}

// Has node-trust and node-net: both at /node, and not the key.
static int keeper(struct ns *ns)
{
    struct ns_stat s;
    EXPECT(reads(ns, "/node/trust", TRUST));
    EXPECT(reads(ns, "/node/net", "")); // no pair in the image
    EXPECT(ns_stat(ns, "/node/key", &s) == NODE_ERROR_NOT_FOUND);
    EXPECT(ns_write_file(ns, "/node/net", "x", 1) == NODE_ERROR_DENIED);
    verdict("node.trust-and-net");
    // A write is the whole body, shorter or longer.
    EXPECT(ns_write_file(ns, "/node/trust", "short\n", 6) == 0);
    EXPECT(reads(ns, "/node/trust", "short\n"));
    static const char longer[] = "a line that is rather longer than the first list was\n";
    EXPECT(ns_write_file(ns, "/node/trust", longer, sizeof longer - 1) == 0);
    EXPECT(reads(ns, "/node/trust", longer));
    static char big[16384];
    memset(big, 'x', sizeof big);
    EXPECT(ns_write_file(ns, "/node/trust", big, sizeof big) != 0);
    EXPECT(reads(ns, "/node/trust", longer));
    verdict("node.trust-written");
    return failures ? 1 : 0;
}

int vx_main(void)
{
    const char *part = vx_arg(1) ? vx_arg(1) : "";
    if (!strncmp(part, "clerk", 6))
        return clerk();
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    if (!strncmp(part, "keyed", 6))
        return keyed(ns);
    if (!strncmp(part, "bare", 5))
        return bare(ns);
    if (!strncmp(part, "keeper", 7))
        return keeper(ns);
    return 2;
}
