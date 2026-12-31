// SPDX-License-Identifier: BSD-2-Clause
// The disk image: GPT with the ESP, a FAT32 partition, and the slot record's
// partition (M00-1 §3.8, platform §3.2). Equal inputs give equal bytes.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum { IMAGE_SIZE = 64 << 20, IMAGE_FILES = 256 };

struct image_file {
    const char *path; // "EFI/BOOT/BOOTAA64.EFI"
    const uint8_t *data;
    size_t size;
};

// image is IMAGE_SIZE bytes. record[i] is the sector of the slot record's copy i,
// or nullptr to leave it empty. Returns nullptr, or why the file set is refused,
// in which case nothing was written.
const char *image_write(uint8_t *image, const struct image_file *files, size_t count,
                        const uint8_t *const record[2]);
