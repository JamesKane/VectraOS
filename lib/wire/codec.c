// SPDX-License-Identifier: BSD-2-Clause
// Encoding and strict decoding (system §3.2). Both walk the type depth first in
// declaration order: an object's inline part is followed by what its fields point
// to, each 8-aligned, and handles are numbered in the order the walk meets them.
// Each out-of-line object takes its own bytes of the message, so the work is
// linear in the message's size; the depth is the type's, which has no cycles.
#include <rt/string.h>
#include <wire/wire.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

#define PRESENT UINT64_MAX
#define HANDLE_PRESENT UINT32_MAX

static uint64_t load(const void *p, uint32_t size)
{
    uint64_t value = 0;
    memcpy(&value, p, size); // little-endian on every target
    return value;
}

static void store64(void *p, uint64_t value)
{
    memcpy(p, &value, sizeof value);
}

static size_t round8(size_t n)
{
    return (n + 7) & ~(size_t)7;
}

static bool enum_has(const struct wire_type *t, uint64_t value)
{
    for (uint32_t i = 0; i < t->count; i++) {
        if (t->values[i] == value)
            return true;
    }
    return false;
}

// Strict: shortest forms only, no surrogates, nothing above U+10FFFF.
static bool utf8(const uint8_t *s, size_t n)
{
    for (size_t i = 0; i < n;) {
        uint8_t c = s[i];
        if (c < 0x80) {
            i++;
            continue;
        }
        size_t more = c >= 0xc2 && c <= 0xdf ? 1 : (c & 0xf0) == 0xe0 ? 2 : 3;
        if (c < 0xc2 || c > 0xf4 || n - i <= more)
            return false;
        uint8_t low = c == 0xe0 ? 0xa0 : c == 0xf0 ? 0x90 : 0x80;
        uint8_t high = c == 0xed ? 0x9f : c == 0xf4 ? 0x8f : 0xbf;
        if (s[i + 1] < low || s[i + 1] > high)
            return false;
        for (size_t k = 2; k <= more; k++) {
            if ((s[i + k] & 0xc0) != 0x80)
                return false;
        }
        i += more + 1;
    }
    return true;
}

const struct wire_type wire_type_bool = {.cls = WIRE_T_BOOL, .size = 1};
const struct wire_type wire_type_int8 = {.cls = WIRE_T_INT, .size = 1};
const struct wire_type wire_type_int16 = {.cls = WIRE_T_INT, .size = 2};
const struct wire_type wire_type_int32 = {.cls = WIRE_T_INT, .size = 4};
const struct wire_type wire_type_int64 = {.cls = WIRE_T_INT, .size = 8};
const struct wire_type wire_type_string = {.cls = WIRE_T_STRING, .size = 16};
const struct wire_type wire_type_string_optional = {
    .cls = WIRE_T_STRING, .optional = true, .size = 16};
const struct wire_type wire_type_bytes = {.cls = WIRE_T_BYTES, .size = 16};
const struct wire_type wire_type_bytes_optional = {
    .cls = WIRE_T_BYTES, .optional = true, .size = 16};
const struct wire_type wire_type_handle = {.cls = WIRE_T_HANDLE, .size = 4};
const struct wire_type wire_type_handle_optional = {
    .cls = WIRE_T_HANDLE, .optional = true, .size = 4};

// ---- handles ----

struct wire_handle wire_put(struct wire_handles *set, struct handle h)
{
    if (!h.value)
        return (struct wire_handle){};
    if (set->count == WIRE_HANDLES) {
        vx_close(&h);
        return (struct wire_handle){UINT32_MAX};
    }
    set->handle[set->count] = h;
    return (struct wire_handle){++set->count};
}

struct handle wire_take(struct wire_handles *set, struct wire_handle field)
{
    struct handle h = {};
    if (field.slot && field.slot <= set->count) {
        h = set->handle[field.slot - 1];
        set->handle[field.slot - 1].value = 0;
    }
    return h;
}

void wire_handles_close(struct wire_handles *set)
{
    for (uint32_t i = 0; i < set->count; i++) {
        if (set->handle[i].value)
            vx_close(&set->handle[i]);
    }
    set->count = 0;
}

// ---- encoding ----

struct encoder {
    struct wire_message *m;
    struct wire_handles *from;
    size_t used; // of the message
};

// Takes the next out-of-line object, zeroed: padding is zero by construction.
static enum wire_error reserve(struct encoder *e, size_t size, size_t *at)
{
    size_t room = e->m->capacity < WIRE_MAX ? e->m->capacity : WIRE_MAX;
    if (size > WIRE_MAX || round8(size) > room - e->used)
        return WIRE_BAD_SIZE;
    *at = e->used;
    memset(e->m->data + e->used, 0, round8(size));
    e->used += round8(size);
    return WIRE_OK;
}

static enum wire_error put(struct encoder *e, const struct wire_type *t, size_t at,
                           const uint8_t *value)
{
    uint8_t *out = e->m->data + at;
    switch (t->cls) {
    case WIRE_T_INT:
        memcpy(out, value, t->size);
        return WIRE_OK;
    case WIRE_T_BOOL:
    case WIRE_T_ENUM:
    case WIRE_T_BITS: {
        uint64_t v = load(value, t->size);
        if (t->cls == WIRE_T_BOOL   ? v > 1
            : t->cls == WIRE_T_BITS ? (v & ~t->values[0]) != 0
                                    : !enum_has(t, v))
            return WIRE_BAD_VALUE;
        memcpy(out, value, t->size);
        return WIRE_OK;
    }
    case WIRE_T_STRING:
    case WIRE_T_BYTES:
    case WIRE_T_VECTOR: {
        uint64_t count = load(value, 8);
        const uint8_t *data = (const uint8_t *)(uintptr_t)load(value + 8, 8);
        if (!data && count)
            return WIRE_BAD_COUNT;
        if (!data && t->optional)
            return WIRE_OK;
        uint32_t each = t->cls == WIRE_T_VECTOR ? t->of[0]->size : 1;
        if (count > WIRE_MAX / each)
            return WIRE_BAD_SIZE;
        if (t->cls == WIRE_T_STRING && !utf8(data, count))
            return WIRE_BAD_UTF8;
        store64(out, count);
        store64(out + 8, PRESENT);
        size_t region;
        enum wire_error error = reserve(e, count * each, &region);
        if (error)
            return error;
        if (t->cls != WIRE_T_VECTOR) {
            if (count)
                memcpy(e->m->data + region, data, count);
            return WIRE_OK;
        }
        for (size_t i = 0; i < count && !error; i++)
            error = put(e, t->of[0], region + i * each, data + i * each);
        return error;
    }
    case WIRE_T_HANDLE: {
        struct wire_handle field = {(uint32_t)load(value, 4)};
        if (!field.slot)
            return t->optional ? WIRE_OK : WIRE_BAD_MARKER;
        struct handle h = e->from ? wire_take(e->from, field) : (struct handle){};
        if (!h.value || e->m->handles.count == WIRE_HANDLES) {
            if (h.value)
                vx_close(&h);
            return WIRE_BAD_HANDLES;
        }
        wire_put(&e->m->handles, h);
        uint32_t marker = HANDLE_PRESENT;
        memcpy(out, &marker, sizeof marker);
        return WIRE_OK;
    }
    case WIRE_T_STRUCT: {
        enum wire_error error = WIRE_OK;
        for (uint32_t i = 0; i < t->count && !error; i++)
            error =
                put(e, t->fields[i].type, at + t->fields[i].offset, value + t->fields[i].offset);
        return error;
    }
    case WIRE_T_UNION: {
        uint64_t tag = load(value, 8);
        if (!tag || tag > t->count)
            return WIRE_BAD_TAG;
        store64(out, tag);
        store64(out + 8, PRESENT);
        const struct wire_type *body = t->of[tag - 1];
        if (!body)
            return WIRE_OK;
        const uint8_t *data = (const uint8_t *)(uintptr_t)load(value + 8, 8);
        if (!data)
            return WIRE_BAD_MARKER;
        size_t region;
        enum wire_error error = reserve(e, body->size, &region);
        return error ? error : put(e, body, region, data);
    }
    case WIRE_T_BOXED: {
        const uint8_t *data = (const uint8_t *)(uintptr_t)load(value, 8);
        if (!data)
            return WIRE_OK;
        store64(out, PRESENT);
        size_t region;
        enum wire_error error = reserve(e, t->of[0]->size, &region);
        return error ? error : put(e, t->of[0], region, data);
    }
    }
    return WIRE_BAD_VALUE;
}

static void put_header(struct wire_message *m, const struct wire_header *header)
{
    struct wire_header h = *header;
    h.marker = WIRE_MARKER;
    memcpy(m->data, &h, sizeof h);
}

enum wire_error wire_encode(struct wire_message *m, const struct wire_header *header,
                            const struct wire_type *body, const void *value,
                            struct wire_handles *from)
{
    struct encoder e = {.m = m, .from = from, .used = WIRE_HEADER};
    wire_handles_close(&m->handles);
    m->size = 0;
    enum wire_error error = m->capacity < WIRE_HEADER ? WIRE_BAD_SIZE : WIRE_OK;
    if (!error && body) {
        size_t at;
        error = reserve(&e, body->size, &at);
        if (!error)
            error = put(&e, body, at, value);
    }
    if (!error && header->kind == WIRE_EVENT && m->handles.count)
        error = WIRE_BAD_HANDLES;
    if (error) {
        wire_handles_close(&m->handles);
        if (from)
            wire_handles_close(from);
        return error;
    }
    put_header(m, header);
    m->size = e.used;
    return WIRE_OK;
}

enum wire_error wire_encode_error(struct wire_message *m, uint32_t txid, uint64_t ordinal,
                                  int32_t code)
{
    wire_handles_close(&m->handles);
    m->size = 0;
    if (m->capacity < WIRE_HEADER + 8)
        return WIRE_BAD_SIZE;
    if (!code)
        return WIRE_BAD_VALUE;
    put_header(m,
               &(struct wire_header){
                   .txid = txid, .kind = WIRE_REPLY, .flags = WIRE_FLAG_ERROR, .ordinal = ordinal});
    store64(m->data + WIRE_HEADER, (uint32_t)code);
    m->size = WIRE_HEADER + 8;
    return WIRE_OK;
}

// The bytes a value's fields point to, each object padded as reserve does.
static size_t beyond(const struct wire_type *t, const uint8_t *value)
{
    size_t size = 0;
    switch (t->cls) {
    case WIRE_T_STRING:
    case WIRE_T_BYTES:
    case WIRE_T_VECTOR: {
        uint64_t count = load(value, 8);
        const uint8_t *data = (const uint8_t *)(uintptr_t)load(value + 8, 8);
        if (!data)
            return 0;
        uint32_t each = t->cls == WIRE_T_VECTOR ? t->of[0]->size : 1;
        size = round8(count * each);
        if (t->cls == WIRE_T_VECTOR) {
            for (size_t i = 0; i < count; i++)
                size += beyond(t->of[0], data + i * each);
        }
        return size;
    }
    case WIRE_T_STRUCT:
        for (uint32_t i = 0; i < t->count; i++)
            size += beyond(t->fields[i].type, value + t->fields[i].offset);
        return size;
    case WIRE_T_UNION: {
        uint64_t tag = load(value, 8);
        const struct wire_type *body = tag && tag <= t->count ? t->of[tag - 1] : nullptr;
        const uint8_t *data = (const uint8_t *)(uintptr_t)load(value + 8, 8);
        return body && data ? round8(body->size) + beyond(body, data) : 0;
    }
    case WIRE_T_BOXED: {
        const uint8_t *data = (const uint8_t *)(uintptr_t)load(value, 8);
        return data ? round8(t->of[0]->size) + beyond(t->of[0], data) : 0;
    }
    default:
        return 0;
    }
}

size_t wire_body_size(const struct wire_type *body, const void *value)
{
    return body ? round8(body->size) + beyond(body, value) : 0;
}

// ---- decoding ----

struct decoder {
    uint8_t *data;
    size_t size, used;
    uint32_t handles, taken;
};

static bool zero(const uint8_t *p, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        if (p[i])
            return false;
    }
    return true;
}

// The next out-of-line object, with its padding checked.
static enum wire_error take(struct decoder *d, size_t size, uint8_t **at)
{
    if (size > d->size - d->used || round8(size) > d->size - d->used)
        return WIRE_BAD_SIZE;
    *at = d->data + d->used;
    if (!zero(*at + size, round8(size) - size))
        return WIRE_BAD_PADDING;
    d->used += round8(size);
    return WIRE_OK;
}

static enum wire_error walk(struct decoder *d, const struct wire_type *t, uint8_t *at)
{
    switch (t->cls) {
    case WIRE_T_INT:
        return WIRE_OK;
    case WIRE_T_BOOL:
        return *at <= 1 ? WIRE_OK : WIRE_BAD_VALUE;
    case WIRE_T_ENUM:
        return enum_has(t, load(at, t->size)) ? WIRE_OK : WIRE_BAD_VALUE;
    case WIRE_T_BITS:
        return load(at, t->size) & ~t->values[0] ? WIRE_BAD_VALUE : WIRE_OK;
    case WIRE_T_STRING:
    case WIRE_T_BYTES:
    case WIRE_T_VECTOR: {
        uint64_t count = load(at, 8), presence = load(at + 8, 8);
        if (presence != PRESENT) {
            if (presence || !t->optional)
                return WIRE_BAD_MARKER;
            return count ? WIRE_BAD_COUNT : WIRE_OK; // the marker is a null pointer
        }
        uint32_t each = t->cls == WIRE_T_VECTOR ? t->of[0]->size : 1;
        if (count > (d->size - d->used) / each)
            return WIRE_BAD_COUNT;
        uint8_t *data;
        enum wire_error error = take(d, count * each, &data);
        if (error)
            return error;
        store64(at + 8, (uintptr_t)data);
        if (t->cls == WIRE_T_STRING)
            return utf8(data, count) ? WIRE_OK : WIRE_BAD_UTF8;
        if (t->cls == WIRE_T_BYTES || t->of[0]->cls == WIRE_T_INT)
            return WIRE_OK;
        for (size_t i = 0; i < count && !error; i++)
            error = walk(d, t->of[0], data + i * each);
        return error;
    }
    case WIRE_T_HANDLE: {
        uint32_t marker = (uint32_t)load(at, 4);
        if (marker != HANDLE_PRESENT)
            return marker || !t->optional ? WIRE_BAD_MARKER : WIRE_OK;
        if (d->taken == d->handles)
            return WIRE_BAD_HANDLES;
        uint32_t slot = ++d->taken;
        memcpy(at, &slot, sizeof slot);
        return WIRE_OK;
    }
    case WIRE_T_STRUCT: {
        enum wire_error error = WIRE_OK;
        uint32_t end = 0;
        for (uint32_t i = 0; i < t->count && !error; i++) {
            const struct wire_field *f = &t->fields[i];
            if (!zero(at + end, f->offset - end))
                return WIRE_BAD_PADDING;
            end = f->offset + f->type->size;
            error = walk(d, f->type, at + f->offset);
        }
        if (!error && !zero(at + end, t->size - end))
            return WIRE_BAD_PADDING;
        return error;
    }
    case WIRE_T_UNION: {
        uint64_t tag = load(at, 8);
        if (!tag || tag > t->count)
            return WIRE_BAD_TAG;
        if (load(at + 8, 8) != PRESENT)
            return WIRE_BAD_MARKER;
        const struct wire_type *body = t->of[tag - 1];
        uint8_t *data;
        enum wire_error error = take(d, body ? body->size : 0, &data);
        if (error)
            return error;
        store64(at + 8, (uintptr_t)data);
        return body ? walk(d, body, data) : WIRE_OK;
    }
    case WIRE_T_BOXED: {
        uint64_t presence = load(at, 8);
        if (presence != PRESENT)
            return presence ? WIRE_BAD_MARKER : WIRE_OK;
        uint8_t *data;
        enum wire_error error = take(d, t->of[0]->size, &data);
        if (error)
            return error;
        store64(at, (uintptr_t)data);
        return walk(d, t->of[0], data);
    }
    }
    return WIRE_BAD_VALUE;
}

enum wire_error wire_decode_header(const struct wire_message *m, struct wire_header *header)
{
    *header = (struct wire_header){};
    if (m->size < WIRE_HEADER || m->size > WIRE_MAX || m->size % 8 || (uintptr_t)m->data % 8)
        return WIRE_BAD_SIZE;
    memcpy(header, m->data, sizeof *header);
    if (header->marker != WIRE_MARKER || header->kind < WIRE_REQUEST || header->kind > WIRE_EVENT)
        return WIRE_BAD_HEADER;
    if (header->flags && (header->flags != WIRE_FLAG_ERROR || header->kind != WIRE_REPLY))
        return WIRE_BAD_HEADER;
    if (header->kind == WIRE_EVENT && (header->txid || m->handles.count))
        return WIRE_BAD_HEADER;
    return WIRE_OK;
}

enum wire_error wire_decode_body(struct wire_message *m, const struct wire_type *body, void **value)
{
    struct wire_header header;
    enum wire_error error = wire_decode_header(m, &header);
    *value = nullptr;
    if (error)
        return error;
    struct decoder d = {
        .data = m->data, .size = m->size, .used = WIRE_HEADER, .handles = m->handles.count};
    if (body) {
        uint8_t *at;
        error = take(&d, body->size, &at);
        if (!error)
            error = walk(&d, body, at);
        if (!error)
            *value = at;
    }
    if (!error && d.used != d.size)
        error = WIRE_BAD_TRAILING;
    if (!error && d.taken != d.handles)
        error = WIRE_BAD_HANDLES;
    if (error)
        *value = nullptr;
    return error;
}

enum wire_error wire_decode_error(const struct wire_message *m, const struct wire_type *errors,
                                  int32_t *code)
{
    *code = 0;
    if (m->size != WIRE_HEADER + 8)
        return m->size < WIRE_HEADER + 8 ? WIRE_BAD_SIZE : WIRE_BAD_TRAILING;
    if (m->handles.count)
        return WIRE_BAD_HANDLES;
    if (load(m->data + WIRE_HEADER + 4, 4))
        return WIRE_BAD_PADDING;
    int32_t value = (int32_t)load(m->data + WIRE_HEADER, 4);
    if (value > 0) {
        if (!errors || !enum_has(errors, (uint32_t)value))
            return WIRE_BAD_VALUE;
    } else {
        switch (-(int64_t)value) {
#define VX_STATUS(number, name) case number:
#include <abi/abi.def>
#undef VX_STATUS
            if (value)
                break;
            [[fallthrough]];
        default:
            return WIRE_BAD_VALUE;
        }
    }
    *code = value;
    return WIRE_OK;
}

const char *wire_error_text(enum wire_error error)
{
    static const char *const text[] = {
        "ok",      "bad size",  "bad header", "nonzero padding", "bad marker",    "bad count",
        "bad tag", "bad value", "bad UTF-8",  "bad handles",     "trailing bytes"};
    return (unsigned)error < sizeof text / sizeof *text ? text[error] : "?";
}
