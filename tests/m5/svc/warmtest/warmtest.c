// SPDX-License-Identifier: BSD-2-Clause
// The warm boot tests (M5; platform §4.2, §4.4). The first boot tries what the
// machine must refuse, then warm boots into the kernel and boot image under
// /warm. The second says what came across, and then does what its argument
// says: "confirm" the boot, let the "deadline" pass, or nothing (its command
// line made the kernel "panic"). The node files are looked at in the "confirm"
// run, where this holds them; in the others factotum and gate do.
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
#define TRUST "key=11 role=admin name=before-the-warm-boot\n"

static struct ns *ns;
static uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("warmtest: line %d failed", __LINE__);                                        \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static void verdict(const char *name)
{
    static uint32_t before;
    vx_print("vx-check: m5.warm.%s %s", name, failures == before ? "pass" : "fail");
    before = failures;
}

static uint64_t now(void)
{
    const volatile struct vx_support *s = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = s->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    ticks = __builtin_ia32_rdtsc();
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

static void nap(uint64_t ms)
{
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        vx_signal_wait(never, 1, now() + ms * MS, 0, &bits);
    vx_close(&never);
}

// For what ends this program from outside, or for the runner's limit.
static void stay(void)
{
    for (;;)
        nap(60000);
}

static const char *status(void)
{
    static char text[256];
    size_t got = 0;
    if (ns_read_file(ns, "/svc/machine/status", text, sizeof text - 1, &got))
        got = 0;
    text[got] = '\0';
    return text;
}

static bool has(const char *text, const char *line)
{
    size_t n = strlen(line);
    for (const char *at = text; *at; at++) {
        if (!strncmp(at, line, n))
            return true;
    }
    return false;
}

static int32_t machine(const char *line)
{
    return ns_write_file(ns, "/svc/machine/ctl", line, strlen(line));
}

// A whole file of the boot image, in memory of its own.
static uint8_t *load(const char *path, size_t *size)
{
    struct ns_stat s;
    if (ns_stat(ns, path, &s))
        return nullptr;
    uint8_t *bytes = vx_alloc(s.size + 1);
    if (!bytes || ns_read_file(ns, path, bytes, s.size + 1, size))
        return nullptr;
    return bytes;
}

static int32_t put(const char *name, const void *data, size_t size)
{
    char path[64];
    size_t n = vx_snprintf(path, sizeof path, "/svc/machine/warm/%s", name);
    path[n < sizeof path ? n : sizeof path - 1] = '\0';
    return ns_write_file(ns, path, data, size);
}

// The stamp in the kernel's BootInfo note (<handoff/warm.h>), or null.
static uint8_t *stamp_of(uint8_t *kernel, size_t size)
{
    static const uint8_t note[24] = {9, 0, 0,   0,   8,   0,   0,   0,   3,   0,
                                     0, 0, 'V', 'e', 'c', 't', 'r', 'a', 'O', 'S'};
    for (size_t at = 0; at + sizeof note + 8 <= size; at += 4) {
        if (!memcmp(kernel + at, note, sizeof note))
            return kernel + at + sizeof note;
    }
    return nullptr;
}

static int first(const char *what)
{
    size_t kernel_size = 0, image_size = 0;
    uint8_t *kernel = load("/warm/kernel", &kernel_size);
    uint8_t *image = load("/warm/bootfs", &image_size);
    EXPECT(kernel && image);
    if (!kernel || !image)
        return 1;
    EXPECT(has(status(), "warm 0\n") && has(status(), "deadline 0\n"));

    // Nothing loaded, then things that are not a kernel or a boot image.
    EXPECT(machine("warmboot") == NODE_ERROR_INVALID);
    static const char junk[] = "not a kernel, and not a boot image either";
    EXPECT(put("kernel", junk, sizeof junk) == 0 && put("bootfs", image, image_size) == 0);
    EXPECT(machine("warmboot") == NODE_ERROR_INVALID);
    EXPECT(put("kernel", kernel, kernel_size) == 0 && put("bootfs", junk, sizeof junk) == 0);
    EXPECT(machine("warmboot") == NODE_ERROR_INVALID);
    verdict("garbage-refused");

    // A kernel built for another BootInfo.
    uint8_t *stamp = stamp_of(kernel, kernel_size);
    EXPECT(stamp);
    if (stamp) {
        stamp[0] ^= 1;
        EXPECT(put("kernel", kernel, kernel_size) == 0 && put("bootfs", image, image_size) == 0);
        EXPECT(machine("warmboot") == NODE_ERROR_UNSUPPORTED);
        stamp[0] ^= 1;
    }
    verdict("stamp-refused");

    // Refusals cost nothing: nobody was stopped.
    EXPECT(has(status(), "warm 0\n"));
    EXPECT(machine("confirm") == 0 && machine("deadline 5") == NODE_ERROR_DENIED);
    if (!strncmp(what, "confirm", 8))
        EXPECT(ns_write_file(ns, "/node/trust", TRUST, sizeof TRUST - 1) == 0);
    EXPECT(put("kernel", kernel, kernel_size) == 0);
    if (!strncmp(what, "panic", 6)) {
        static const char line[] = "test.panic=once\n";
        EXPECT(put("cmdline", line, sizeof line - 1) == 0);
    }
    if (!strncmp(what, "commit-panic", 13)) {
        static const char line[] = "test.panic=driven\n";
        EXPECT(put("cmdline", line, sizeof line - 1) == 0);
    }
    verdict("loaded");
    if (failures)
        return 1;
    EXPECT(machine("warmboot") == 0);
    verdict("accepted");
    stay(); // stopped with everything else
    return 1;
}

static int second(const char *what)
{
    char text[128];
    size_t got = 0;
    EXPECT(has(status(), "warm 1\n") && has(status(), "confirmed 0\n"));
    EXPECT(!has(status(), "deadline 0\n"));
    // The boot image is the one given, which has this and no kernel.
    struct ns_stat s;
    EXPECT(ns_stat(ns, "/warm/second", &s) == 0);
    EXPECT(ns_stat(ns, "/warm/kernel", &s) == NODE_ERROR_NOT_FOUND);
    verdict("new-image");
    // The node files came across, the trust list as last written.
    if (!strncmp(what, "confirm", 8)) {
        EXPECT(!ns_read_file(ns, "/node/key", text, sizeof text, &got) && got == 32);
        EXPECT(!ns_read_file(ns, "/node/trust", text, sizeof text, &got));
        EXPECT(got == sizeof TRUST - 1 && !memcmp(text, TRUST, got));
        verdict("node-files");
        // QEMU's machines have no watchdog, and status says so (platform §4.2).
        static char boot_facts[256];
        size_t length = 0;
        EXPECT(!ns_read_file(ns, "/svc/launcher/boot", boot_facts, sizeof boot_facts - 1, &length));
        EXPECT(has(boot_facts, "watchdog=none\n"));
        verdict("no-watchdog");
    }
    // The devices were left so that drivers can take them again.
    int32_t disk = NODE_ERROR_NOT_FOUND, net = NODE_ERROR_NOT_FOUND;
    for (unsigned turns = 1; disk || net; turns++, nap(20)) {
        if (turns % 500 == 0)
            vx_print("warmtest: still waiting for the disk's driver and the card's");
        // The second disk: the first is the firmware's, which no driver takes.
        disk = ns_stat(ns, "/svc/devmgr/dev/block/block1", &s);
        net = ns_stat(ns, "/svc/devmgr/dev/net/net0", &s);
    }
    EXPECT(!disk && !net);
    verdict("drivers");
    // `use devmgr` without `grant devmgr ctl` commands no driver.
    static const char *const lines[] = {"restart net0", "kill net0", "unplug net0", "hang net0"};
    for (unsigned i = 0; i < 4; i++)
        EXPECT(ns_write_file(ns, "/svc/devmgr/ctl", lines[i], strlen(lines[i])) ==
               NODE_ERROR_DENIED);
    EXPECT(!ns_stat(ns, "/svc/devmgr/dev/net/net0", &s));
    verdict("devmgr-refused");

    if (!strncmp(what, "confirm", 8)) {
        EXPECT(machine("deadline 500") == NODE_ERROR_DENIED); // sooner only
        EXPECT(machine("confirm") == 0);
        EXPECT(has(status(), "confirmed 1\n") && has(status(), "deadline 0\n"));
        verdict("confirmed");
        return failures ? 1 : 0;
    }
    if (!strncmp(what, "commit-panic", 13)) {
        EXPECT(machine("confirm") == 0);
        verdict("committed");
        vx_print("test: panic.now"); // the command line makes the kernel panic here
        stay();
    }
    if (!strncmp(what, "deadline", 9)) {
        EXPECT(machine("deadline 3") == 0);
        verdict("deadline-set");
        stay();
    }
    vx_print("vx-check: m5.warm.reset fail"); // it was to be reset
    return 1;
}

int vx_main(void)
{
    const char *what = vx_arg(1) ? vx_arg(1) : "";
    ns = ns_from_startup();
    if (!ns)
        return 2;
    return has(status(), "warm 0\n") ? first(what) : second(what);
}
