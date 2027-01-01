// SPDX-License-Identifier: BSD-2-Clause
// The node's side of the gate boot scenario (M05-1 §7): a program that uses
// factotum with no grant gets nothing; factotum and gate are each killed and
// serve again (§4.2), and then the host is told to begin; and it waits, for as long as the host
// is at work, which the host ends by trusting a key named "done".
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

static bool no_grant(struct ns *ns)
{
    static const char start[] = "start noise-ik server vectra gate 1";
    struct ns_file *f;
    uint32_t n = 0;
    if (ns_open(ns, "/svc/factotum/auth", &f))
        return false;
    int32_t e = ns_write(f, 0, start, sizeof start - 1, 0, &n);
    ns_close(f);
    if (e != NODE_ERROR_DENIED)
        vx_print("gatecheck: factotum answered %d", e);
    return e == NODE_ERROR_DENIED;
}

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

// What is bound to happen is waited for, however slow the machine: the runner's
// own limit is the only watchdog. A turn of such a wait, which says now and then
// what is still awaited, so that a run the runner ends shows it.
static void awaiting(const char *what, unsigned *turns)
{
    if (++*turns % 500 == 0)
        vx_print("gatecheck: still waiting for '%s'", what);
    nap(20);
}

// Whether a file comes to hold `want`.
static bool wait_text(struct ns *ns, const char *path, const char *want)
{
    static char text[4096];
    size_t k = strlen(want);
    for (unsigned turns = 0;; awaiting(want, &turns)) {
        size_t got = 0;
        if (ns_read_file(ns, path, text, sizeof text, &got))
            continue;
        for (size_t i = 0; i + k <= got; i++) {
            if (!memcmp(text + i, want, k))
                return true;
        }
    }
}

static bool restarts(struct ns *ns)
{
    return wait_text(ns, "/svc/gate/status", "listening=yes") &&
           !ns_write_file(ns, "/svc/launcher/ctl", "kill factotum", 13) &&
           wait_text(ns, "/svc/launcher/status", "factotum running restarts 1") &&
           !ns_write_file(ns, "/svc/launcher/ctl", "kill gate", 9) &&
           wait_text(ns, "/svc/launcher/status", "gate running restarts 1") &&
           wait_text(ns, "/svc/gate/status", "listening=yes");
}

// Follows the log until a line holds `want`.
static bool wait_log(struct ns *ns, const char *want)
{
    struct ns_file *f;
    if (ns_open(ns, "/svc/log/log", &f))
        return false;
    static char text[8192];
    size_t have = 0, k = strlen(want);
    for (;;) {
        uint32_t got = 0;
        if (ns_read(f, 0, text + have, (uint32_t)(sizeof text - have), NODE_IO_FLAGS_WAIT, &got) ||
            !got)
            break;
        have += got;
        for (size_t i = 0; i + k <= have; i++) {
            if (!memcmp(text + i, want, k)) {
                ns_close(f);
                return true;
            }
        }
        // What may be the start of a match stays.
        size_t stay = have < k ? have : k;
        memmove(text, text + have - stay, stay);
        have = stay;
    }
    ns_close(f);
    return false;
}

int vx_main(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    bool refused = no_grant(ns);
    vx_print("vx-check: m5.gate.no-grant %s", refused ? "pass" : "fail");
    // Nor without the word `admin` may it have gate import anything.
    static const char command[] = "import tcp!10.0.2.2!1 host";
    bool no_import =
        ns_write_file(ns, "/svc/gate/ctl", command, sizeof command - 1) == NODE_ERROR_DENIED &&
        ns_write_file(ns, "/svc/gate/ctl", "unimport host", 13) == NODE_ERROR_DENIED;
    vx_print("vx-check: m5.gate.no-import %s", no_import ? "pass" : "fail");
    bool again = restarts(ns);
    vx_print("vx-check: m5.gate.restarts %s", again ? "pass" : "fail");
    vx_print("gatecheck: the host may begin");
    bool done = wait_log(ns, "gate: trust: set done");
    vx_print("vx-check: m5.gate.host-done %s", done ? "pass" : "fail");
    return refused && no_import && again && done ? 0 : 1;
}
