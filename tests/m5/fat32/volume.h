// SPDX-License-Identifier: BSD-2-Clause
// A boot volume from lib/image, read through a list of patched bytes so that
// each case starts from the same disk without copying it. Shared by the test and
// the fuzzer.
#pragma once
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fat32/fat32.h>
#include <image/image.h>

#define BLOCK 512
#define PART_FIRST 2048
#define PATCHES 8192

enum {
    A_BOOT,
    A_KERNEL,
    A_BOOTFS,
    A_CMDLINE,
    A_MANIFEST,
    B_KERNEL,
    NODE_0,
    NODE_1,
    LOADER_BOOT,
    LOADER_OLD,
    LOADER_NEW,
    LONG_NAME,
    ABSENT,
    WANTED,
};

static const struct fat32_want wanted[WANTED] = {
    {"vectra/a/boot.efi"},         {"vectra/a/kernel.elf"},   {"vectra/a/bootfs.img"},
    {"vectra/a/cmdline"},          {"vectra/a/manifest"},     {"VECTRA/B/KERNEL.ELF"},
    {"vectra/node/trust.0"},       {"vectra/node/trust.1"},   {"EFI/vectra/BOOTAA64.EFI"},
    {"EFI/vectra/LOADER.OLD"},     {"EFI/vectra/LOADER.NEW"}, {"vectra/store/a-rather-long-name"},
    {"vectra/a/not-on-this-disk"},
};

struct volume {
    uint8_t *image; // as made
    uint64_t part_blocks;
    uint32_t reserved, fat_blocks;
    size_t patches;
    struct {
        uint64_t at; // byte of the disk
        uint8_t value;
    } patch[PATCHES];
    uint64_t reads, fail_at;       // read number fail_at fails; 0 for none
    struct fat32_scratch *scratch; // on the heap, so that the sanitizer sees its ends
};

static uint32_t le32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static const struct {
    const char *path;
    size_t size;
} made[] = {
    {"EFI/BOOT/BOOTAA64.EFI", 3000},
    {"EFI/vectra/BOOTAA64.EFI", 4096},
    {"EFI/vectra/LOADER.OLD", 4096},
    {"EFI/vectra/LOADER.NEW", 4096},
    {"vectra/a/boot.efi", 5000},
    {"vectra/a/kernel.elf", 100000},
    {"vectra/a/bootfs.img", 300000},
    {"vectra/a/cmdline", 4096},
    {"vectra/a/manifest", 4096},
    {"vectra/b/kernel.elf", 100000},
    {"vectra/node/trust.0", 65536},
    {"vectra/node/trust.1", 65536},
    {"vectra/store/a-rather-long-name", 1},
    {"vectra/other", 2048}, // nothing wants it
    {"vectra/empty", 0},
    {"x/y/z/deep", 10},
};
#define MADE (sizeof made / sizeof *made)

// Each file's bytes are its own, so that an extent can be told to be its file's.
static uint8_t byte_of(size_t file, size_t at)
{
    return (uint8_t)(file * 37 + at * 7 + (at >> 8));
}

static void volume_make(struct volume *v)
{
    static struct image_file files[MADE];
    for (size_t i = 0; i < MADE; i++) {
        uint8_t *data = malloc(made[i].size + 1);
        for (size_t k = 0; k < made[i].size; k++)
            data[k] = byte_of(i, k);
        files[i] = (struct image_file){.path = made[i].path, .data = data, .size = made[i].size};
    }
    v->image = malloc(IMAGE_SIZE);
    v->scratch = malloc(sizeof *v->scratch);
    const uint8_t *const record[2] = {nullptr, nullptr};
    if (!v->image || !v->scratch || image_write(v->image, files, MADE, record))
        abort();
    for (size_t i = 0; i < MADE; i++)
        free((void *)files[i].data);
    const uint8_t *entry = v->image + 2 * (size_t)BLOCK;
    v->part_blocks = le32(entry + 40) - le32(entry + 32) + 1;
    const uint8_t *boot = v->image + PART_FIRST * (size_t)BLOCK;
    v->reserved = (uint32_t)boot[14] | (uint32_t)boot[15] << 8;
    v->fat_blocks = le32(boot + 36);
}

static bool volume_read(void *ctx, uint64_t block, uint32_t count, void *out)
{
    struct volume *v = ctx;
    if (++v->reads == v->fail_at)
        return false;
    if (block >= IMAGE_SIZE / BLOCK || count > IMAGE_SIZE / BLOCK - block)
        return false;
    uint64_t first = block * BLOCK, length = (uint64_t)count * BLOCK;
    memcpy(out, v->image + first, length);
    for (size_t i = 0; i < v->patches; i++) {
        if (v->patch[i].at - first < length)
            ((uint8_t *)out)[v->patch[i].at - first] = v->patch[i].value;
    }
    return true;
}

static enum fat32_error volume_map(struct volume *v, struct fat32_map *map)
{
    const struct fat32_disk disk = {volume_read, v, BLOCK, PART_FIRST, v->part_blocks};
    v->reads = 0;
    return fat32_map_build(&disk, wanted, WANTED, v->scratch, map);
}

// What must hold of any map that was built, whatever the volume held: extents
// cover their file, lie in the partition past the reserved sectors and one FAT,
// and share no block.
static bool map_sound(const struct volume *v, const struct fat32_map *m)
{
    for (uint32_t i = 0; i < m->count; i++) {
        const struct fat32_file *f = &m->file[i];
        uint64_t blocks = 0;
        if (f->extents > FAT32_EXTENTS_MAX || (!f->present && f->extents))
            return false;
        for (uint32_t x = 0; x < f->extents; x++) {
            const struct fat32_extent *e = &f->extent[x];
            blocks += e->count;
            if (!e->count || e->block <= PART_FIRST ||
                e->block + e->count > PART_FIRST + v->part_blocks)
                return false;
            for (uint32_t j = 0; j <= i; j++) {
                const struct fat32_file *g = &m->file[j];
                for (uint32_t y = 0; y < (j == i ? x : g->extents); y++) {
                    if (e->block < g->extent[y].block + g->extent[y].count &&
                        g->extent[y].block < e->block + e->count)
                        return false;
                }
            }
        }
        if (blocks < fat32_blocks(f, BLOCK))
            return false;
        uint64_t block;
        uint32_t run;
        for (uint32_t at = 0; at < fat32_blocks(f, BLOCK); at += run) {
            if (!fat32_locate(f, BLOCK, at, &block, &run) || !run)
                return false;
        }
        if (fat32_locate(f, BLOCK, fat32_blocks(f, BLOCK), &block, &run))
            return false;
    }
    return true;
}
