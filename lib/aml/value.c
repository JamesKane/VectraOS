// SPDX-License-Identifier: BSD-2-Clause
// Values: copies and the implicit conversions (ACPI §19.3.5).
#include "internal.h"

uint64_t width_mask(const struct aml *a)
{
    return a->width == 4 ? UINT32_MAX : UINT64_MAX;
}

enum aml_error value_bytes(struct aml *a, struct arena *r, enum aml_type type, uint32_t length,
                           struct aml_value *out)
{
    (void)a;
    if (length > AML_BYTES_MAX)
        return AML_LIMIT;
    uint8_t *p = arena_take(r, (size_t)length + 1);
    if (!p)
        return AML_LIMIT;
    *out = (struct aml_value){.type = type, .length = length, .u.bytes = p};
    return AML_OK;
}

enum aml_error value_copy(struct aml *a, struct arena *r, const struct aml_value *v,
                          struct aml_value *out, unsigned depth)
{
    struct aml_value copy = *v;
    switch (v->type) {
    case AML_STRING:
    case AML_BUFFER: {
        enum aml_error error = value_bytes(a, r, v->type, v->length, &copy);
        if (error != AML_OK)
            return error;
        memcpy(copy.u.bytes, v->u.bytes, v->length);
        break;
    }
    case AML_PACKAGE: {
        if (depth >= AML_VALUE_NESTING)
            return AML_LIMIT;
        copy.u.elements = arena_take(r, (size_t)v->length * sizeof *v);
        if (!copy.u.elements)
            return AML_LIMIT;
        for (uint32_t i = 0; i < v->length; i++) {
            enum aml_error error =
                value_copy(a, r, &v->u.elements[i], &copy.u.elements[i], depth + 1);
            if (error != AML_OK)
                return error;
        }
        break;
    }
    case AML_REFERENCE:
        if (r == &a->keep && v->frame)
            return AML_UNSUPPORTED;
        break;
    case AML_OBJECT:
        if (r == &a->keep && v->u.node->frame)
            return AML_UNSUPPORTED;
        break;
    case AML_PATH: {
        size_t size = sizeof *v->u.path + 4u * v->u.path->count;
        struct aml_path *p = arena_take(r, size);
        if (!p)
            return AML_LIMIT;
        memcpy(p, v->u.path, size);
        copy.u.path = p;
        break;
    }
    default:
        break;
    }
    *out = copy;
    return AML_OK;
}

static int hex(uint8_t c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

enum aml_error value_integer(struct aml *a, const struct aml_value *v, uint64_t *out)
{
    uint64_t n = 0;
    switch (v->type) {
    case AML_INTEGER:
        n = v->u.integer;
        break;
    case AML_BUFFER:
        for (uint32_t i = 0; i < v->length && i < a->width; i++)
            n |= (uint64_t)v->u.bytes[i] << 8 * i;
        break;
    case AML_STRING:
        for (uint32_t i = 0; i < v->length && i < 2 * a->width; i++) {
            int d = hex(v->u.bytes[i]);
            if (d < 0)
                break;
            n = n << 4 | (unsigned)d;
        }
        break;
    default:
        return AML_UNSUPPORTED;
    }
    *out = n & width_mask(a);
    return AML_OK;
}

enum aml_error value_convert(struct aml *a, const struct aml_value *v, enum aml_type type,
                             struct aml_value *out)
{
    static const char digit[] = "0123456789ABCDEF";
    if (v->type == type) {
        *out = *v;
        return AML_OK;
    }
    if (type == AML_INTEGER) {
        uint64_t n;
        enum aml_error error = value_integer(a, v, &n);
        *out = integer(n);
        return error;
    }
    struct aml_value made;
    enum aml_error error;
    if (type == AML_BUFFER) {
        if (v->type == AML_INTEGER) {
            error = value_bytes(a, &a->temp, AML_BUFFER, a->width, &made);
            if (error != AML_OK)
                return error;
            for (unsigned i = 0; i < a->width; i++)
                made.u.bytes[i] = (uint8_t)(v->u.integer >> 8 * i);
        } else if (v->type == AML_STRING) {
            // With its zero.
            uint32_t n = v->length ? v->length + 1 : 0;
            error = value_bytes(a, &a->temp, AML_BUFFER, n, &made);
            if (error != AML_OK)
                return error;
            memcpy(made.u.bytes, v->u.bytes, v->length);
        } else {
            return AML_UNSUPPORTED;
        }
        *out = made;
        return AML_OK;
    }
    if (type != AML_STRING)
        return AML_UNSUPPORTED;
    if (v->type == AML_INTEGER) {
        error = value_bytes(a, &a->temp, AML_STRING, 2 * a->width, &made);
        if (error != AML_OK)
            return error;
        for (unsigned i = 0; i < 2 * a->width; i++)
            made.u.bytes[i] = (uint8_t)digit[v->u.integer >> 4 * (2 * a->width - 1 - i) & 15];
    } else if (v->type == AML_BUFFER) {
        // Two digits a byte, spaces between.
        if (v->length > AML_BYTES_MAX / 3)
            return AML_LIMIT;
        error = value_bytes(a, &a->temp, AML_STRING, v->length ? 3 * v->length - 1 : 0, &made);
        if (error != AML_OK)
            return error;
        for (uint32_t i = 0; i < v->length; i++) {
            made.u.bytes[3 * i] = (uint8_t)digit[v->u.bytes[i] >> 4];
            made.u.bytes[3 * i + 1] = (uint8_t)digit[v->u.bytes[i] & 15];
            if (i + 1 < v->length)
                made.u.bytes[3 * i + 2] = ' ';
        }
    } else {
        return AML_UNSUPPORTED;
    }
    *out = made;
    return AML_OK;
}

// width bits from bit of from, into to's first (width + 7) / 8 bytes.
void bits_read(const uint8_t *from, uint64_t bit, uint32_t width, uint8_t *to)
{
    memset(to, 0, (width + 7) / 8);
    for (uint32_t i = 0; i < width; i++) {
        uint64_t s = bit + i;
        if (from[s / 8] >> s % 8 & 1)
            to[i / 8] |= (uint8_t)(1u << i % 8);
    }
}

// width bits at bit of to, from from's length bytes, zero past them.
void bits_write(uint8_t *to, uint64_t bit, uint32_t width, const uint8_t *from, uint32_t length)
{
    for (uint32_t i = 0; i < width; i++) {
        uint64_t d = bit + i;
        bool set = i / 8 < length && from[i / 8] >> i % 8 & 1;
        to[d / 8] = (uint8_t)((to[d / 8] & ~(1u << d % 8)) | (unsigned)set << d % 8);
    }
}
