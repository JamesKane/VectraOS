// SPDX-License-Identifier: BSD-2-Clause
// The loader's tests (M03 exit criteria; system §11.11): launches dynamic
// programs from the boot image, shares a library's text between two of them,
// and makes one refusing image for each check of §11.4 and §11.3 out of a good
// one, whose code says so if any of it runs. Exits 0 if all is well.
#include <abi/abi.h>
#include <bootimg/bootimg.h>
#include <elf/dynamic.h>
#include <launch/launch.h>
#include <ldabi/ldabi.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define PAGE 4096u
#define SECOND UINT64_C(1000000000)
// For what is bound to happen: beyond the runner's own limit, which is the only
// watchdog.
#define NEVER_S UINT64_C(3600)
#define CANARY 66u // the canaries' exit code: their code ran

#if defined(__aarch64__)
#define MACHINE ELF_ARM64
#else
#define MACHINE ELF_AMD64
#endif

static int failures;
static const void *image;
static size_t image_size;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("dl-test: line %d failed: %s", __LINE__, #cond);                              \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

struct file {
    const uint8_t *data;
    size_t size;
};

static struct file file(const char *name)
{
    struct bootimg_entry e;
    if (!bootimg_find(image, image_size, name, &e))
        panic("dl-test: no %s in the boot image", name);
    return (struct file){e.data, e.size};
}

static void add(struct vx_images *images, const char *path, struct file f)
{
    enum vx_status status = vx_images_add(images, vx_self(), path, f.data, f.size);
    if (status != VX_OK)
        panic("dl-test: %s: %u", path, status);
}

static void add_file(struct vx_images *images, const char *path)
{
    add(images, path, file(path));
}

static uint64_t now(void)
{
    const volatile struct vx_support *s = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = s->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * SECOND + ticks % hz * SECOND / hz;
}

static enum vx_status launch(struct vx_images *images, const char *name, struct file program,
                             const struct vx_grant_spec *grants, uint32_t grant_count,
                             struct handle *domain)
{
    const struct vx_program p = {.elf = program.data,
                                 .elf_size = program.size,
                                 .name = name,
                                 .authorities = VX_AUTH_LOG,
                                 .max_priority = 8,
                                 .budget_pages = 1024,
                                 .grants = grants,
                                 .grant_count = grant_count,
                                 .images = images};
    const char *why;
    enum vx_status status = vx_launch(vx_self(), &p, domain, &why);
    if (status != VX_OK)
        vx_print("dl-test: %s: %s answered %u", name, why, status);
    return status;
}

// How the program ended.
static struct vx_domain_status end_of(struct handle domain)
{
    struct vx_domain_status s = {};
    enum vx_status status = vx_wait_dead(domain, now() + NEVER_S * SECOND, &s);
    if (status != VX_OK) {
        vx_domain_kill(domain, 1);
        s.cause = VX_CAUSE_LIVE;
    }
    vx_close(&domain);
    return s;
}

static struct vx_domain_status run(struct vx_images *images, const char *name, struct file program)
{
    struct handle domain;
    if (launch(images, name, program, nullptr, 0, &domain) != VX_OK)
        return (struct vx_domain_status){.cause = VX_CAUSE_LIVE};
    return end_of(domain);
}

// ---- patching ----

// A copy to damage, and what the loader reads of the whole one.
static uint8_t *copy_of(struct file f, struct elf_image *e)
{
    uint8_t *copy = vx_alloc(f.size);
    if (!copy || elf_image_open(e, f.data, f.size, MACHINE, UINT64_C(1) << 28) != ELF_OK)
        panic("dl-test: cannot patch");
    memcpy(copy, f.data, f.size);
    return copy;
}

static void put(uint8_t *p, uint64_t value, unsigned bytes)
{
    for (unsigned i = 0; i < bytes; i++)
        p[i] = (uint8_t)(value >> (8 * i));
}

static uint64_t get(const uint8_t *p, unsigned bytes)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < bytes; i++)
        v |= (uint64_t)p[i] << (8 * i);
    return v;
}

static uint8_t *program_header(uint8_t *f, uint32_t type, uint32_t flag)
{
    uint8_t *p = f + get(f + 32, 8);
    for (unsigned i = 0; i < get(f + 56, 2); i++, p += 56) {
        if (get(p, 4) == type && (get(p + 4, 4) & flag) == flag)
            return p;
    }
    panic("dl-test: no program header %u", type);
}

enum damage {
    MAGIC,
    ARCH,
    STAMP,
    WRITABLE_CODE,
    TEXT_TARGET,
    TEXTREL_TAG,
    COPY_RELOC,
    IFUNC_RELOC,
    NEEDS_HASH,
    OWN_HASH,
    SYMBOL,
    INITIALIZER,
    NAMELESS_TLS,
};

// `of` names the interface whose hash is changed.
static struct file damaged(struct file f, enum damage how, const char *of)
{
    static struct elf_image e;
    uint8_t *c = copy_of(f, &e);
    bool arm = MACHINE == ELF_ARM64;
    uint8_t *rela = c + e.rela;
    const char *name;
    const uint8_t *hash;
    uint64_t at = 0;
    bool changed = false;
    switch (how) {
    case MAGIC:
        c[1] = 'X';
        break;
    case ARCH:
        put(c + 18, arm ? ELF_AMD64 : ELF_ARM64, 2);
        break;
    case STAMP: { // one digit of the kernel interface stamp
        uint8_t *digit = c + ((const uint8_t *)e.stamp - f.data);
        *digit = *digit == '0' ? '1' : '0';
        break;
    }
    case WRITABLE_CODE:
        program_header(c, 1, 1)[4] |= 2;
        break;
    case TEXT_TARGET: // a relocation into the code
        put(rela, get(program_header(c, 1, 1) + 16, 8), 8);
        break;
    case TEXTREL_TAG: {
        uint8_t *d = c + get(program_header(c, 2, 0) + 8, 8);
        while (get(d, 8) != 30 && get(d, 8)) // DT_FLAGS
            d += 16;
        EXPECT(get(d, 8) == 30);
        put(d, 22, 8); // DT_TEXTREL
        break;
    }
    case COPY_RELOC:
        put(rela + 8, arm ? 1024 : 5, 4);
        break;
    case IFUNC_RELOC:
        put(rela + 8, arm ? 1032 : 37, 4);
        break;
    case NEEDS_HASH:
    case OWN_HASH:
        while (elf_interface(&e, how == NEEDS_HASH, &at, &name, &hash)) {
            if (strlen(name) == strlen(of) && !memcmp(name, of, strlen(of))) {
                c[hash - f.data] ^= 1;
                changed = true;
            }
        }
        break;
    case SYMBOL: // the first import gets a name nothing exports
        for (uint32_t i = 1; i < e.symbol_count; i++) {
            struct elf_symbol s;
            elf_symbol(&e, i, &s);
            if (!s.defined && !s.weak && *s.name) {
                c[(const uint8_t *)s.name - f.data] = '?';
                changed = true;
                break;
            }
        }
        break;
    case INITIALIZER: // the address of an initializer, moved into data
        for (uint32_t i = 0; i < e.rela_count; i++) {
            if (get(rela + 24 * i, 8) == e.init_array) {
                put(rela + 24 * i + 16, e.init_array, 8);
                changed = true;
            }
        }
        break;
    case NAMELESS_TLS: // an imported thread-local loses its name and its binding
        for (uint32_t i = 0; !changed && i < e.rela_count + e.jmprel_count; i++) {
            struct elf_reloc r;
            struct elf_symbol s;
            elf_reloc(&e, i, &r);
            if (r.kind != ELF_RELOC_TLSDESC || !r.symbol)
                continue;
            elf_symbol(&e, r.symbol, &s);
            if (s.defined)
                continue;
            uint8_t *symbol = c + e.symbols + 24ull * r.symbol;
            put(symbol, 0, 4);
            symbol[4] = 6; // local, thread-local
            changed = true;
        }
        break;
    }
    // A case that damages nothing would pass for the wrong reason.
    if ((how == NEEDS_HASH || how == OWN_HASH || how == SYMBOL || how == INITIALIZER ||
         how == NAMELESS_TLS) &&
        !changed)
        panic("dl-test: nothing to damage");
    return (struct file){c, f.size};
}

// ---- the refusals at start ----

static const struct {
    const char *what;
    enum damage damage;
    bool program; // else the library
    enum vx_ld_refusal reason;
    const char *of;
} cases[] = {
    {"format", MAGIC, false, VX_LD_FORMAT, nullptr},
    {"arch", ARCH, false, VX_LD_ARCH, nullptr},
    {"library stamp", STAMP, false, VX_LD_STAMP, nullptr},
    {"program stamp", STAMP, true, VX_LD_STAMP, nullptr},
    {"writable code", WRITABLE_CODE, false, VX_LD_WX, nullptr},
    {"relocation into code", TEXT_TARGET, false, VX_LD_TEXTREL, nullptr},
    {"text relocations", TEXTREL_TAG, false, VX_LD_TEXTREL, nullptr},
    {"copy relocation", COPY_RELOC, false, VX_LD_RELOCATION, nullptr},
    {"indirect function", IFUNC_RELOC, false, VX_LD_RELOCATION, nullptr},
    {"program built against another library", NEEDS_HASH, true, VX_LD_INTERFACE, "canary"},
    {"library changed under the program", OWN_HASH, false, VX_LD_INTERFACE, "canary"},
    {"library built against another runtime", NEEDS_HASH, false, VX_LD_INTERFACE, "urt"},
    {"undefined symbol", SYMBOL, true, VX_LD_SYMBOL, nullptr},
    {"initializer outside code", INITIALIZER, false, VX_LD_FORMAT, nullptr},
};

static void refused(const char *what, struct vx_domain_status s, enum vx_ld_refusal reason)
{
    if (s.cause != VX_CAUSE_EXIT || s.code != (VX_LD_EXIT | reason)) {
        vx_print("dl-test: %s: cause %u, code %llx, not a refusal %u", what, s.cause,
                 (unsigned long long)s.code, (unsigned)reason);
        failures++;
    }
}

static void canary_images(struct vx_images *images, const struct file *library)
{
    add_file(images, VX_IMAGE_LOADER);
    add_file(images, "lib/liburt.so");
    if (library)
        add(images, "lib/libcanary.so", *library);
}

static void check_refusals(void)
{
    struct file program = file("bin/canary-main"), library = file("lib/libcanary.so");
    static struct vx_images images;

    // The control: whole, its code runs.
    canary_images(&images, &library);
    struct vx_domain_status s = run(&images, "canary-main", program);
    EXPECT(s.cause == VX_CAUSE_EXIT && s.code == CANARY);
    vx_images_close(&images);

    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        struct file bad =
            damaged(cases[i].program ? program : library, cases[i].damage, cases[i].of);
        canary_images(&images, cases[i].program ? &library : &bad);
        refused(cases[i].what, run(&images, "canary-main", cases[i].program ? bad : program),
                cases[i].reason);
        vx_images_close(&images);
        vx_free((void *)bad.data);
    }

    canary_images(&images, nullptr);
    refused("missing library", run(&images, "canary-main", program), VX_LD_MISSING);
    vx_images_close(&images);

    add_file(&images, VX_IMAGE_LOADER);
    add_file(&images, "lib/liburt.so");
    add_file(&images, "lib/libbase.so");
    add_file(&images, "lib/libdup.so");
    refused("one name exported twice", run(&images, "dup-main", file("bin/dup-main")),
            VX_LD_DUPLICATE);
    vx_images_close(&images);
}

// ---- the program that loads ----

static void main_images(struct vx_images *images)
{
    static const char *const names[] = {
        VX_IMAGE_LOADER,  "lib/liburt.so",  "lib/libbase.so",  "lib/libmid.so",
        "lib/liblate.so", "lib/libplug.so", "lib/libietls.so", "lib/libdup.so",
    };
    for (unsigned i = 0; i < sizeof names / sizeof *names; i++)
        add_file(images, names[i]);
}

static void check_main(void)
{
    static struct vx_images images;
    main_images(&images);
    // Plugins to be refused, made from the canary and, where the canary has
    // nothing to damage, from the good plugin.
    static const struct {
        const char *path;
        enum damage damage;
        bool plugin;
        const char *of;
    } bad[] = {
        {"lib/libbad-format.so", MAGIC, false, nullptr},
        {"lib/libbad-arch.so", ARCH, false, nullptr},
        {"lib/libbad-stamp.so", STAMP, false, nullptr},
        {"lib/libbad-wx.so", WRITABLE_CODE, false, nullptr},
        {"lib/libbad-textrel.so", TEXT_TARGET, false, nullptr},
        {"lib/libbad-copy.so", COPY_RELOC, false, nullptr},
        {"lib/libbad-symbol.so", SYMBOL, true, nullptr},
        {"lib/libbad-interface.so", NEEDS_HASH, false, "urt"},
        {"lib/libbad-plug-interface.so", NEEDS_HASH, true, "plugapi"},
        {"lib/libbad-initializer.so", INITIALIZER, false, nullptr},
        {"lib/libbad-nameless-tls.so", NAMELESS_TLS, true, nullptr},
    };
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        struct file f = damaged(file(bad[i].plugin ? "lib/libplug.so" : "lib/libcanary.so"),
                                bad[i].damage, bad[i].of);
        add(&images, bad[i].path, f);
        vx_free((void *)f.data);
    }
    struct vx_domain_status s = run(&images, "dl-main", file("bin/dl-main"));
    EXPECT(s.cause == VX_CAUSE_EXIT && s.code == 0);

    static const char *const faults[] = {"dl-main relro", "dl-main text", "dl-main rodata",
                                         "dl-main guard"};
    for (unsigned i = 0; i < sizeof faults / sizeof *faults; i++) {
        s = run(&images, faults[i], file("bin/dl-main"));
        if (s.cause != VX_CAUSE_FAULT) {
            vx_print("dl-test: %s: cause %u, code %llx, not a fault", faults[i], s.cause,
                     (unsigned long long)s.code);
            failures++;
        }
    }
    vx_images_close(&images);
}

// ---- shared text ----

static void check_shared(void)
{
    static struct vx_images images;
    main_images(&images);
    // Equal content is one object, whatever it is called.
    unsigned before = images.count;
    add(&images, "lib/libbase-again.so", file("lib/libbase.so"));
    EXPECT(images.count == before + 1);
    const struct vx_image *base = vx_images_find(&images, "lib/libbase.so");

    struct {
        struct handle domain, memory, ready, go;
        uint64_t *report;
    } two[2] = {};
    for (int i = 0; i < 2; i++) {
        uint64_t at = 0;
        EXPECT(vx_mem_create(1, 0, 0, &two[i].memory) == VX_OK);
        EXPECT(vx_map(vx_self(), two[i].memory, 0, PAGE, 0, VX_MAP_READ | VX_MAP_WRITE, &at) ==
               VX_OK);
        two[i].report = (uint64_t *)(uintptr_t)at;
        EXPECT(vx_signal_create(&two[i].ready) == VX_OK);
        EXPECT(vx_signal_create(&two[i].go) == VX_OK);
        const struct vx_grant_spec grants[] = {
            {(enum vx_startup_type)100, two[i].memory,
             VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE},
            {(enum vx_startup_type)101, two[i].ready, VX_R_SIGNAL_RAISE},
            {(enum vx_startup_type)102, two[i].go, VX_R_SIGNAL_WAIT},
        };
        EXPECT(launch(&images, "dl-main share", file("bin/dl-main"), grants, 3, &two[i].domain) ==
               VX_OK);
    }
    uint64_t library_pages = (base->size + PAGE - 1) / PAGE;
    EXPECT(library_pages > 256); // the table is in it
    for (int i = 0; i < 2; i++) {
        uint64_t bits;
        EXPECT(vx_signal_wait(two[i].ready, 1, now() + NEVER_S * SECOND, 0, &bits) == VX_OK);
    }
    // Both alive, both have read all of the table: neither pays for it.
    for (int i = 0; i < 2; i++) {
        struct vx_domain_status s;
        EXPECT(vx_domain_info(two[i].domain, &s) == VX_OK && s.cause == VX_CAUSE_LIVE);
        EXPECT(s.pages < 256);
        vx_print("dl-test: a program holds %llu pages of its own; libbase is %llu",
                 (unsigned long long)s.pages, (unsigned long long)library_pages);
        EXPECT(two[i].report[1] == (uint64_t)0x5eed5eed * 256 * 1024);
    }
    // Each has its own random places.
    EXPECT(two[0].report[0] != two[1].report[0]);
    EXPECT(two[0].report[2] != two[1].report[2]);
    for (int i = 0; i < 2; i++) {
        EXPECT(vx_signal_raise(two[i].go, 1) == VX_OK);
        struct vx_domain_status s = end_of(two[i].domain);
        EXPECT(s.cause == VX_CAUSE_EXIT && s.code == 0);
        vx_unmap(vx_self(), (uintptr_t)two[i].report, PAGE);
        vx_close(&two[i].memory);
        vx_close(&two[i].ready);
        vx_close(&two[i].go);
    }
    vx_images_close(&images);
}

// What ld reports of one start (platform §5, dl.*). No toolkit exists yet, so
// the program is the tests' own: four images, liburt among them. ld measures
// from its start to the last relocation and the first thread's TLS.
static void measure(void)
{
    static struct vx_images images;
    main_images(&images);
    uint64_t best = UINT64_MAX, private_bytes = 0;
    for (unsigned i = 0; i < 8; i++) {
        struct file program = file("bin/dl-main");
        struct handle domain = {}, status = {};
        const struct vx_program p = {.elf = program.data,
                                     .elf_size = program.size,
                                     .name = "dl-main bench",
                                     .authorities = VX_AUTH_LOG,
                                     .max_priority = 8,
                                     .budget_pages = 1024,
                                     .images = &images,
                                     .status = &status};
        const char *why;
        struct vx_domain_status s = {};
        uint64_t at = 0;
        EXPECT(vx_launch(vx_self(), &p, &domain, &why) == VX_OK);
        EXPECT(vx_wait_dead(domain, now() + NEVER_S * SECOND, &s) == VX_OK && s.code == 0);
        EXPECT(vx_map(vx_self(), status, 0, PAGE, 0, VX_MAP_READ, &at) == VX_OK);
        if (at) {
            const struct vx_status_page *page = (const void *)(uintptr_t)at;
            best = page->bind_ns < best ? page->bind_ns : best;
            private_bytes = page->private_bytes;
            vx_unmap(vx_self(), at, PAGE);
        }
        vx_close(&status);
        vx_close(&domain);
    }
    EXPECT(best && best != UINT64_MAX && private_bytes);
    vx_print("vx-bench: dl.bind_toolkit %llu us", (unsigned long long)(best / 1000));
    vx_print("vx-bench: dl.private_per_process %llu bytes", (unsigned long long)private_bytes);
    vx_images_close(&images);
}

int vx_main(void)
{
    struct handle boot = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    uint64_t at = 0;
    if (vx_info(boot, &info) != VX_OK ||
        vx_map(vx_self(), boot, 0, info.a * PAGE, 0, VX_MAP_READ, &at) != VX_OK)
        return 1;
    image = (const void *)(uintptr_t)at;
    image_size = info.a * PAGE;

    check_shared();
    check_main();
    check_refusals();
    measure();
    return failures ? 1 : 0;
}
