// SPDX-License-Identifier: BSD-2-Clause
#include <pushwire/pushwire.h>
#include <rt/string.h>

bool push_program_valid(const char *s, size_t n)
{
    if (!n || n > PUSH_PROGRAM_MAX || s[0] == '.')
        return false;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'))
            return false;
    }
    return true;
}

enum push_kind push_kind_of(const char *name)
{
    if (!strcmp(name, "warm/kernel"))
        return PUSH_KERNEL;
    if (!strcmp(name, "warm/bootfs"))
        return PUSH_BOOTFS;
    if (!strcmp(name, "warm/cmdline"))
        return PUSH_CMDLINE;
    static const struct {
        const char *head;
        size_t n;
        enum push_kind kind;
    } dirs[] = {{"bin/", 4, PUSH_BIN}, {"lib/", 4, PUSH_LIB}, {"manifests/", 10, PUSH_MANIFEST}};
    for (unsigned i = 0; i < 3; i++) {
        size_t n = strlen(name);
        if (n > dirs[i].n && n < PUSH_NAME_MAX && !strncmp(name, dirs[i].head, dirs[i].n) &&
            push_program_valid(name + dirs[i].n, n - dirs[i].n))
            return dirs[i].kind;
    }
    return PUSH_BAD;
}

static int hex(char c)
{
    return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

bool push_item_parse(const char *word, struct push_item *out)
{
    *out = (struct push_item){};
    size_t n = 0;
    while (word[n] && word[n] != ':')
        n++;
    if (!word[n] || n >= PUSH_NAME_MAX)
        return false;
    memcpy(out->name, word, n);
    if (push_kind_of(out->name) == PUSH_BAD)
        return false;
    const char *p = word + n + 1;
    uint64_t size = 0;
    size_t digits = 0;
    for (; *p >= '0' && *p <= '9'; p++, digits++) {
        size = size * 10 + (uint64_t)(*p - '0');
        if (size > PUSH_ITEM_MAX)
            return false;
    }
    if (!digits || !size || *p++ != ':')
        return false;
    for (unsigned i = 0; i < 32; i++, p += 2) {
        int high = hex(p[0]), low = high < 0 ? -1 : hex(p[1]);
        if (low < 0)
            return false;
        out->sha256[i] = (uint8_t)(high << 4 | low);
    }
    out->size = size;
    return !*p;
}

size_t push_item_format(const struct push_item *it, char *out, size_t capacity)
{
    static const char digits[] = "0123456789abcdef";
    size_t name = strlen(it->name), n = 0;
    char size[24];
    size_t s = 0;
    for (uint64_t v = it->size; v || !s; v /= 10)
        size[s++] = (char)('0' + v % 10);
    if (name + 1 + s + 1 + 64 + 1 > capacity)
        return 0;
    memcpy(out, it->name, name);
    n = name;
    out[n++] = ':';
    while (s)
        out[n++] = size[--s];
    out[n++] = ':';
    for (unsigned i = 0; i < 32; i++) {
        out[n++] = digits[it->sha256[i] >> 4];
        out[n++] = digits[it->sha256[i] & 15];
    }
    out[n] = '\0';
    return n;
}

bool push_stamp_find(const uint8_t *image, size_t n, char out[17])
{
    // namesz 9, descsz, type 1, "VectraOS", then arch, variant, compiler, stamp.
    static const uint8_t name[12] = {'V', 'e', 'c', 't', 'r', 'a', 'O', 'S'};
    for (size_t at = 0; at + 24 <= n; at += 4) {
        if (image[at] != 9 || image[at + 1] || image[at + 2] || image[at + 3] ||
            image[at + 8] != 1 || image[at + 9] || image[at + 10] || image[at + 11] ||
            memcmp(image + at + 12, name, 12))
            continue;
        uint32_t size = (uint32_t)image[at + 4] | (uint32_t)image[at + 5] << 8 |
                        (uint32_t)image[at + 6] << 16 | (uint32_t)image[at + 7] << 24;
        if (size > n - at - 24)
            continue;
        const uint8_t *desc = image + at + 24;
        size_t skip = 0, strings = 0;
        while (skip < size && strings < 3)
            strings += !desc[skip++];
        if (strings != 3 || size - skip < 17 || desc[skip + 16])
            continue;
        bool ok = true;
        for (unsigned i = 0; i < 16; i++)
            ok &= hex((char)desc[skip + i]) >= 0;
        if (!ok)
            continue;
        memcpy(out, desc + skip, 17);
        return true;
    }
    return false;
}
