// SPDX-License-Identifier: BSD-2-Clause
// The map of M05-3 §2: built from lib/image's volumes, then from the same
// volumes damaged one way at a time and at random.
#include <rt/test.h>

#include "volume.h"

static struct volume v;
static struct fat32_map good, map; // of the volume as made, and of the case

static void set(uint64_t at, uint8_t value)
{
    for (size_t i = 0; i < v.patches; i++) {
        if (v.patch[i].at == at) {
            v.patch[i].value = value;
            return;
        }
    }
    CHECK(v.patches < PATCHES);
    if (v.patches < PATCHES)
        v.patch[v.patches++] = (typeof(v.patch[0])){at, value};
}

static uint8_t get(uint64_t at)
{
    for (size_t i = 0; i < v.patches; i++) {
        if (v.patch[i].at == at)
            return v.patch[i].value;
    }
    return v.image[at];
}

static void set16(uint64_t at, uint32_t value)
{
    set(at, (uint8_t)value);
    set(at + 1, (uint8_t)(value >> 8));
}

static void set32(uint64_t at, uint32_t value)
{
    set16(at, value);
    set16(at + 2, value >> 16);
}

#define BOOT_AT (PART_FIRST * (uint64_t)BLOCK)

static uint64_t fat_at(unsigned copy, uint32_t cluster)
{
    return BOOT_AT + (v.reserved + (uint64_t)copy * v.fat_blocks) * BLOCK + 4 * (uint64_t)cluster;
}

static uint64_t data_block(void)
{
    return PART_FIRST + v.reserved + 2 * (uint64_t)v.fat_blocks;
}

static uint32_t clusters(void)
{
    return (uint32_t)(v.part_blocks - v.reserved - 2 * v.fat_blocks);
}

static uint32_t fat(uint32_t cluster)
{
    uint32_t x = 0;
    for (int i = 0; i < 4; i++)
        x |= (uint32_t)get(fat_at(0, cluster) + (uint64_t)i) << (8 * i);
    return x;
}

static void link(uint32_t cluster, uint32_t next) // in both FATs
{
    set32(fat_at(0, cluster), next);
    set32(fat_at(1, cluster), next);
}

static uint32_t first_of(int file) // of the volume as made
{
    return (uint32_t)(good.file[file].extent[0].block - data_block()) + 2;
}

static uint32_t length_of(int file)
{
    return good.file[file].extent[0].count;
}

static uint64_t entry_at(int file)
{
    return good.file[file].dir_block * BLOCK + good.file[file].dir_offset;
}

static void point(int file, uint32_t cluster)
{
    set16(entry_at(file) + 20, cluster >> 16);
    set16(entry_at(file) + 26, cluster);
}

// The case so far gives `want`; then the volume is as made again.
#define GIVES(want)                                                                                \
    do {                                                                                           \
        enum fat32_error got_ = volume_map(&v, &map);                                              \
        if (got_ != (want))                                                                        \
            fprintf(stderr, "  got: %s\n", fat32_error_text(got_));                                \
        CHECK(got_ == (want));                                                                     \
        static const struct fat32_map none;                                                        \
        CHECK(got_ == FAT32_OK ? map_sound(&v, &map) : !memcmp(&map, &none, sizeof map));          \
        v.patches = 0;                                                                             \
    } while (0)

// The file's bytes through the map, against what it was made with.
static bool holds(const struct fat32_map *m, int file, const char *path)
{
    const struct fat32_file *f = &m->file[file];
    size_t made_as = 0;
    while (made_as < MADE && strcmp(made[made_as].path, path))
        made_as++;
    if (made_as == MADE || !f->present || f->capacity != made[made_as].size)
        return false;
    for (size_t at = 0; at < f->capacity; at++) {
        uint64_t block;
        uint32_t run;
        uint8_t data[BLOCK];
        if (!fat32_locate(f, BLOCK, (uint32_t)(at / BLOCK), &block, &run) ||
            !volume_read(&v, block, 1, data) || data[at % BLOCK] != byte_of(made_as, at))
            return false;
    }
    return true;
}

// The ESP that vx makes: every file the running system writes is in the map at
// its capacity, and the loader's three can be rotated.
static void test_vx_image(bool arm64)
{
    static uint8_t contents[5 << 20];
    static const size_t sizes[IMAGE_SLOT_FILES] = {20000, 400000, 5 << 20, 8, 388};
    struct image_esp esp = {.arm64 = arm64, .loader = {contents, 60000}};
    for (int s = 0; s < 2; s++) {
        for (size_t i = 0; i < IMAGE_SLOT_FILES; i++)
            esp.slot[s][i] = (struct image_bytes){contents, sizes[i]};
    }
    static struct image_file files[IMAGE_ESP_FILES];
    size_t n = image_esp(&esp, files);
    CHECK(n == IMAGE_ESP_FILES);
    const uint8_t *const record[2] = {nullptr, nullptr};
    CHECK(!image_write(v.image, files, n, record));

    // All but the fallback path, which nothing writes.
    static struct fat32_want want[IMAGE_ESP_FILES - 1];
    uint32_t boot = 0, old = 0, new_ = 0;
    for (uint32_t i = 0; i + 1 < n; i++) {
        const char *path = files[i + 1].path;
        want[i].path = path;
        if (!strncmp(path, "EFI/vectra/BOOT", 15))
            boot = i;
        else if (!strcmp(path, "EFI/vectra/LOADER.OLD"))
            old = i;
        else if (!strcmp(path, "EFI/vectra/LOADER.NEW"))
            new_ = i;
    }
    const struct fat32_disk disk = {volume_read, &v, BLOCK, PART_FIRST, v.part_blocks};
    CHECK(fat32_map_build(&disk, want, (uint32_t)n - 1, v.scratch, &map) == FAT32_OK);
    CHECK(map_sound(&v, &map));
    for (uint32_t i = 0; i + 1 < n; i++)
        CHECK(map.file[i].present && map.file[i].capacity == files[i + 1].capacity);
    CHECK(fat32_rotatable(&map.file[boot], &map.file[old], &map.file[new_]));
    CHECK(map.file[boot].capacity == 256 << 10);
}

static void test_whole(void)
{
    CHECK(volume_map(&v, &good) == FAT32_OK);
    CHECK(map_sound(&v, &good));
    CHECK(good.count == WANTED && good.block_size == BLOCK);
    CHECK(holds(&good, A_BOOT, "vectra/a/boot.efi"));
    CHECK(holds(&good, A_KERNEL, "vectra/a/kernel.elf"));
    CHECK(holds(&good, A_BOOTFS, "vectra/a/bootfs.img"));
    CHECK(holds(&good, B_KERNEL, "vectra/b/kernel.elf"));
    CHECK(holds(&good, NODE_1, "vectra/node/trust.1"));
    CHECK(holds(&good, LOADER_BOOT, "EFI/vectra/BOOTAA64.EFI"));
    CHECK(holds(&good, LONG_NAME, "vectra/store/a-rather-long-name"));
    CHECK(!good.file[ABSENT].present && !good.file[ABSENT].extents);
    CHECK(good.file[A_BOOTFS].extents == 1 && good.file[A_BOOTFS].extent[0].count == 586);
    // The directory entry is where the map says.
    CHECK(!memcmp(v.image + entry_at(LOADER_OLD), "LOADER  OLD", 11));

    // Every read failing, one at a time, until the map needs no more.
    uint64_t at = 1;
    for (; at < 100000; at++) {
        v.fail_at = at;
        enum fat32_error e = volume_map(&v, &map);
        if (e == FAT32_OK)
            break;
        CHECK(e == FAT32_IO && !map.count);
    }
    CHECK(at > 10 && at < 100000);
    v.fail_at = 0;

    // Names: 8.3 aliases, any case; a directory is not a file.
    static const struct fat32_want other[] = {
        {"Vectra/Store/A-RATH~1"}, {"vectra/a"}, {"vectra/a/boot.efi/x"}, {"vectra/empty"}};
    const struct fat32_disk disk = {volume_read, &v, BLOCK, PART_FIRST, v.part_blocks};
    CHECK(fat32_map_build(&disk, other, 4, v.scratch, &map) == FAT32_OK);
    CHECK(map.file[0].present &&
          map.file[0].extent[0].block == good.file[LONG_NAME].extent[0].block);
    CHECK(!map.file[1].present && !map.file[2].present);
    CHECK(map.file[3].present && !map.file[3].capacity && !map.file[3].extents);
    const struct fat32_want twice[] = {{"vectra/other"}, {"VECTRA/other"}};
    CHECK(fat32_map_build(&disk, twice, 2, v.scratch, &map) == FAT32_CROSS_LINK);
    CHECK(fat32_map_build(&disk, other, 0, v.scratch, &map) == FAT32_OK);
    CHECK(fat32_map_build(&disk, other, FAT32_FILES_MAX + 1, v.scratch, &map) ==
          FAT32_BAD_ARGUMENT);
}

static void test_volume(void)
{
    set(BOOT_AT + 510, 0);
    GIVES(FAT32_NOT_FAT32);
    set16(BOOT_AT + 11, 0);
    GIVES(FAT32_NOT_FAT32);
    set16(BOOT_AT + 11, 4096);
    GIVES(FAT32_SECTOR_SIZE);
    set(BOOT_AT + 13, 0);
    GIVES(FAT32_NOT_FAT32);
    set(BOOT_AT + 13, 3);
    GIVES(FAT32_NOT_FAT32);
    set(BOOT_AT + 13, 128); // too few clusters for FAT32
    GIVES(FAT32_NOT_FAT32);
    set16(BOOT_AT + 14, 0);
    GIVES(FAT32_NOT_FAT32);
    set(BOOT_AT + 16, 0);
    GIVES(FAT32_NOT_FAT32);
    set(BOOT_AT + 16, 3);
    GIVES(FAT32_NOT_FAT32);
    set16(BOOT_AT + 17, 512); // a FAT16 root
    GIVES(FAT32_NOT_FAT32);
    set16(BOOT_AT + 22, 1);
    GIVES(FAT32_NOT_FAT32);
    set32(BOOT_AT + 32, UINT32_MAX);
    GIVES(FAT32_OUTSIDE);
    set32(BOOT_AT + 32, 100);
    GIVES(FAT32_NOT_FAT32);
    set32(BOOT_AT + 36, 100); // a FAT too small for the volume
    GIVES(FAT32_NOT_FAT32);
    set32(BOOT_AT + 36, UINT32_MAX);
    GIVES(FAT32_NOT_FAT32);
    set16(BOOT_AT + 42, 1);
    GIVES(FAT32_NOT_FAT32);
    set32(BOOT_AT + 44, 0); // the root
    GIVES(FAT32_DIRECTORY);
    set32(BOOT_AT + 44, clusters() + 2);
    GIVES(FAT32_DIRECTORY);

    const struct fat32_disk small = {volume_read, &v, BLOCK, PART_FIRST, v.part_blocks - 1};
    CHECK(fat32_map_build(&small, wanted, WANTED, v.scratch, &map) == FAT32_OUTSIDE);
    const struct fat32_disk wide = {volume_read, &v, 4096, PART_FIRST / 8, v.part_blocks};
    CHECK(fat32_map_build(&wide, wanted, WANTED, v.scratch, &map) != FAT32_OK);
    const struct fat32_disk wraps = {volume_read, &v, BLOCK, UINT64_MAX, 2};
    CHECK(fat32_map_build(&wraps, wanted, WANTED, v.scratch, &map) == FAT32_BAD_ARGUMENT);
}

static void test_chains(void)
{
    uint32_t first = first_of(A_KERNEL), n = length_of(A_KERNEL), last = first + n - 1;
    uint32_t spare = clusters() - 100; // free

    link(first + 3, 0x0FFFFFFF);
    GIVES(FAT32_SHORT_CHAIN);
    link(last, spare);
    link(spare, 0x0FFFFFF8);
    GIVES(FAT32_LONG_CHAIN);
    link(last, first); // a loop at the end
    GIVES(FAT32_LONG_CHAIN);
    link(first + 3, first + 1); // one inside is also too many pieces, sooner
    GIVES(FAT32_EXTENTS);
    link(first + 1, first + 1); // a cluster that follows itself
    GIVES(FAT32_EXTENTS);
    link(first + 3, 0);
    GIVES(FAT32_BAD_CLUSTER);
    link(first + 3, 1);
    GIVES(FAT32_BAD_CLUSTER);
    link(first + 3, 0x0FFFFFF7);
    GIVES(FAT32_BAD_CLUSTER);
    link(first + 3, 0x0FFFFFF0);
    GIVES(FAT32_BAD_CLUSTER);
    link(first + 3, clusters() + 2);
    GIVES(FAT32_BAD_CLUSTER);
    link(last, 0); // the last cluster marked free
    GIVES(FAT32_BAD_CLUSTER);
    link(first + 3, spare); // into a free cluster
    GIVES(FAT32_BAD_CLUSTER);
    // The high four bits of an entry are not part of it.
    link(first + 3, (first + 4) | 0xA0000000);
    GIVES(FAT32_OK);

    point(A_KERNEL, 0);
    GIVES(FAT32_SHORT_CHAIN);
    point(A_KERNEL, 1);
    GIVES(FAT32_BAD_CLUSTER);
    point(A_KERNEL, UINT32_MAX);
    GIVES(FAT32_SHORT_CHAIN);
    set32(entry_at(A_KERNEL) + 28, n * BLOCK + 1);
    GIVES(FAT32_SHORT_CHAIN);
    set32(entry_at(A_KERNEL) + 28, (n - 1) * BLOCK);
    GIVES(FAT32_LONG_CHAIN);
    set32(entry_at(A_KERNEL) + 28, 0);
    GIVES(FAT32_LONG_CHAIN);
    set32(entry_at(A_KERNEL) + 28, UINT32_MAX);
    GIVES(FAT32_SHORT_CHAIN);
}

// Takes away a directory block's end mark, so that its chain is followed on.
static void no_end(uint64_t block)
{
    for (uint64_t i = 0; i < BLOCK; i += 32) {
        if (!get(block * BLOCK + i))
            set(block * BLOCK + i, 0xE5);
    }
}

static void delete_all(uint64_t block)
{
    for (uint64_t i = 0; i < BLOCK; i += 32)
        set(block * BLOCK + i, 0xE5);
}

static void test_cross_links(void)
{
    uint32_t kernel = first_of(A_KERNEL), bootfs = first_of(A_BOOTFS);
    uint32_t n = length_of(A_KERNEL);

    point(B_KERNEL, kernel); // two files of the map, the same chain
    GIVES(FAT32_CROSS_LINK);
    link(first_of(B_KERNEL) + 5, kernel + 6); // and joining part way
    link(kernel + n - 1, 0x0FFFFFFF);
    set32(entry_at(B_KERNEL) + 28, n * BLOCK);
    GIVES(FAT32_CROSS_LINK);

    // A file nobody wants: it starts where a wanted one does, or runs into it.
    static const struct fat32_want other[] = {{"vectra/other"}, {"x/y/z/deep"}};
    struct fat32_map o;
    const struct fat32_disk disk = {volume_read, &v, BLOCK, PART_FIRST, v.part_blocks};
    CHECK(fat32_map_build(&disk, other, 2, v.scratch, &o) == FAT32_OK);
    uint64_t at = o.file[0].dir_block * BLOCK + o.file[0].dir_offset;
    uint32_t its = (uint32_t)(o.file[0].extent[0].block - data_block()) + 2;
    uint32_t deep = (uint32_t)(o.file[1].extent[0].block - data_block()) + 2;
    set16(at + 26, kernel);
    set16(at + 20, kernel >> 16);
    GIVES(FAT32_CROSS_LINK);
    link(its + 1, bootfs + 200);
    GIVES(FAT32_CROSS_LINK);
    link(deep, kernel + n - 1); // three directories down
    GIVES(FAT32_CROSS_LINK);
    // Another file's own damage is not the map's: a chain that stops short.
    link(its + 1, 0);
    GIVES(FAT32_OK);
    link(its + 3, its); // but a loop is not walked for ever
    GIVES(FAT32_LIMIT);

    // A directory in a file's clusters, and a file in a directory's.
    uint32_t dir = (uint32_t)(good.file[A_BOOT].dir_block - data_block()) + 2; // vectra/a
    point(A_CMDLINE, dir);
    set32(entry_at(A_CMDLINE) + 28, BLOCK);
    link(dir, 0x0FFFFFFF);
    GIVES(FAT32_CROSS_LINK);
    uint32_t root = 2;
    link(root, kernel); // the root's chain runs into a file
    no_end(data_block());
    GIVES(FAT32_CROSS_LINK);
    link(dir, dir); // a directory's chain in a circle, with no end mark
    delete_all(good.file[A_BOOT].dir_block);
    GIVES(FAT32_LIMIT);
    link(dir, 0);
    delete_all(good.file[A_BOOT].dir_block);
    GIVES(FAT32_DIRECTORY);
}

static void test_fats(void)
{
    uint32_t kernel = first_of(A_KERNEL);
    set32(fat_at(1, kernel + 2), 0x0FFFFFFF);
    GIVES(FAT32_FATS_DIFFER);
    set32(fat_at(0, kernel + 2), 0x0FFFFFFF);
    GIVES(FAT32_FATS_DIFFER);
    set32(fat_at(1, clusters() - 5), 123); // about no file of the map
    GIVES(FAT32_OK);
    set16(BOOT_AT + 40, 0x81); // the second FAT alone is active
    GIVES(FAT32_OK);
    set16(BOOT_AT + 40, 0x82);
    GIVES(FAT32_NOT_FAT32);

    // A cross link that only the active FAT has.
    static const struct fat32_want other[] = {{"vectra/other"}};
    struct fat32_map o;
    const struct fat32_disk disk = {volume_read, &v, BLOCK, PART_FIRST, v.part_blocks};
    CHECK(fat32_map_build(&disk, other, 1, v.scratch, &o) == FAT32_OK);
    uint32_t its = (uint32_t)(o.file[0].extent[0].block - data_block()) + 2;
    set32(fat_at(1, its), kernel);
    GIVES(FAT32_OK);
    set32(fat_at(1, its), kernel);
    set16(BOOT_AT + 40, 0x81);
    GIVES(FAT32_CROSS_LINK);
}

// Moves cluster `index` of a one-run file to the free cluster `to`.
static void move(int file, uint32_t index, uint32_t to)
{
    uint32_t first = first_of(file);
    uint32_t next = fat(first + index);
    uint32_t before = first + index - 1;
    link(to, next);
    link(before, to);
    link(first + index, 0);
}

static void test_extents(void)
{
    uint32_t spare = clusters() - 1000;

    // Pieces in order and out of order read back as one file.
    move(A_KERNEL, 10, spare);
    move(A_KERNEL, 100, 2 + clusters() - 1);
    CHECK(volume_map(&v, &map) == FAT32_OK && map_sound(&v, &map));
    CHECK(map.file[A_KERNEL].extents == 5);
    CHECK(map.file[A_KERNEL].extent[1].block == data_block() + spare - 2);
    CHECK(map.file[A_KERNEL].extent[1].count == 1);
    v.patches = 0;

    // 64 pieces are held and 65 are not. Each move but the last adds two.
    for (uint32_t i = 0; i < 31; i++)
        move(A_KERNEL, 2 * i + 1, spare + 2 * i);
    move(A_KERNEL, length_of(A_KERNEL) - 1, spare + 100);
    CHECK(volume_map(&v, &map) == FAT32_OK && map_sound(&v, &map));
    CHECK(map.file[A_KERNEL].extents == 64);
    GIVES(FAT32_OK);
    for (uint32_t i = 0; i < 32; i++)
        move(A_KERNEL, 2 * i + 1, spare + 2 * i);
    GIVES(FAT32_EXTENTS);
}

static void test_names_and_limits(void)
{
    uint64_t at = entry_at(LOADER_OLD);
    for (int i = 0; i < 11; i++)
        set(entry_at(LOADER_NEW) + (uint64_t)i, get(at + (uint64_t)i));
    GIVES(FAT32_TWICE);

    // A directory below the third, by pointing the file x/y/z/deep at one.
    static const struct fat32_want deep[] = {{"x/y/z/deep"}};
    struct fat32_map o;
    const struct fat32_disk disk = {volume_read, &v, BLOCK, PART_FIRST, v.part_blocks};
    CHECK(fat32_map_build(&disk, deep, 1, v.scratch, &o) == FAT32_OK && o.file[0].present);
    set(o.file[0].dir_block * BLOCK + o.file[0].dir_offset + 11, 0x10);
    GIVES(FAT32_LIMIT);

    // A root of more entries than are walked, all deleted ones.
    uint32_t spare = clusters() - 1000;
    no_end(data_block());
    link(2, spare);
    for (uint32_t c = 0; c < 300; c++) {
        delete_all(data_block() + spare - 2 + c);
        link(spare + c, c == 299 ? 0x0FFFFFFF : spare + c + 1);
    }
    GIVES(FAT32_LIMIT);
}

static void test_rotate(void)
{
    const struct fat32_file *boot = &good.file[LOADER_BOOT], *old = &good.file[LOADER_OLD],
                            *new_ = &good.file[LOADER_NEW];
    CHECK(fat32_rotatable(boot, old, new_));
    CHECK(!fat32_rotatable(boot, boot, new_));
    CHECK(!fat32_rotatable(boot, old, &good.file[A_CMDLINE])); // another block
    CHECK(!fat32_rotatable(boot, old, &good.file[ABSENT]));

    uint8_t block[BLOCK], before[BLOCK];
    CHECK(volume_read(&v, boot->dir_block, 1, block));
    memcpy(before, block, BLOCK);
    CHECK(!fat32_rotate(block, BLOCK, boot, old, &good.file[A_CMDLINE]));
    CHECK(!memcmp(block, before, BLOCK));
    CHECK(fat32_rotate(block, BLOCK, boot, old, new_));
    size_t changed = 0;
    for (size_t i = 0; i < BLOCK; i++) {
        size_t in_entry = i % 32;
        if (block[i] != before[i]) {
            changed++;
            CHECK(in_entry == 20 || in_entry == 21 || in_entry == 26 || in_entry == 27);
        }
    }
    CHECK(changed);
    for (size_t i = 0; i < BLOCK; i++)
        set(boot->dir_block * BLOCK + i, block[i]);
    CHECK(volume_map(&v, &map) == FAT32_OK && map_sound(&v, &map));
    CHECK(map.file[LOADER_BOOT].extent[0].block == new_->extent[0].block);
    CHECK(map.file[LOADER_OLD].extent[0].block == boot->extent[0].block);
    CHECK(map.file[LOADER_NEW].extent[0].block == old->extent[0].block);
    CHECK(holds(&map, LOADER_OLD, "EFI/vectra/LOADER.OLD") == false);
    v.patches = 0;
}

static uint64_t state = 0x56584653;

static uint32_t next(uint32_t below)
{
    state = state * 6364136223846793005u + 1442695040888963407u;
    return (uint32_t)(state >> 33) % below;
}

// Damage at random in the boot sector, the FATs and the directories: whatever it
// is, the walk ends, stays in its buffers and builds only a sound map.
static void test_random(void)
{
    uint64_t directory[8];
    size_t directories = 0;
    for (uint32_t i = 0; i < WANTED; i++) {
        if (good.file[i].present)
            directory[directories < 8 ? directories++ : next(8)] = good.file[i].dir_block;
    }
    directory[0] = data_block(); // the root
    unsigned built = 0, refused = 0;
    for (int round = 0; round < 4000; round++) {
        unsigned changes = 1 + next(8);
        for (unsigned i = 0; i < changes; i++) {
            uint64_t at;
            switch (next(4)) {
            case 0:
                at = BOOT_AT + next(90);
                break;
            case 1:
                at = fat_at(next(8) == 0, next(1400));
                break;
            default:
                at = directory[next((uint32_t)directories)] * BLOCK + next(BLOCK);
                break;
            }
            // Small values make links that lead somewhere.
            uint8_t value = next(2) ? (uint8_t)next(256) : (uint8_t)next(8);
            if (next(3) == 0)
                value = get(at) ^ (uint8_t)(1u << next(8));
            set(at, value);
        }
        enum fat32_error e = volume_map(&v, &map);
        if (e == FAT32_OK) {
            built++;
            CHECK(map_sound(&v, &map));
        } else {
            refused++;
        }
        v.patches = 0;
    }
    CHECK(built > 100 && refused > 100);
}

int main(void)
{
    volume_make(&v);
    test_whole();
    if (vx_test_failures)
        return TEST_RESULT();
    test_volume();
    test_chains();
    test_cross_links();
    test_fats();
    test_extents();
    test_names_and_limits();
    test_rotate();
    test_random();
    v.patches = 0;
    v.fail_at = 0;
    test_vx_image(true);
    test_vx_image(false);
    free(v.image);
    free(v.scratch);
    return TEST_RESULT();
}
