// SPDX-License-Identifier: BSD-2-Clause
// Program entry, the startup block and the panic hooks.
#include <rt/panic.h>
#include <rt/string.h>
#include "internal.h"

static const struct vx_startup *startup;

static const void *at(uint32_t offset)
{
    return (const char *)startup + offset;
}

struct handle vx_startup_handle(enum vx_startup_type type)
{
    const struct vx_startup_handle *h = at(startup->handle_offset);
    for (uint32_t i = 0; i < startup->handle_count; i++) {
        if ((h[i].info & 0xffff) == type)
            return (struct handle){h[i].handle};
    }
    return (struct handle){};
}

struct handle vx_self(void)
{
    return vx_startup_handle(VX_START_SELF);
}

const char *vx_arg(unsigned i)
{
    if (i >= startup->arg_count)
        return nullptr;
    const char *s = at(startup->arg_offset);
    while (i--)
        s += strlen(s) + 1;
    return s;
}

struct line {
    size_t length;
    char text[VX_LOG_TEXT];
};

static void collect(void *ctx, const char *text, size_t n)
{
    struct line *line = ctx;
    for (size_t i = 0; i < n && line->length < sizeof line->text; i++)
        line->text[line->length++] = text[i];
}

void vx_print(const char *fmt, ...)
{
    struct line line = {};
    va_list ap;
    va_start(ap, fmt);
    vx_format(collect, &line, fmt, ap);
    va_end(ap);
    vx_log_write(1, line.text, line.length);
}

void panic_write(const char *text, size_t n)
{
    vx_log_write(0, text, n < VX_LOG_TEXT ? n : VX_LOG_TEXT);
}

void panic_halt(void)
{
    vx_domain_exit(99);
}

// The kernel leaves the stack 16-byte aligned, where a C function on amd64
// expects it as after a call.
#if defined(__x86_64__)
[[gnu::force_align_arg_pointer]]
#endif
[[noreturn, gnu::section(".text.entry")]] void _start(const struct vx_startup *start);

void _start(const struct vx_startup *start)
{
    startup = start;
    if (start->magic != VX_STARTUP_MAGIC || start->version != VX_STARTUP_VERSION)
        vx_domain_exit(98);
    if (!urt_threads_init(start))
        panic("no memory for the first thread");
    vx_domain_exit((uint64_t)vx_main());
}
