// SPDX-License-Identifier: BSD-2-Clause
// The dynamic program of the loader's tests (M03 exit criteria). What it does is
// chosen by its name: "dl-main <mode>".
#include <base/base.h>
#include <mid/mid.h>
#include <plugapi/plug.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/dl.h>
#include <urt/lock.h>
#include <urt/runtime.h>

// What the driver grants the sharing mode.
#define REPORT ((enum vx_startup_type)100)
#define READY ((enum vx_startup_type)101)
#define GO ((enum vx_startup_type)102)

static int failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("dl-main: line %d failed: %s", __LINE__, #cond);                              \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static _Thread_local uint64_t own = 5;
static int said;

static void say(const char *text)
{
    said += text[0] == 'p';
}

static const struct plug_host host = {say, 3};

[[gnu::constructor]] static void up(void)
{
    base_mark(own == 5 ? 'p' : '?');
}

static _Atomic uint32_t opened; // the plugin is there
static plug_run_fn *run;

// Started before the dlopen, or after it: either way its TLS is its own.
static int worker(void *arg)
{
    bool early = arg != nullptr;
    int bad = base_local != 42 || own != 5 || base_count() != 1;
    own = 1;
    while (early && !atomic_load(&opened))
        vx_addr_wait(&opened, 0, 0, 0, 0);
    bad |= run(&host) || run(&host) != 1; // the second call finds it changed
    base_local = 1;
    bad |= base_local != 1 || own != 1 || base_count() != 2;
    return bad;
}

static bool has(const char *s, char c)
{
    while (*s && *s != c)
        s++;
    return *s != 0;
}

static void plugins(void)
{
    struct vx_thread early, late;
    EXPECT(vx_thread_spawn(&early, worker, &early, nullptr) == VX_OK);

    void *plug = vx_dlopen("libplug.so");
    EXPECT(plug);
    if (!plug) {
        vx_print("dl-main: %s", vx_dlerror());
        return;
    }
    EXPECT(vx_dlopen("/lib/libplug.so") == plug); // the same one
    run = (plug_run_fn *)vx_dlsym(plug, "plug_run");
    int (*was_opened)(void) = (int (*)(void))vx_dlsym(plug, "plug_opened");
    EXPECT(run && was_opened && was_opened() == 1);
    atomic_store(&opened, 1);
    vx_addr_wake(&opened, 1, nullptr);
    EXPECT(vx_thread_join(&early) == 0);
    EXPECT(vx_thread_spawn(&late, worker, nullptr, nullptr) == VX_OK);
    EXPECT(vx_thread_join(&late) == 0);

    // This thread's instances are untouched by theirs.
    uint64_t *local = vx_dlsym(plug, "plug_local");
    EXPECT(local && *local == 7);
    EXPECT(run(&host) == 0 && *local == 8);
    // A name of a library it needs, static TLS among them.
    int *shared = vx_dlsym(plug, "base_local");
    EXPECT(shared == &base_local);
    EXPECT(said == 5);
    EXPECT(!vx_dlsym(plug, "nothing_of_that_name") && vx_dlerror() && !vx_dlerror());

    // Closed twice: finalized once, and fresh when opened again.
    EXPECT(vx_dlclose(plug) == 0);
    EXPECT(!has(base_trace(), 'x'));
    EXPECT(vx_dlclose(plug) == 0);
    EXPECT(has(base_trace(), 'x'));
    EXPECT(vx_dlclose(plug) == -1 && vx_dlerror());
    for (int round = 0; round < 20; round++) {
        void *again = vx_dlopen("libplug.so");
        EXPECT(again);
        if (!again)
            return;
        run = (plug_run_fn *)vx_dlsym(again, "plug_run");
        EXPECT(run(&host) == 0);
        EXPECT(vx_thread_spawn(&late, worker, nullptr, nullptr) == VX_OK);
        EXPECT(vx_thread_join(&late) == 0);
        EXPECT(vx_dlclose(again) == 0);
    }
    // What was loaded at start stays.
    void *mid = vx_dlopen("libmid.so");
    EXPECT(mid && vx_dlclose(mid) == 0 && mid_value() == 17);
}

// Each is refused with nothing of it run: their initializers would end us.
static void refusals(void)
{
    static const char *const names[] = {
        "libietls.so",           "libdup.so",
        "libnot-there.so",       "libbad-format.so",
        "libbad-arch.so",        "libbad-stamp.so",
        "libbad-wx.so",          "libbad-textrel.so",
        "libbad-copy.so",        "libbad-symbol.so",
        "libbad-interface.so",   "libbad-plug-interface.so",
        "libbad-initializer.so", "libbad-nameless-tls.so",
    };
    for (unsigned i = 0; i < sizeof names / sizeof *names; i++) {
        EXPECT(!vx_dlopen(names[i]));
        const char *why = vx_dlerror();
        EXPECT(why);
        vx_print("dl-main: refused as it must: %s", why ? why : names[i]);
    }
    EXPECT(base_count() > 0);
}

static void main_checks(void)
{
    // 'b' before what needs it, 'm' and 'n' around the library its initializer's
    // thread opened, the program last.
    EXPECT(!memcmp(base_trace(), "bmlnp", 6));
    EXPECT(mid_value() == 17);
    EXPECT(base_local == 42 && own == 5 && base_count() == 2);
    EXPECT(base_table[0] == 0x5eed5eed && base_table[BASE_TABLE - 1] == 0x5eed5eed);
    plugins();
    refusals();
}

// A write that must fault: the compiler may not know where it goes.
static void poke(const void *at)
{
    volatile uint8_t *p;
    __asm__("" : "=r"(p) : "0"(at));
    *p = *p;
}

extern const char __ehdr_start[];
static int variable;
static int *const bound[] = {&variable}; // relocated, then read-only

int vx_main(void)
{
    const char *mode = vx_arg(0);
    while (*mode && *mode != ' ')
        mode++;
    if (!*mode) {
        main_checks();
        return failures;
    }
    mode++;
    if (!memcmp(mode, "bench", 6))
        return 0; // all that is measured has happened
    if (!memcmp(mode, "relro", 6))
        poke(bound);
    else if (!memcmp(mode, "text", 5))
        poke((const void *)(uintptr_t)mid_value);
    else if (!memcmp(mode, "rodata", 7))
        poke(base_table);
    else if (!memcmp(mode, "guard", 6)) {
        const volatile char *below = __ehdr_start;
        __asm__("" : "+r"(below));
        (void)below[-1];
    } else if (!memcmp(mode, "share", 6)) {
        struct handle report = vx_startup_handle(REPORT);
        uint64_t at = 0;
        if (vx_map(vx_self(), report, 0, 4096, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
            return 1;
        uint64_t sum = 0;
        for (unsigned i = 0; i < BASE_TABLE; i++)
            sum += base_table[i];
        uint64_t *out = (uint64_t *)(uintptr_t)at;
        out[0] = (uintptr_t)base_table;
        out[1] = sum;
        out[2] = (uintptr_t)vx_main;
        uint64_t bits;
        if (vx_signal_raise(vx_startup_handle(READY), 1) != VX_OK ||
            vx_signal_wait(vx_startup_handle(GO), 1, 0, 0, &bits) != VX_OK)
            return 2;
        return 0;
    }
    return 3; // a mode that should have faulted
}
