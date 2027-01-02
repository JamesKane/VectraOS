// SPDX-License-Identifier: BSD-2-Clause
// The boot stage (platform §4.1), boot.efi: carried in each slot with the kernel
// it boots. It builds BootInfo, places the kernel, leaves firmware and jumps.
#include <acpi/acpi.h>
#include <bootimg/bootimg.h>
#include <efi/efi.h>
#include <elf/elf.h>
#include <handoff/bootinfo.h>
#include <handoff/handover.h>
#include <handoff/memmap.h>
#include <handoff/watchdog.h>
#include <rt/format.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <slot/slot.h>
#include <stdarg.h>

#define PAGE 4096
#define RANGES_MAX ((KERNEL_REGION_IMAGE - KERNEL_REGION_RANGES) / sizeof(struct memory_range))
#define MAP_BYTES (64 * 1024)
#define IMAGES_MAX 3

#if defined(__aarch64__)
#define ARCH MANIFEST_ARM64
#define MACHINE ELF_ARM64
#define KERNEL_VIRTUAL KERNEL_BASE_ARM64
#else
#define ARCH MANIFEST_AMD64
#define MACHINE ELF_AMD64
#define KERNEL_VIRTUAL KERNEL_BASE_AMD64
#endif

static struct efi_system_table *st;
static struct efi_boot_services *bs;
static efi_handle self_image;
static uint64_t claimed; // the kernel region, 0 before it is claimed
static bool leaving;     // ExitBootServices was called: only the memory map is left
static bool left;        // it succeeded, and the console is gone too

// ---- messages ----

static void out(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    for (size_t i = 0; !left && i < n; i++) {
        char16 wide[3] = {(uint8_t)text[i], 0, 0};
        if (text[i] == '\n') {
            wide[0] = '\r';
            wide[1] = '\n';
        }
        st->console_out->output_string(st->console_out, wide);
    }
}

[[gnu::format(printf, 1, 2)]] static void say(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    out(nullptr, "boot: ", 6);
    vx_format(out, nullptr, fmt, ap);
    out(nullptr, "\n", 1);
    va_end(ap);
}

void panic_write(const char *text, size_t n)
{
    out(nullptr, text, n);
}

// A panic while firmware is there ends the boot stage, so that the loader can go
// on to the other slot (platform §4.1).
void panic_halt(void)
{
    if (!leaving && self_image) {
        if (claimed)
            bs->free_pages(claimed, KERNEL_REGION_SIZE / PAGE);
        bs->exit(self_image, EFI_LOAD_ERROR, 0, nullptr);
    }
    for (;;) {
    }
}

// ---- the machine ----

#if defined(__aarch64__)

#define SYSREG(name)                                                                               \
    ({                                                                                             \
        uint64_t v_;                                                                               \
        __asm__ volatile("mrs %0, " name : "=r"(v_));                                              \
        v_;                                                                                        \
    })

static const char *cpu_missing(void)
{
    if ((SYSREG("id_aa64isar0_el1") >> 20 & 15) < 2)
        return "large system extensions";
    if (!(SYSREG("id_aa64mmfr1_el1") >> 20 & 15))
        return "privileged access never";
    return nullptr;
}

static uint64_t counter(void)
{
    __asm__ volatile("isb");
    return SYSREG("cntvct_el0");
}

static uint64_t counter_hz(void)
{
    return SYSREG("cntfrq_el0");
}

static uint64_t boot_cpu(void)
{
    return SYSREG("mpidr_el1") & UINT64_C(0xFF00FFFFFF);
}

// Data the kernel reads with its caches off must be in memory.
static void clean(const void *at, size_t size)
{
    size_t line = 4u << (SYSREG("ctr_el0") >> 16 & 15);
    for (uintptr_t p = (uintptr_t)at & ~(line - 1); p < (uintptr_t)at + size; p += line)
        __asm__ volatile("dc civac, %0" : : "r"(p) : "memory");
    __asm__ volatile("dsb sy" : : : "memory");
}

// MMU, caches and WXN off at the firmware's exception level, then the kernel.
// What of this runs with the caches off, from label 1 on, is first cleaned to
// the point of coherency: the firmware loaded it as it loads any program.
// The watchdog, if there is one, is armed here (platform §4.1): the firmware's
// tables need not map its frame, and nothing maps anything with the MMU off.
[[noreturn]] static void enter(uint64_t entry, uint64_t info, uint64_t watchdog, uint32_t ticks)
{
    register uint64_t x0 __asm__("x0") = info;
    register uint64_t x1 __asm__("x1") = entry;
    register uint64_t x6 __asm__("x6") = watchdog;
    register uint64_t x7 __asm__("x7") = ticks;
    __asm__ volatile("msr daifset, #0xf\n\t"
                     "mrs x2, ctr_el0\n\t"
                     "ubfx x2, x2, #16, #4\n\t"
                     "mov x3, #4\n\t"
                     "lsl x2, x3, x2\n\t" // the data line's size
                     "adr x3, 1f\n\t"
                     "adr x4, 9f\n\t"
                     "sub x5, x2, #1\n\t"
                     "bic x3, x3, x5\n"
                     "5: dc civac, x3\n\t"
                     "add x3, x3, x2\n\t"
                     "cmp x3, x4\n\t"
                     "b.lo 5b\n\t"
                     "dsb sy\n"
                     "1: mrs x2, currentel\n\t"
                     "cmp x2, #8\n\t"
                     "b.eq 2f\n\t"
                     "mrs x2, sctlr_el1\n\t"
                     "bic x2, x2, #(1 << 0)\n\t"
                     "bic x2, x2, #(1 << 2)\n\t"
                     "bic x2, x2, #(1 << 19)\n\t"
                     "msr sctlr_el1, x2\n\t"
                     "b 3f\n"
                     "2: mrs x2, sctlr_el2\n\t"
                     "bic x2, x2, #(1 << 0)\n\t"
                     "bic x2, x2, #(1 << 2)\n\t"
                     "bic x2, x2, #(1 << 19)\n\t"
                     "msr sctlr_el2, x2\n"
                     "3: isb\n\t"
                     // The kernel was written as data: no older instructions.
                     "dsb ish\n\t"
                     "ic iallu\n\t"
                     "dsb ish\n\t"
                     "isb\n\t"
                     "cbz x6, 6f\n\t"
                     "str w7, [x6, %[wor]]\n\t"
                     "mov w2, %[enable]\n\t"
                     "str w2, [x6, %[wcs]]\n\t"
                     "dsb sy\n"
                     "6: br x1\n"
                     "9:"
                     :
                     : "r"(x0), "r"(x1), "r"(x6), "r"(x7), [wor] "i"(WATCHDOG_WOR),
                       [wcs] "i"(WATCHDOG_WCS), [enable] "i"(WATCHDOG_WCS_ENABLE)
                     : "x2", "x3", "x4", "x5", "cc", "memory");
    __builtin_unreachable();
}

#else

static void cpuid(uint32_t leaf, uint32_t sub, uint32_t r[4])
{
    __asm__ volatile("cpuid"
                     : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3])
                     : "a"(leaf), "c"(sub));
}

// The baseline is Ivy Bridge (platform §1).
static const char *cpu_missing(void)
{
    uint32_t r[4];
    cpuid(1, 0, r);
    if (!(r[2] & 1u << 28))
        return "AVX";
    if (!(r[2] & 1u << 26))
        return "XSAVE";
    if (!(r[2] & 1u << 30))
        return "RDRAND";
    cpuid(7, 0, r);
    if (!(r[1] & 1u << 7))
        return "SMEP";
    cpuid(0x80000001, 0, r);
    if (!(r[3] & 1u << 20))
        return "NX";
    return nullptr;
}

static uint64_t counter(void)
{
    uint32_t low, high;
    __asm__ volatile("lfence\n\trdtsc" : "=a"(low), "=d"(high));
    return (uint64_t)high << 32 | low;
}

static uint64_t counter_hz(void)
{
    uint64_t from = counter();
    bs->stall(20000);
    return (counter() - from) * 50;
}

static uint64_t boot_cpu(void)
{
    uint32_t r[4];
    cpuid(1, 0, r);
    return r[1] >> 24;
}

static void clean(const void *at, size_t size)
{
    (void)at;
    (void)size;
}

// The firmware's identity map stays on. No watchdog is driven here.
[[noreturn]] static void enter(uint64_t entry, uint64_t info, uint64_t watchdog, uint32_t ticks)
{
    (void)watchdog;
    (void)ticks;
    __asm__ volatile("cli\n\tcld\n\tjmp *%0" : : "r"(entry), "D"(info) : "memory");
    __builtin_unreachable();
}

#endif

// ---- the firmware ----

static bool same_guid(const struct efi_guid *a, const struct efi_guid *b)
{
    return memcmp(a, b, sizeof *a) == 0;
}

static uint64_t find_rsdp(void)
{
    static const struct efi_guid acpi = EFI_ACPI_GUID;
    for (size_t i = 0; i < st->table_count; i++) {
        if (same_guid(&st->tables[i].guid, &acpi))
            return (uint64_t)st->tables[i].table;
    }
    return 0;
}

// Firmware maps all of memory at its own address.
static const void *map_identity(void *context, uint64_t phys, size_t len)
{
    (void)context;
    (void)len;
    return (const void *)phys;
}

// Days since 1970 of a calendar date.
static uint64_t unix_seconds(const struct efi_time *t)
{
    if (t->year < 1970 || t->month < 1 || t->month > 12 || t->day < 1 || t->day > 31)
        return 0;
    int64_t y = t->year - (t->month <= 2);
    int64_t era = y / 400, yoe = y - era * 400;
    int64_t doy = (153 * (t->month + (t->month > 2 ? -3 : 9)) + 2) / 5 + t->day - 1;
    int64_t days = era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
    int64_t s = days * 86400 + t->hour * 3600 + t->minute * 60 + t->second;
    if (t->time_zone != 2047)
        s -= (int64_t)t->time_zone * 60;
    return (uint64_t)s;
}

static void read_firmware_facts(struct bootinfo *info)
{
    struct efi_time now;
    if (st->runtime->get_time(&now, nullptr) == EFI_SUCCESS) {
        info->counter_at_utc = counter();
        info->utc_seconds = unix_seconds(&now);
    }
    info->counter_hz = counter_hz();

    static const struct efi_guid rng_guid = EFI_RNG_GUID, gop_guid = EFI_GRAPHICS_GUID;
    struct efi_rng *rng;
    if (bs->locate_protocol(&rng_guid, nullptr, (void **)&rng) == EFI_SUCCESS &&
        rng->get_rng(rng, nullptr, sizeof info->entropy, info->entropy) == EFI_SUCCESS)
        info->entropy_bytes = sizeof info->entropy;

    struct efi_graphics *gop;
    if (bs->locate_protocol(&gop_guid, nullptr, (void **)&gop) == EFI_SUCCESS && gop->mode &&
        gop->mode->info && gop->mode->info->pixel_format < 2) {
        info->framebuffer.base = gop->mode->frame_buffer;
        info->framebuffer.size = gop->mode->frame_buffer_size;
        info->framebuffer.width = gop->mode->info->width;
        info->framebuffer.height = gop->mode->info->height;
        info->framebuffer.stride = gop->mode->info->pixels_per_line * 4;
        info->framebuffer.format = gop->mode->info->pixel_format == 0 ? 2 : 1;
    }
}

static void read_acpi(struct bootinfo *info)
{
    static struct acpi_platform p;
    struct acpi_memory memory = {.map = map_identity};
    enum acpi_error e =
        acpi_parse(&memory, info->rsdp, ARCH == MANIFEST_ARM64 ? ACPI_ARM64 : ACPI_AMD64, &p);
    if (e != ACPI_OK)
        panic("boot: ACPI tables unusable (%d)", (int)e);

    info->console.kind = (enum console_kind)p.console.kind;
    info->console.base = p.console.base;
    info->console.stride = p.console.stride;
    info->console.width = p.console.width;

    // The boot core goes first.
    uint64_t self = boot_cpu();
    info->cpu[0] = self;
    info->cpus = 1;
    for (uint32_t i = 0; i < p.cpus; i++) {
        if (p.cpu[i] != self && info->cpus < BOOTINFO_CPUS)
            info->cpu[info->cpus++] = p.cpu[i];
    }
    info->cpus_left_out = p.cpus_left_out;

    for (uint32_t i = 0; i < p.ecams && i < BOOTINFO_ECAMS; i++) {
        info->ecam[i].base = p.ecam[i].base;
        info->ecam[i].segment = p.ecam[i].segment;
        info->ecam[i].first_bus = p.ecam[i].first_bus;
        info->ecam[i].last_bus = p.ecam[i].last_bus;
    }
    info->ecams = p.ecams;
    info->iort.address = p.iort;
    info->iort.size = p.iort_length;
    info->gicd = p.gicd;
    info->gicr = p.gicr;
    info->gicr_length = p.gicr_length;
    info->its = p.its;
    info->watchdog_control = p.watchdog_control;
    info->watchdog_refresh = p.watchdog_refresh;
    info->has_psci = p.psci;
    info->psci_hvc = p.psci_hvc;
    info->lapic = p.lapic;
    info->ioapic = p.ioapic;
    info->ioapic_gsi_base = p.ioapic_gsi_base;
    info->pm1a_control = p.has_s5 ? p.pm1a_control : 0;
    info->s5_type = p.s5_type;
    // A PC that describes no console still has the first serial port.
    if (ARCH == MANIFEST_AMD64 && info->console.kind == CONSOLE_NONE) {
        info->console.kind = CONSOLE_16550_PIO;
        info->console.base = 0x3F8;
        info->console.stride = 1;
        info->console.width = 1;
    }
}

// ---- files and memory ----

static const struct handover_file *file_named(const struct handover *h, const char *name)
{
    size_t n = strlen(name) + 1;
    for (uint32_t i = 0; i < h->files && i < HANDOVER_FILES; i++) {
        if (n <= HANDOVER_NAME && memcmp(h->file[i].name, name, n) == 0)
            return &h->file[i];
    }
    return nullptr;
}

static bool contains(const struct handover_file *f, const char *word)
{
    size_t n = strlen(word);
    for (size_t at = 0; at + n <= f->size; at++) {
        if (memcmp((const char *)f->address + at, word, n) == 0)
            return true;
    }
    return false;
}

static void *pages(uint64_t size)
{
    uint64_t at = 0;
    enum efi_allocate_type where = EFI_ALLOCATE_ANY;
#if defined(__aarch64__)
    // The kernel reads what is put here: within its direct map's reach.
    where = EFI_ALLOCATE_MAX;
    at = DIRECT_REACH_ARM64 - 1;
#endif
    if (bs->allocate_pages(where, EFI_LOADER_DATA, (size + PAGE - 1) / PAGE, &at))
        panic("boot: out of memory");
    memset((void *)at, 0, (size + PAGE - 1) / PAGE * PAGE);
    return (void *)at;
}

// The node files, in the boot-image format.
static struct boot_span pack_node(const struct handover *h)
{
    static struct bootimg_file files[HANDOVER_FILES];
    static char names[HANDOVER_FILES][HANDOVER_NAME];
    size_t n = 0;
    for (uint32_t i = 0; i < h->files && i < HANDOVER_FILES; i++) {
        if (memcmp(h->file[i].name, "node/", 5) != 0)
            continue;
        memcpy(names[n], h->file[i].name + 5, HANDOVER_NAME - 5);
        names[n][HANDOVER_NAME - 5] = '\0';
        files[n] =
            (struct bootimg_file){names[n], (const void *)h->file[i].address, h->file[i].size};
        n++;
    }
    size_t size = bootimg_write(nullptr, 0, files, n);
    if (!size)
        panic("boot: the node files cannot be packed");
    void *at = pages(size);
    bootimg_write(at, size, files, n);
    // The loader's buffers hold the node key: packed, they are wiped (M05-1 §2).
    for (uint32_t i = 0; i < h->files && i < HANDOVER_FILES; i++) {
        if (memcmp(h->file[i].name, "node/", 5) != 0)
            continue;
        memset((void *)h->file[i].address, 0, h->file[i].size);
        clean((const void *)h->file[i].address, h->file[i].size);
    }
    return (struct boot_span){(uint64_t)at, size};
}

static uint8_t memory_map[MAP_BYTES];

struct efi_map {
    size_t size, entry, key;
};

static struct efi_map get_map(void)
{
    struct efi_map m = {.size = sizeof memory_map};
    uint32_t version;
    if (bs->get_memory_map(&m.size, memory_map, &m.key, &m.entry, &version) ||
        m.entry < sizeof(struct efi_memory_descriptor))
        panic("boot: no memory map");
    return m;
}

static enum memory_kind kind_of(uint32_t type)
{
    switch (type) {
    case EFI_CONVENTIONAL:
    case EFI_LOADER_CODE:
    case EFI_LOADER_DATA:
    case EFI_BOOT_CODE:
    case EFI_BOOT_DATA:
        return MEMORY_FREE;
    case EFI_ACPI_RECLAIM:
        return MEMORY_ACPI_RECLAIM;
    case EFI_ACPI_NVS:
        return MEMORY_ACPI_NVS;
    case EFI_RUNTIME_CODE:
    case EFI_RUNTIME_DATA:
        return MEMORY_FIRMWARE_RUNTIME;
    case EFI_MMIO:
    case EFI_MMIO_PORT:
        return MEMORY_MMIO;
    case EFI_PERSISTENT:
        return MEMORY_PERSISTENT;
    case EFI_UNUSABLE:
        return MEMORY_UNUSABLE;
    default:
        return MEMORY_RESERVED;
    }
}

// With only_free, every range not usable right now is reserved: boot services
// memory is still the firmware's.
static void convert(struct memmap *out_map, const struct efi_map *m, bool only_free)
{
    for (size_t at = 0; at + m->entry <= m->size; at += m->entry) {
        struct efi_memory_descriptor d;
        memcpy(&d, memory_map + at, sizeof d);
        enum memory_kind kind = kind_of(d.type);
        if (only_free && d.type != EFI_CONVENTIONAL)
            kind = MEMORY_RESERVED;
        memmap_set(out_map, d.physical, d.pages * PAGE, kind);
    }
}

// The kernel region is claimed before anything else is allocated (platform §2).
static uint64_t claim_region(void)
{
    static struct memory_range ranges[512];
    struct memmap map = {.range = ranges, .capacity = 512};
    struct efi_map m = get_map();
    convert(&map, &m, true);
    uint64_t at =
        memmap_place(&map, ARCH == MANIFEST_ARM64 ? PLACE_ARM64 : PLACE_AMD64, KERNEL_REGION_SIZE);
    if (!at ||
        bs->allocate_pages(EFI_ALLOCATE_ADDRESS, EFI_LOADER_CODE, KERNEL_REGION_SIZE / PAGE, &at))
        panic("boot: no place for the kernel");
    memset((void *)at, 0, KERNEL_REGION_PANIC); // not the panic record
    return at;
}

efi_status efi_main(efi_handle self, struct efi_system_table *system);

efi_status efi_main(efi_handle self, struct efi_system_table *system)
{
    st = system;
    bs = st->boot;
    self_image = self;

    static const struct efi_guid loaded = EFI_LOADED_IMAGE_GUID;
    struct efi_loaded_image *image;
    if (bs->handle_protocol(self, &loaded, (void **)&image) ||
        image->load_options_size != sizeof(struct handover))
        return EFI_LOAD_ERROR;
    const struct handover *h = image->load_options;
    if (h->magic != HANDOVER_MAGIC || h->size != sizeof *h || h->arch != ARCH)
        return EFI_LOAD_ERROR;

    const char *missing = cpu_missing();
    if (missing) {
        say("this processor lacks %s", missing);
        return EFI_LOAD_ERROR;
    }
    const struct handover_file *kernel = file_named(h, "kernel.elf");
    const struct handover_file *bootfs = file_named(h, "bootfs.img");
    const struct handover_file *cmdline = file_named(h, "cmdline");
    if (!kernel || !bootfs || !cmdline) {
        say("the slot is incomplete");
        return EFI_LOAD_ERROR;
    }

    uint64_t region = claim_region();
    claimed = region;
    if (contains(cmdline, "test.stage=panic"))
        panic("boot: asked to by test.stage");
    struct elf elf;
    enum elf_error e = elf_open(&elf, (const void *)kernel->address, kernel->size, MACHINE,
                                KERNEL_REGION_SIZE - KERNEL_REGION_IMAGE - (1u << 20));
    if (e == ELF_OK)
        e = elf_load(&elf, (void *)(region + KERNEL_REGION_IMAGE),
                     KERNEL_VIRTUAL + KERNEL_REGION_IMAGE);
    if (e != ELF_OK) {
        say("the kernel is refused: %s", elf_error_text(e));
        bs->free_pages(region, KERNEL_REGION_SIZE / PAGE);
        return EFI_LOAD_ERROR;
    }

    struct bootinfo *info = (struct bootinfo *)(region + KERNEL_REGION_BOOTINFO);
    info->magic = BOOTINFO_MAGIC;
    info->size = sizeof *info;
    info->arch = ARCH;
    info->stamp = VX_BOOT_STAMP;
    info->kernel_region = region;
    info->kernel_image_size = elf.memory_size;
    info->slot = h->slot;
    info->trial = h->trial;
    memcpy(info->boot_partition, h->boot_partition, 16);
    info->loader_build = h->loader_build;

    void *files = pages(bootfs->size + PAGE);
    memcpy(files, (const void *)bootfs->address, bootfs->size);
    info->bootfs = (struct boot_span){(uint64_t)files, bootfs->size};

    // The command line: NUL-terminated, trailing blanks dropped.
    size_t length = cmdline->size < 3839 ? cmdline->size : 3839;
    char *line = pages(PAGE);
    memcpy(line, (const void *)cmdline->address, length);
    while (length && (uint8_t)line[length - 1] <= ' ')
        line[--length] = '\0';
    info->command_line = (struct boot_span){(uint64_t)line, length};
    info->node_files = pack_node(h);

    info->rsdp = find_rsdp();
    read_acpi(info);
    read_firmware_facts(info);
#if !defined(__aarch64__)
    uint64_t low = 0xFFFFF;
    if (!bs->allocate_pages(EFI_ALLOCATE_MAX, EFI_LOADER_DATA, 2, &low))
        info->start_page = low;
#endif
    say("kernel at %llx, %u cpus", (unsigned long long)region, info->cpus);
#if defined(__aarch64__)
    if (SYSREG("currentel") == 8)
        say("firmware is at EL2");
#endif

    struct memmap map = {.range = (struct memory_range *)(region + KERNEL_REGION_RANGES),
                         .capacity = RANGES_MAX};
    struct efi_map m = {0};
    bool gone = false;
    for (int attempt = 0; attempt < 2 && !gone; attempt++) {
        m = get_map();
        leaving = true;
        gone = bs->exit_boot_services(self, m.key) == EFI_SUCCESS;
    }
    left = gone;
    if (!gone) {
        say("cannot leave boot services");
        return EFI_LOAD_ERROR;
    }

    convert(&map, &m, false);
    memmap_set(&map, region, KERNEL_REGION_SIZE, MEMORY_KERNEL);
    memmap_set(&map, info->bootfs.address, info->bootfs.size + PAGE - 1 & ~(uint64_t)(PAGE - 1),
               MEMORY_BOOTFS);
    memmap_set(&map, info->command_line.address, PAGE, MEMORY_BOOTFS);
    memmap_set(&map, info->node_files.address,
               info->node_files.size + PAGE - 1 & ~(uint64_t)(PAGE - 1), MEMORY_BOOTFS);
#if defined(__aarch64__)
    memmap_leave_out(&map, DIRECT_REACH_ARM64);
#endif
    // The frame buffer is being scanned out: nobody is given it as memory.
    memmap_reserve_memory(&map, info->framebuffer.base, info->framebuffer.size);
    if (info->start_page)
        memmap_set(&map, info->start_page, 2 * PAGE, MEMORY_RESERVED);
    info->ranges = (uint64_t)map.range;
    info->range_count = map.count;

    clean((const void *)region, KERNEL_REGION_SIZE);
    clean((const void *)info->bootfs.address, info->bootfs.size);
    clean(line, PAGE);
    clean((const void *)info->node_files.address, info->node_files.size);
    enter(region + KERNEL_REGION_IMAGE + elf.entry, (uint64_t)info, info->watchdog_control,
          watchdog_stage_ticks(info->counter_hz));
}
