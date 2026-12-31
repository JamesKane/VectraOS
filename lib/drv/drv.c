// SPDX-License-Identifier: BSD-2-Clause
#include <drv/drv.h>
#include <rt/string.h>

// The next word of s into out, and what follows it.
static const char *word(const char *s, char *out, size_t size)
{
    size_t n = 0;
    while (*s && *s != ' ' && n + 1 < size)
        out[n++] = *s++;
    out[n] = 0;
    return *s == ' ' ? s + 1 : s;
}

static uint64_t number(const char *s)
{
    uint64_t v = 0;
    while (*s >= '0' && *s <= '9')
        v = v * 10 + (uint64_t)(*s++ - '0');
    return v;
}

static volatile uint8_t *map(struct handle window, uint64_t length, uint32_t access)
{
    uint64_t at = 0;
    if (vx_map(vx_self(), window, 0, length, 0, access, &at) != VX_OK)
        return nullptr;
    return (volatile uint8_t *)(uintptr_t)at;
}

static bool take(struct drv *d, const char *text, struct handle h)
{
    char kind[8], name[8], index[12], length[24];
    text = word(text, kind, sizeof kind);
    text = word(text, name, sizeof name);
    text = word(text, index, sizeof index);
    (void)word(text, length, sizeof length);
    if (!strcmp(kind, "port")) {
        d->port = h;
    } else if (!strcmp(kind, "ping")) {
        d->ping = h;
    } else if (!strcmp(kind, "ready")) {
        d->ready = h;
    } else if (!strcmp(kind, "stream")) {
        struct vx_info_result info;
        if (vx_info(h, &info) != VX_OK)
            return false;
        d->stream = h;
        d->confined = info.a & 1;
    } else if (!strcmp(kind, "irq")) {
        d->line = h;
        d->vectors = (unsigned)number(length);
    } else if (!strcmp(name, "config")) {
        d->config_window = h;
        d->config = map(h, number(length), VX_MAP_READ);
        return d->config;
    } else if (!strncmp(name, "bar", 3) && d->pieces < DRV_PIECES) {
        struct drv_piece *p = &d->piece[d->pieces++];
        *p = (struct drv_piece){.bar = (uint8_t)number(name + 3),
                                .page = (uint32_t)number(index),
                                .length = number(length),
                                .window = h};
        p->at = map(h, p->length, VX_MAP_READ | VX_MAP_WRITE);
        return p->at;
    }
    return true;
}

bool drv_start(struct drv *d)
{
    *d = (struct drv){};
    struct vx_startup_entry e;
    for (unsigned i = 0; vx_startup_entry(i, &e); i++) {
        if (e.type != VX_START_DEVICE)
            continue;
        const char *name = vx_startup_name(e.arg);
        if (!name || !take(d, name, e.handle))
            return false;
    }
    return d->config && d->stream.value && d->line.value;
}

// Nothing may be mapped of window past its length, nor any part made of it, nor
// a panic's writes given for it.
static bool closed(struct handle window, uint64_t length)
{
    uint64_t at = 0;
    struct handle part = {};
    return vx_map(vx_self(), window, length, VX_PAGE_SIZE, 0, VX_MAP_READ, &at) != VX_OK &&
           vx_map(vx_self(), window, 0, length + VX_PAGE_SIZE, 0, VX_MAP_READ, &at) != VX_OK &&
           vx_window_create(window, 0, VX_PAGE_SIZE, 1, &part) != VX_OK &&
           vx_quiesce_register(window, nullptr, 0) != VX_OK;
}

// Only a lease makes a window, a line or a stream (kernel §3.7): h is none, and
// serves as none.
static bool no_lease(struct handle h)
{
    struct vx_info_result info;
    if (vx_info(h, &info) == VX_OK && info.kind == VX_KIND_LEASE)
        return false;
    struct handle out = {};
    const struct vx_dma_identity other = {};
    struct vx_vector vector;
    return vx_stream_create(h, &other, &out) != VX_OK && vx_line_wired(h, 1, 0, &out) != VX_OK &&
           vx_line_message(h, 0, false, 1, &vector, &out) != VX_OK &&
           vx_stream_exclude(h, 0, nullptr, 0) != VX_OK;
}

bool drv_confined(const struct drv *d)
{
    uint64_t at = 0;
    // Config space is read-only: a driver does not move its own BARs.
    bool ok = closed(d->config_window, VX_PAGE_SIZE) &&
              vx_map(vx_self(), d->config_window, 0, VX_PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE,
                     &at) != VX_OK;
    for (unsigned i = 0; i < d->pieces; i++)
        ok = ok && closed(d->piece[i].window, d->piece[i].length);
    struct vx_startup_entry e;
    for (unsigned i = 0; vx_startup_entry(i, &e); i++)
        ok = ok && (!e.handle.value || no_lease(e.handle));
    // No vector past its own.
    return ok && vx_line_ack(d->line, UINT64_C(1) << d->vectors) != VX_OK;
}

volatile void *drv_bar(const struct drv *d, unsigned bar, uint64_t offset, uint64_t length)
{
    for (unsigned i = 0; i < d->pieces; i++) {
        const struct drv_piece *p = &d->piece[i];
        uint64_t start = (uint64_t)p->page * VX_PAGE_SIZE;
        if (p->bar == bar && offset >= start && offset - start <= p->length &&
            length <= p->length - (offset - start))
            return p->at + (offset - start);
    }
    return nullptr;
}

enum vx_status drv_page(struct drv *d, uint32_t access, struct drv_page *out)
{
    *out = (struct drv_page){};
    uint64_t at = 0, count = 0;
    struct vx_segment segment = {};
    enum vx_status status = vx_mem_create(1, VX_MEM_EAGER, 0, &out->memory);
    if (status == VX_OK)
        status =
            vx_map(vx_self(), out->memory, 0, VX_PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE, &at);
    if (status == VX_OK)
        status = vx_stream_attach(d->stream, out->memory, 0, 1, access, &segment, &count);
    out->at = (uint8_t *)(uintptr_t)at;
    out->address = segment.address;
    return status;
}
