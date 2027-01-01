// SPDX-License-Identifier: BSD-2-Clause
// The panic record of the boot before, as text for `panic-record` (platform
// §4.2). The layout is the kernel's; every length in it is checked.
#include <abi/abi.h>
#include <rt/format.h>
#include <rt/string.h>
#include "../../kernel/base/include/kbase/panicrec.h"
#include "panictext.h"

struct text {
    char *at;
    size_t n, cap;
};

static void add(struct text *t, const char *bytes, size_t n)
{
    if (n > t->cap - t->n)
        n = t->cap - t->n;
    memcpy(t->at + t->n, bytes, n);
    t->n += n;
}

[[gnu::format(printf, 2, 3)]] static void line(struct text *t, const char *fmt, ...)
{
    char one[VX_LOG_TEXT + 64];
    va_list ap;
    va_start(ap, fmt);
    size_t n = vx_vsnprintf(one, sizeof one, fmt, ap);
    va_end(ap);
    add(t, one, n < sizeof one ? n : sizeof one - 1);
}

static void words(struct text *t, const char *name, const uint8_t *data, size_t n)
{
    add(t, name, strlen(name));
    for (size_t i = 0; i + 8 <= n; i += 8) {
        uint64_t v;
        memcpy(&v, data + i, 8);
        line(t, " %llx", (unsigned long long)v);
    }
    add(t, "\n", 1);
}

size_t panic_text(const uint8_t *record, size_t n, char *out, size_t cap)
{
    struct panic_header h;
    if (n < sizeof h)
        return 0;
    memcpy(&h, record, sizeof h);
    if (h.magic != PANIC_MAGIC || h.version != PANIC_VERSION || h.length < sizeof h || h.length > n)
        return 0;
    struct text t = {out, 0, cap};
    line(&t, "panic %llu on core %u at %llu ns, image %llx\n", (unsigned long long)h.sequence,
         h.core, (unsigned long long)h.time_ns, (unsigned long long)h.image);
    // `length` is of the whole record.
    size_t at = sizeof h, end = h.length;
    while (at <= end && end - at >= sizeof(struct panic_section)) {
        struct panic_section s;
        memcpy(&s, record + at, sizeof s);
        at += sizeof s;
        if (s.length > end - at)
            break;
        const uint8_t *data = record + at;
        if (s.tag == PANIC_MESSAGE) {
            add(&t, (const char *)data, s.length);
            add(&t, "\n", 1);
        } else if (s.tag == PANIC_REGISTERS) {
            words(&t, "pc sp fp", data, s.length);
        } else if (s.tag == PANIC_BACKTRACE) {
            words(&t, "backtrace", data, s.length);
        } else if (s.tag == PANIC_LOG) {
            for (size_t i = 0; i + sizeof(struct vx_log_record) <= s.length;
                 i += sizeof(struct vx_log_record)) {
                struct vx_log_record r;
                memcpy(&r, data + i, sizeof r);
                size_t length = r.length < sizeof r.text ? r.length : sizeof r.text;
                line(&t, "%llu %.*s\n", (unsigned long long)r.time, (int)length, r.text);
            }
        }
        size_t padded = ((size_t)s.length + 7) & ~(size_t)7;
        at = padded > end - at ? end : at + padded;
    }
    return t.n;
}
