// SPDX-License-Identifier: BSD-2-Clause
// The map of M05-3 §2: for each file the running system may write, where its
// data lies on the disk. The volume is read through a function the caller gives
// and is not trusted. Nothing here writes, and nothing is allocated. The FAT32
// format is Microsoft's "FAT: General Overview of On-Disk Format" 1.03.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define FAT32_FILES_MAX 32
#define FAT32_EXTENTS_MAX 64
#define FAT32_ENTRIES_MAX 4096 // directory slots read, in the whole volume
#define FAT32_DEPTH_MAX 3      // directories below the root
#define FAT32_BLOCK_MAX 4096

// Reads `count` blocks from block `block` of the disk. False is an I/O error.
typedef bool (*fat32_read_fn)(void *ctx, uint64_t block, uint32_t count, void *out);

struct fat32_disk {
    fat32_read_fn read;
    void *ctx;
    uint32_t block_size;  // as the disk session reports: 512 to 4096
    uint64_t part_first;  // the ESP's first block, from the GPT
    uint64_t part_blocks; // and its length
};

struct fat32_want {
    const char *path; // "vectra/a/kernel.elf": ASCII, any case, long or 8.3 names
};

struct fat32_extent {
    uint64_t block; // of the disk
    uint32_t count; // in blocks
};

struct fat32_file {
    bool present;      // the volume has it; if not, the rest is zero
    uint32_t capacity; // the file's size in bytes, which never changes
    uint32_t extents;
    struct fat32_extent extent[FAT32_EXTENTS_MAX]; // in file order, whole clusters
    uint64_t dir_block;                            // the block holding its directory entry
    uint32_t dir_offset;                           // and the entry's offset in it
};

struct fat32_map {
    uint32_t block_size;
    uint32_t count; // as many as wanted, in the same order
    struct fat32_file file[FAT32_FILES_MAX];
};

// Working memory for fat32_map_build, about 33 KiB. Its contents mean nothing
// before or after.
struct fat32_scratch {
    uint8_t fat[FAT32_BLOCK_MAX];
    uint8_t dir[FAT32_BLOCK_MAX];
    struct {
        uint32_t first, count, file;
    } range[FAT32_FILES_MAX * FAT32_EXTENTS_MAX];
};

enum fat32_error {
    FAT32_OK,
    FAT32_BAD_ARGUMENT, // too many files, an empty path, an unusable disk
    FAT32_IO,
    FAT32_NOT_FAT32,   // the boot sector is not a FAT32 volume's
    FAT32_SECTOR_SIZE, // its sectors are not the disk's blocks
    FAT32_OUTSIDE,     // the volume does not lie inside the partition
    FAT32_SHORT_CHAIN, // fewer clusters than the size needs
    FAT32_LONG_CHAIN,  // more, or a loop
    FAT32_BAD_CLUSTER, // outside the volume, free or marked bad
    FAT32_CROSS_LINK,  // one cluster in two places
    FAT32_EXTENTS,     // a file in too many pieces
    FAT32_FATS_DIFFER, // the two FATs disagree about a file of the map
    FAT32_DIRECTORY,   // a directory that cannot be read through
    FAT32_TWICE,       // two entries answer to one wanted path
    FAT32_LIMIT,       // more directory entries or depth than are walked
};

// A short text for each, for `status`.
const char *fat32_error_text(enum fat32_error e);

// Parses the volume and builds the map of the wanted files. A file that is not
// there is marked absent, which is not an error. On any error the map is all
// zeros: nothing may be written.
enum fat32_error fat32_map_build(const struct fat32_disk *disk, const struct fat32_want *want,
                                 uint32_t count, struct fat32_scratch *scratch,
                                 struct fat32_map *out);

// The blocks a file's capacity reaches into.
uint32_t fat32_blocks(const struct fat32_file *f, uint32_t block_size);

// Where block `index` of the file is, and how many blocks from there lie
// together. False past the capacity.
bool fat32_locate(const struct fat32_file *f, uint32_t block_size, uint32_t index, uint64_t *block,
                  uint32_t *run);

// The loader's three files (§3.5): all present, of one capacity, not empty, with
// their entries in one block.
bool fat32_rotatable(const struct fat32_file *boot, const struct fat32_file *old,
                     const struct fat32_file *new_);

// §3.5 step 3, on the directory block the three share: `boot` takes new's chain,
// `old` takes boot's and `new` takes old's. Only the first-cluster fields change.
// False, with nothing changed, if they are not rotatable.
bool fat32_rotate(uint8_t *dir_block, uint32_t block_size, const struct fat32_file *boot,
                  const struct fat32_file *old, const struct fat32_file *new_);
