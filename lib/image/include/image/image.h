// SPDX-License-Identifier: BSD-2-Clause
// The disk image: GPT with the ESP, a FAT32 partition, and the slot record's
// partition (M00-1 §3.8, platform §3.2). Equal inputs give equal bytes.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum { IMAGE_SIZE = 96 << 20, IMAGE_FILES = 256 };

struct image_file {
    const char *path; // "EFI/BOOT/BOOTAA64.EFI"
    const uint8_t *data;
    size_t size;
    // The file's size on the disk, zeros after `size` bytes of data; 0 for
    // `size` itself (M05-3 §2: what the OS writes never changes size).
    size_t capacity;
    // The entries of all files so marked lie in one block of one directory, as
    // update-loader needs of the loader's three (M05-3 §3.5).
    bool together;
};

// image is IMAGE_SIZE bytes. record[i] is the sector of the slot record's copy i,
// or nullptr to leave it empty. Returns nullptr, or why the file set is refused,
// in which case nothing was written.
const char *image_write(uint8_t *image, const struct image_file *files, size_t count,
                        const uint8_t *const record[2]);

// ---- a test ESP ----

enum {
    IMAGE_SLOT_FILES = 5, // boot.efi, kernel.elf, bootfs.img, cmdline, manifest
    IMAGE_ESP_FILES = 1 + 3 + 2 * IMAGE_SLOT_FILES + 6 + 6,
};

struct image_bytes {
    const uint8_t *data;
    size_t size;
};

struct image_esp {
    bool arm64;
    // Every file exactly as long as its contents and none that the running
    // system would write, as M1's images were.
    bool exact;
    // An installed machine's capacities (M05-3 §2), for a real ESP: more than a
    // test image holds, so only a tree of files is made of it.
    bool installed;
    struct image_bytes loader;
    struct image_bytes slot[2][IMAGE_SLOT_FILES]; // in the order named above
};

// The ESP's files for a test image: with the capacities of M05-3 §2, the
// loader's three files in EFI/vectra, and the node and store pairs empty. Returns
// how many of `out` it filled. The data is the caller's, not copied.
size_t image_esp(const struct image_esp *esp, struct image_file out[IMAGE_ESP_FILES]);
