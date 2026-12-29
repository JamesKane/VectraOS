// SPDX-License-Identifier: BSD-2-Clause
// ld's start: what the launcher mapped. It takes the images from the startup
// block, loads the program, and calls it.
#include <rt/format.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <stdarg.h>
#include <urt/startup.h>
#include "ld.h"

static void collect(void *ctx, const char *text, size_t n)
{
    char *line = ctx;
    size_t length = strlen(line);
    for (size_t i = 0; i < n && length + 1 < VX_LOG_TEXT; i++)
        line[length++] = text[i];
}

void ld_log(const char *fmt, ...)
{
    char line[VX_LOG_TEXT] = {};
    va_list ap;
    va_start(ap, fmt);
    vx_format(collect, line, fmt, ap);
    va_end(ap);
    vx_log_write(1, line, strlen(line));
}

void panic_write(const char *text, size_t n)
{
    vx_log_write(0, text, n < VX_LOG_TEXT ? n : VX_LOG_TEXT);
}

void panic_halt(void)
{
    vx_domain_exit(99);
}

static uint64_t nanoseconds(void)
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

static const struct vx_ld table = {
    .stamp = VX_LOADER_STAMP,
    .open = ld_open,
    .symbol = ld_symbol,
    .close = ld_close,
    .tls_size = tls_size,
    .tls_make = tls_make,
    .tls_drop = tls_drop,
};

// The names are one after another; a namespace's come before the images'.
static const char *name_at(const char *names, uint32_t i)
{
    while (i--)
        names += strlen(names) + 1;
    return names;
}

#if defined(__x86_64__)
[[gnu::force_align_arg_pointer]]
#endif
[[noreturn, gnu::section(".text.entry")]] void _start(const struct vx_startup *start);

void _start(const struct vx_startup *start)
{
    if (start->magic != VX_STARTUP_MAGIC || start->version != VX_STARTUP_VERSION)
        vx_domain_exit(98);
    const char *block = (const char *)start;
    const struct vx_startup_handle *h = (const void *)(block + start->handle_offset);
    static struct source sources[SOURCES_MAX], program;
    unsigned count = 0;
    struct handle self = {}, status = {};
    uint64_t started = nanoseconds();
    for (uint32_t i = 0; i < start->handle_count; i++) {
        uint32_t type = h[i].info & 0xffff, at = h[i].info >> 16;
        if (type == VX_START_SELF)
            self.value = h[i].handle;
        if (type == VX_START_STATUS)
            status.value = h[i].handle;
        if ((type != VX_START_PROGRAM && type != VX_START_IMAGE) || at >= start->name_count)
            continue;
        struct source s = {name_at(block + start->name_offset, at), {h[i].handle}};
        if (type == VX_START_PROGRAM)
            program = s;
        else if (count < SOURCES_MAX)
            sources[count++] = s;
    }
    if (!program.path)
        vx_domain_exit(VX_LD_EXIT | VX_LD_MISSING);

    tls_start(self);
    uint64_t page_at = 0;
    if (status.value &&
        vx_map(self, status, 0, PAGE, 0, VX_MAP_READ | VX_MAP_WRITE, &page_at) != VX_OK)
        page_at = 0;
    struct vx_status_page *page = (struct vx_status_page *)(uintptr_t)page_at;
    struct image *root = load_program(self, &program, sources, count, page);
    if (page)
        page->bind_ns = nanoseconds() - started;

    // The first thread's TLS, before any code of an image can ask for it.
    size_t align, size = tls_size(&align);
    size = (size + PAGE - 1) / PAGE * PAGE;
    struct handle memory;
    uint64_t at = 0, pointer;
    if (vx_mem_create(size / PAGE, 0, 0, &memory) != VX_OK ||
        vx_map(self, memory, 0, size, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK ||
        !tls_make((void *)(uintptr_t)at, &pointer) || vx_thread_set_tls(pointer) != VX_OK) {
        ld_log("ld: no memory for the first thread");
        vx_domain_exit(VX_LD_EXIT | VX_LD_MEMORY);
    }
    vx_close(&memory);

    void (*attach)(const struct vx_startup *, const struct vx_ld *) = (void (*)(
        const struct vx_startup *, const struct vx_ld *))(uintptr_t)load_symbol_of("vx_ld_attach");
    if (attach)
        attach(start, &table);
    load_initialize(root);

    void (*entry)(const struct vx_startup *) =
        (void (*)(const struct vx_startup *))(uintptr_t)(root->base + root->elf.entry);
    entry(start);
    vx_domain_exit(97); // a program does not return
}
