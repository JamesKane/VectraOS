// SPDX-License-Identifier: BSD-2-Clause
#include <bootimg/bootimg.h>
#include <rt/string.h>

#define DATA_ALIGN 4096

static uint32_t get(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void put(uint8_t *p, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static size_t align(size_t v, size_t to)
{
    return (v + to - 1) / to * to;
}

size_t bootimg_write(void *out, size_t cap, const struct bootimg_file *files, size_t count)
{
    if (count > 1024)
        return 0;
    size_t table = 16;
    for (size_t i = 0; i < count; i++) {
        size_t n = strnlen(files[i].name, BOOTIMG_NAME_MAX + 1);
        if (!n || n > BOOTIMG_NAME_MAX || files[i].size > UINT32_MAX / 2)
            return 0;
        table += 12 + align(n, 4);
    }
    size_t end = table;
    for (size_t i = 0; i < count; i++) {
        end = align(end, DATA_ALIGN) + files[i].size;
        if (end > UINT32_MAX / 2)
            return 0;
    }
    if (!out)
        return end;
    if (end > cap)
        return 0;

    uint8_t *b = out;
    memset(b, 0, end);
    put(b, BOOTIMG_MAGIC);
    put(b + 4, (uint32_t)count);
    put(b + 8, (uint32_t)end);
    size_t at = 16, data = table;
    for (size_t i = 0; i < count; i++) {
        size_t n = strlen(files[i].name);
        data = align(data, DATA_ALIGN);
        put(b + at, (uint32_t)n);
        put(b + at + 4, (uint32_t)files[i].size);
        put(b + at + 8, (uint32_t)data);
        memcpy(b + at + 12, files[i].name, n);
        if (files[i].size)
            memcpy(b + data, files[i].data, files[i].size);
        at += 12 + align(n, 4);
        data += files[i].size;
    }
    return end;
}

bool bootimg_entry(const void *image, size_t size, uint32_t i, struct bootimg_entry *out)
{
    const uint8_t *b = image;
    if (size < 16 || get(b) != BOOTIMG_MAGIC || get(b + 8) > size || i >= get(b + 4) ||
        get(b + 4) > 1024)
        return false;
    size_t total = get(b + 8), at = 16;
    for (uint32_t k = 0;; k++) {
        if (at + 12 > total)
            return false;
        uint32_t n = get(b + at), length = get(b + at + 4), data = get(b + at + 8);
        if (!n || n > BOOTIMG_NAME_MAX || align(n, 4) > total - at - 12)
            return false;
        if (k == i) {
            if (data > total || length > total - data)
                return false;
            *out = (struct bootimg_entry){.name = (const char *)b + at + 12,
                                          .name_length = n,
                                          .data = b + data,
                                          .size = length};
            return true;
        }
        at += 12 + align(n, 4);
    }
}

bool bootimg_find(const void *image, size_t size, const char *name, struct bootimg_entry *out)
{
    size_t n = strlen(name);
    for (uint32_t i = 0; bootimg_entry(image, size, i, out); i++) {
        if (out->name_length == n && memcmp(out->name, name, n) == 0)
            return true;
    }
    return false;
}
