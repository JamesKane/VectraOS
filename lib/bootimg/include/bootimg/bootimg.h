// SPDX-License-Identifier: BSD-2-Clause
// The boot-image format (kernel §3.12): a small read-only set of named files.
// Built by vx (bootfs) and by the boot stage (the node files); read by the
// kernel, userboot and bootfs.
//
// Little-endian. Header: magic, entry count, total size, zero. Then per entry:
// name length, data length, data offset, and the name, padded to 4. Data
// follows, each file at a multiple of 4096 so that it can be mapped.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define BOOTIMG_MAGIC 0xA56D3FF9u
#define BOOTIMG_NAME_MAX 63

struct bootimg_file {
    const char *name;
    const void *data;
    size_t size;
};

// Writes files into out and returns the bytes used, or 0 if they do not fit in
// cap or a name is bad. With out null only the size is returned.
size_t bootimg_write(void *out, size_t cap, const struct bootimg_file *files, size_t count);

// Entry i of an image, checked against its size. Returns false past the last
// entry or on a damaged image. The name is not NUL-terminated.
struct bootimg_entry {
    const char *name;
    uint32_t name_length;
    const uint8_t *data;
    uint32_t size;
};

bool bootimg_entry(const void *image, size_t size, uint32_t i, struct bootimg_entry *out);
bool bootimg_find(const void *image, size_t size, const char *name, struct bootimg_entry *out);
