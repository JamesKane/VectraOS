// SPDX-License-Identifier: BSD-2-Clause
// `import` end to end (services §3.3): the host serves a directory, this node
// imports it, reads it, sees the peer drop and come back, and lets it go. vx
// writes the host's address to /etc/import (tools/vx/importtest.c, which also
// makes the directory this expects).
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define CTL "/svc/gate/ctl"

static char host[64]; // "tcp!ADDRESS!PORT"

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
        vx_signal_wait(never, 1, now + ms * 1000000, 0, &bits);
    vx_close(&never);
}

static bool holds(const char *text, size_t n, const char *want)
{
    size_t k = strlen(want);
    for (size_t i = 0; i + k <= n; i++) {
        if (!memcmp(text + i, want, k))
            return true;
    }
    return false;
}

// What is bound to happen is waited for, however slow the machine: the runner's
// own limit is the only watchdog. A turn of such a wait, which says now and then
// what is still awaited, so that a run the runner ends shows it.
static void awaiting(const char *what, unsigned *turns)
{
    if (++*turns % 500 == 0)
        vx_print("importcheck: still waiting for '%s'", what);
    nap(20);
}

// Whether a file comes to hold `want`.
static bool wait_text(struct ns *ns, const char *path, const char *want)
{
    static char text[4096];
    for (unsigned turns = 0;; awaiting(want, &turns)) {
        size_t got = 0;
        if (!ns_read_file(ns, path, text, sizeof text, &got) && holds(text, got, want))
            return true;
    }
}

// Follows the log until a line holds `want`.
static bool wait_log(struct ns *ns, const char *want)
{
    struct ns_file *f;
    if (ns_open(ns, "/svc/log/log", &f))
        return false;
    static char text[8192];
    size_t have = 0, k = strlen(want);
    bool found = false;
    while (!found) {
        uint32_t got = 0;
        if (ns_read(f, 0, text + have, (uint32_t)(sizeof text - have), NODE_IO_FLAGS_WAIT, &got) ||
            !got)
            break;
        have += got;
        found = holds(text, have, want);
        // What may be the start of a match stays.
        size_t stay = have < k ? have : k;
        memmove(text, text + have - stay, stay);
        have = stay;
    }
    ns_close(f);
    return found;
}

// `ctl import [address] name`, and what came of it.
static int32_t import(struct ns *ns, const char *address, const char *name)
{
    char command[128];
    size_t n = vx_snprintf(command, sizeof command, "import %s %s", address, name);
    return ns_write_file(ns, CTL, command, n);
}

static bool expect(const char *what, int32_t got, int32_t want)
{
    if (got != want)
        vx_print("importcheck: %s: %d, not %d", what, got, want);
    return got == want;
}

static bool is_text(struct ns *ns, const char *path, const char *want)
{
    char text[64];
    size_t got = 0;
    int32_t e = ns_read_file(ns, path, text, sizeof text, &got);
    if (!e && got == strlen(want) && !memcmp(text, want, got))
        return true;
    vx_print("importcheck: %s: error %d, %u bytes", path, e, (uint32_t)got);
    return false;
}

// Nothing is imported that the trust list does not answer for, and a name whose
// import failed is free again.
static bool refused(struct ns *ns)
{
    bool ok = expect("no entry", import(ns, host, "stranger"), NODE_ERROR_DENIED);
    ok &= expect("wrong key", import(ns, host, "wrong"), NODE_ERROR_DENIED);
    ok &= expect("wrong key again", import(ns, host, "wrong"), NODE_ERROR_DENIED);
    ok &= expect("nobody there", import(ns, "tcp!10.0.2.2!1", "host"), NODE_ERROR_IO);
    ok &= expect("not a number", import(ns, "tcp!example!1", "host"), NODE_ERROR_INVALID);
    struct ns_stat st;
    ok &= expect("nothing left", ns_stat(ns, "/n/host", &st), NODE_ERROR_NOT_FOUND);
    return ok;
}

struct count {
    unsigned names;
    bool link;
};

static void count_name(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    struct count *c = ctx;
    c->names++;
    c->link |= !strcmp(name, "outside");
}

static bool reads(struct ns *ns)
{
    bool ok = expect("import", import(ns, host, "host"), 0);
    ok &= expect("import twice", import(ns, host, "host"), NODE_ERROR_EXISTS);
    ok &= wait_text(ns, "/svc/gate/status", "ready");
    ok &= is_text(ns, "/n/host/hello", "hello from the host\n");
    ok &= is_text(ns, "/n/host/sub/deep", "deeper\n");
    // Larger than a message, and than a record.
    static uint8_t big[100001];
    size_t got = 0;
    ok &= expect("big", ns_read_file(ns, "/n/host/big", big, sizeof big, &got), 0);
    bool same = got == 100000;
    for (size_t i = 0; same && i < got; i++)
        same = big[i] == (uint8_t)(i * 31 + (i >> 8));
    ok &= expect("big's bytes", same, 1);
    // The host's link is not served.
    struct count c = {};
    ok &= expect("list", ns_list(ns, "/n/host", count_name, &c), 0);
    ok &= expect("names", (int32_t)c.names, 4);
    ok &= expect("the link", c.link, 0);
    // Read-only.
    ok &= ns_write_file(ns, "/n/host/hello", "x", 1) != 0;
    ok &= ns_remove(ns, "/n/host/hello") != 0;
    ok &= is_text(ns, "/n/host/hello", "hello from the host\n");
    return ok;
}

// The host closes the connection when `boom` is read.
static bool drops(struct ns *ns)
{
    struct ns_file *f;
    if (ns_open(ns, "/n/host/hello", &f))
        return false;
    char text[64];
    size_t got = 0;
    bool ok = expect("the held read", ns_read_file(ns, "/n/host/boom", text, sizeof text, &got),
                     NODE_ERROR_DISCONNECTED);
    ok &= expect("while lost", ns_read_file(ns, "/n/host/sub/deep", text, sizeof text, &got),
                 NODE_ERROR_DISCONNECTED);
    // The host answers no new connection until it has this line from the runner:
    // however slow we are, what is above was read while the peer was lost.
    vx_print("importcheck: the peer was seen lost");
    // Dialled again, by itself.
    ok &= wait_text(ns, "/svc/gate/status", "ready");
    ok &= is_text(ns, "/n/host/hello", "hello from the host\n");
    // What was open stays lost.
    uint32_t n = 0;
    ok &= expect("the old file", ns_read(f, 0, text, sizeof text, 0, &n), NODE_ERROR_DISCONNECTED);
    ns_close(f);
    return ok;
}

static bool lets_go(struct ns *ns)
{
    bool ok = expect("unimport", ns_write_file(ns, CTL, "unimport host\n", 14), 0);
    struct ns_stat st;
    int32_t e = 0;
    // Torn down by gate's loop, just after the reply.
    for (unsigned turns = 0; (e = ns_stat(ns, "/n/host", &st)) != NODE_ERROR_NOT_FOUND;)
        awaiting("/n/host to go", &turns);
    ok &= expect("gone", e, NODE_ERROR_NOT_FOUND);
    ok &=
        expect("unimport twice", ns_write_file(ns, CTL, "unimport host", 13), NODE_ERROR_NOT_FOUND);
    // The name is free.
    ok &= expect("again", import(ns, host, "host"), 0);
    ok &= is_text(ns, "/n/host/hello", "hello from the host\n");
    return ok;
}

int vx_main(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    size_t got = 0;
    if (ns_read_file(ns, "/etc/import", host, sizeof host - 1, &got))
        return 2;
    // net has its address when it says so.
    bool up = wait_log(ns, "net: address ") && wait_text(ns, "/svc/gate/status", "key=yes");
    bool a = up && refused(ns);
    vx_print("vx-check: m5.import.refused %s", a ? "pass" : "fail");
    bool b = up && reads(ns);
    vx_print("vx-check: m5.import.reads %s", b ? "pass" : "fail");
    bool c = b && drops(ns);
    vx_print("vx-check: m5.import.redials %s", c ? "pass" : "fail");
    bool d = b && lets_go(ns);
    vx_print("vx-check: m5.import.unimport %s", d ? "pass" : "fail");
    return a && b && c && d ? 0 : 1;
}
