// SPDX-License-Identifier: BSD-2-Clause
// The first user process (kernel §3.12): it starts the launcher, the first
// service, and holds it. When the launcher ends, so does the system.
#include <bootstart/bootstart.h>
#include <rt/format.h>
#include <rt/panic.h>

static char line[VX_LOG_TEXT];
static size_t length;

static void collect(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    for (size_t i = 0; i < n && length < sizeof line; i++)
        line[length++] = text[i];
}

[[gnu::format(printf, 1, 2)]] static void say(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    length = 0;
    vx_format(collect, nullptr, fmt, ap);
    va_end(ap);
    vx_log_write(1, line, length);
}

void panic_write(const char *text, size_t n)
{
    vx_log_write(0, text, n < VX_LOG_TEXT ? n : VX_LOG_TEXT);
}

void panic_halt(void)
{
    vx_domain_exit(99);
}

#if defined(__x86_64__)
[[gnu::force_align_arg_pointer]]
#endif
[[noreturn, gnu::section(".text.entry")]] void _start(const struct vx_start *start);

void _start(const struct vx_start *start)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    say("userboot: up on %llu cores", (unsigned long long)support->cores);
    uint64_t code;
    const char *why;
    struct handle node_files = {start->node_files};
    enum vx_status status = bootstart_launcher(
        (struct handle){start->self_domain}, (struct handle){start->boot_image},
        (struct handle){start->log}, &node_files, (struct handle){start->boot_facts},
        (struct handle){start->panic_record}, &code, &why);
    if (status != VX_OK)
        say("userboot: the launcher: %s answered %u", why, status);
    vx_domain_exit(code);
}
