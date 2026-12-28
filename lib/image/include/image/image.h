// SPDX-License-Identifier: BSD-2-Clause
// The ESP disk image: GPT with one FAT32 partition (M00-1 §3.8). Equal inputs
// give equal bytes.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum { IMAGE_SIZE = 64 << 20, IMAGE_FILES = 256 };

struct image_file {
    const char *path; // "EFI/BOOT/BOOTAA64.EFI"
    const uint8_t *data;
    size_t size;
};

// image is IMAGE_SIZE bytes. Returns nullptr, or why the file set is refused, in
// which case nothing was written.
const char *image_write(uint8_t *image, const struct image_file *files, size_t count);
