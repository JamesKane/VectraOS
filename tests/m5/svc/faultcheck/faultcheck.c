// SPDX-License-Identifier: BSD-2-Clause
// The node's side of the fault scenarios (remote-loop §8; tools/vx/gatetest.c).
// The argument says which fault. "hang" and "refuse" wait for the host, which
// says when by trusting a key named "go", and then tell devmgr to make the
// network card's driver fall silent, or answer no quiesce. "panic" makes the
// kernel panic, with its command line's test.panic=driven, once gate listens.
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

static struct ns *ns;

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

// How many times `want` is in a file; 0 if it cannot be read.
static unsigned count(const char *path, const char *want)
{
    static char text[4096];
    size_t got = 0, k = strlen(want);
    unsigned found = 0;
    if (ns_read_file(ns, path, text, sizeof text, &got))
        return 0;
    for (size_t i = 0; i + k <= got; i++)
        found += !memcmp(text + i, want, k);
    return found;
}

// Follows the log until a line holds `want`.
static bool wait_log(const char *want)
{
    struct ns_file *f;
    while (ns_open(ns, "/svc/log/log", &f))
        nap(100);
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
        size_t stay = have < k ? have : k;
        memmove(text, text + have - stay, stay);
        have = stay;
    }
    ns_close(f);
    return false;
}

static bool card(const char *line)
{
    return !ns_write_file(ns, "/svc/devmgr/ctl", line, strlen(line));
}

// The host ends the run: nothing here does.
[[noreturn]] static void stay(void)
{
    for (;;)
        nap(1000);
}

int vx_main(void)
{
    const char *what = vx_arg(1) ? vx_arg(1) : "";
    ns = ns_from_startup();
    if (!ns)
        return 2;
    if (!strncmp(what, "panic", 6)) {
        if (wait_log("gate: listening")) {
            // The kernel takes these words, written just so (kernel/core/main.c).
            vx_print("faultcheck: the kernel is to panic");
            (void)vx_log_write(1, "test: panic.now", 15);
        }
        stay();
    }
    if (!wait_log("gate: trust: set go"))
        return 1;
    if (!strncmp(what, "hang", 5)) {
        unsigned bound = count("/svc/devmgr/events", "bound net0");
        if (!card("hang net0"))
            return 1;
        vx_print("faultcheck: the card's driver is hung");
        while (count("/svc/devmgr/events", "bound net0") <= bound)
            nap(100);
        vx_print("faultcheck: the card is back");
    } else {
        if (!card("refuse net0"))
            return 1;
        vx_print("faultcheck: the card will refuse");
    }
    stay();
}
