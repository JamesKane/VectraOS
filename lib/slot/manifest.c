// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <sha256/sha256.h>
#include <slot/slot.h>

#include "le.h"

#define MANIFEST_MAGIC 0x464D5856 // "VXMF"
#define MANIFEST_VERSION 1
#define HEADER 64
#define ENTRY 64

bool manifest_decode(const uint8_t *b, size_t n, struct manifest *out)
{
    if (!b || n < HEADER + 4)
        return false;
    if (get32(b) != MANIFEST_MAGIC || get16(b + 4) != MANIFEST_VERSION)
        return false;
    uint16_t arch = get16(b + 6);
    uint32_t size = get32(b + 8), count = get32(b + 12);
    if ((arch != MANIFEST_ARM64 && arch != MANIFEST_AMD64) || count > MANIFEST_FILES_MAX ||
        size != HEADER + count * ENTRY + 4 || size > n)
        return false;
    if (get32(b + size - 4) != slot_crc32(b, size - 4))
        return false;

    memset(out, 0, sizeof *out);
    out->arch = (enum manifest_arch)arch;
    out->build = get64(b + 16);
    memcpy(out->commit, b + 24, 40);
    out->count = count;
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *e = b + HEADER + i * ENTRY;
        struct manifest_file *f = &out->file[i];
        if (e[0] == 0 || e[MANIFEST_NAME - 1] != 0)
            return false;
        memcpy(f->name, e, MANIFEST_NAME);
        f->size = get64(e + 24);
        memcpy(f->sha256, e + 32, 32);
        for (uint32_t j = 0; j < i; j++) {
            if (strncmp(out->file[j].name, f->name, MANIFEST_NAME) == 0) // up to the NUL
                return false;
        }
    }
    return true;
}

size_t manifest_encode(const struct manifest *m, uint8_t *out, size_t cap)
{
    if (m->count > MANIFEST_FILES_MAX)
        return 0;
    size_t size = HEADER + m->count * ENTRY + 4;
    if (cap < size)
        return 0;
    memset(out, 0, size);
    put32(out, MANIFEST_MAGIC);
    put16(out + 4, MANIFEST_VERSION);
    put16(out + 6, (uint16_t)m->arch);
    put32(out + 8, (uint32_t)size);
    put32(out + 12, m->count);
    put64(out + 16, m->build);
    memcpy(out + 24, m->commit, strnlen(m->commit, 40));
    for (uint32_t i = 0; i < m->count; i++) {
        uint8_t *e = out + HEADER + i * ENTRY;
        size_t len = strnlen(m->file[i].name, MANIFEST_NAME);
        if (len == 0 || len >= MANIFEST_NAME)
            return 0;
        memcpy(e, m->file[i].name, len);
        put64(e + 24, m->file[i].size);
        memcpy(e + 32, m->file[i].sha256, 32);
    }
    put32(out + size - 4, slot_crc32(out, size - 4));
    return size;
}

const struct manifest_file *manifest_find(const struct manifest *m, const char *name)
{
    size_t len = strnlen(name, MANIFEST_NAME);
    for (uint32_t i = 0; i < m->count; i++) {
        if (len < MANIFEST_NAME && memcmp(m->file[i].name, name, len + 1) == 0)
            return &m->file[i];
    }
    return nullptr;
}

bool manifest_check(const struct manifest_file *f, const void *data, size_t n)
{
    if (n != f->size)
        return false;
    struct sha256 s;
    uint8_t digest[32];
    sha256_init(&s);
    sha256_update(&s, data, n);
    sha256_final(&s, digest);
    return memcmp(digest, f->sha256, sizeof digest) == 0;
}
