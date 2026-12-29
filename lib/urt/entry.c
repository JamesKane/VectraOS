// SPDX-License-Identifier: BSD-2-Clause
// Program entry, the startup block and the panic hooks.
#include <rt/panic.h>
#include <rt/string.h>
#include "internal.h"

static const struct vx_startup *startup;
const struct vx_ld *urt_ld;

static struct vx_status_page *status; // null: nobody reads one

struct vx_status_page *urt_status_page(void)
{
    return status;
}

static const void *at(uint32_t offset)
{
    return (const char *)startup + offset;
}

bool vx_startup_entry(unsigned i, struct vx_startup_entry *out)
{
    if (i >= startup->handle_count)
        return false;
    const struct vx_startup_handle *h =
        (const struct vx_startup_handle *)at(startup->handle_offset) + i;
    *out = (struct vx_startup_entry){
        (enum vx_startup_type)(h->info & 0xffff), (uint16_t)(h->info >> 16), h->flags, {h->handle}};
    return true;
}

static const char *nth(uint32_t offset, uint32_t count, unsigned i)
{
    if (i >= count)
        return nullptr;
    const char *s = at(offset);
    while (i--)
        s += strlen(s) + 1;
    return s;
}

const char *vx_startup_name(unsigned i)
{
    return nth(startup->name_offset, startup->name_count, i);
}

const char *vx_cwd(void)
{
    const char *cwd = startup->cwd ? vx_startup_name(startup->cwd - 1) : nullptr;
    return cwd ? cwd : "/";
}

bool vx_startup_sealed(void)
{
    return startup->flags & VX_STARTUP_SEALED;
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
    return nth(startup->arg_offset, startup->arg_count, i);
}

static void say_last(const char *message, size_t n)
{
    if (!status)
        return;
    n = n < VX_EXIT_MESSAGE_MAX ? n : VX_EXIT_MESSAGE_MAX;
    memcpy(status->message, message, n);
    status->message[n] = '\0';
    status->length = (uint32_t)n;
}

void vx_exit_message(const char *message)
{
    say_last(message, strlen(message));
}

void vx_exits(uint64_t code, const char *message)
{
    vx_exit_message(message);
    vx_domain_exit(code);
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

VX_EXPORT void panic_write(const char *text, size_t n)
{
    // The first of a panic is why the program ends.
    if (status && !status->length)
        say_last(text, n);
    vx_log_write(0, text, n < VX_LOG_TEXT ? n : VX_LOG_TEXT);
}

VX_EXPORT void panic_halt(void)
{
    vx_domain_exit(99);
}

static void take(const struct vx_startup *start)
{
    startup = start;
    if (start->magic != VX_STARTUP_MAGIC || start->version != VX_STARTUP_VERSION)
        vx_domain_exit(98);
    // Mapped now, not when the program may have no memory left to do it with.
    struct handle page = vx_startup_handle(VX_START_STATUS);
    uint64_t at = 0;
    if (page.value && vx_map(vx_self(), page, 0, PAGE, 0, VX_MAP_READ | VX_MAP_WRITE, &at) == VX_OK)
        status = (struct vx_status_page *)(uintptr_t)at;
}

void vx_ld_attach(const struct vx_startup *start, const struct vx_ld *ld)
{
    if (ld->stamp != VX_LOADER_STAMP)
        panic("ld and the C runtime are not of one build");
    take(start);
    urt_ld = ld;
}

void urt_start(const struct vx_startup *start, int (*main_fn)(void))
{
    // In a dynamic program ld has done both.
    if (!urt_ld) {
        take(start);
        if (!urt_threads_init(start))
            panic("no memory for the first thread");
    }
    vx_domain_exit((uint64_t)main_fn());
}
