// SPDX-License-Identifier: BSD-2-Clause
// What goes on the ESP of a test image (platform §3.1, M05-3 §2). Used by vx and
// by the test of lib/fat32, so that the map is tried on the disk vx makes.
#include <image/image.h>

#define KIB 1024

static const char *const slot_path[2][IMAGE_SLOT_FILES] = {
    {"vectra/a/boot.efi", "vectra/a/kernel.elf", "vectra/a/bootfs.img", "vectra/a/cmdline",
     "vectra/a/manifest"},
    {"vectra/b/boot.efi", "vectra/b/kernel.elf", "vectra/b/bootfs.img", "vectra/b/cmdline",
     "vectra/b/manifest"},
};

// A test image's units: a file's capacity is the larger slot's contents, rounded
// up, and at least one.
static const size_t slot_unit[IMAGE_SLOT_FILES] = {256 * KIB, 256 * KIB, 4096 * KIB, 4 * KIB,
                                                   4 * KIB};
enum { LOADER_UNIT = 256 * KIB, NODE_CAPACITY = 4 * KIB };

// An installed machine's (M05-3 §2).
static const size_t slot_installed[IMAGE_SLOT_FILES] = {2048 * KIB, 6144 * KIB, 90112 * KIB,
                                                        4 * KIB, 4 * KIB};
enum { LOADER_INSTALLED = 1024 * KIB, NODE_INSTALLED = 64 * KIB };

// The node files are M05-1 §3.4's. The store's hold the grants, the lock flag
// and the install records (platform §3.1).
static const char *const written[] = {
    "vectra/node/key.0",     "vectra/node/key.1",       "vectra/node/trust.0",
    "vectra/node/trust.1",   "vectra/node/net.0",       "vectra/node/net.1",
    "vectra/store/grants.0", "vectra/store/grants.1",   "vectra/store/lock.0",
    "vectra/store/lock.1",   "vectra/store/installs.0", "vectra/store/installs.1",
};
static_assert(1 + 3 + 2 * IMAGE_SLOT_FILES + sizeof written / sizeof *written == IMAGE_ESP_FILES);

static size_t round_up(size_t size, size_t unit)
{
    return size ? (size + unit - 1) / unit * unit : unit;
}

size_t image_esp(const struct image_esp *esp, struct image_file out[IMAGE_ESP_FILES])
{
    size_t n = 0;
    const struct image_bytes *loader = &esp->loader;
    // What firmware starts with no boot entry. update-loader does not touch it.
    out[n++] = (struct image_file){
        .path = esp->arm64 ? "EFI/BOOT/BOOTAA64.EFI" : "EFI/BOOT/BOOTX64.EFI",
        .data = loader->data,
        .size = loader->size,
    };
    for (size_t i = 0; i < IMAGE_SLOT_FILES; i++) {
        size_t a = esp->slot[0][i].size, b = esp->slot[1][i].size;
        size_t capacity = esp->exact       ? 0
                          : esp->installed ? slot_installed[i]
                                           : round_up(a > b ? a : b, slot_unit[i]);
        for (int s = 0; s < 2; s++)
            out[n++] = (struct image_file){.path = slot_path[s][i],
                                           .data = esp->slot[s][i].data,
                                           .size = esp->slot[s][i].size,
                                           .capacity = capacity};
    }
    if (esp->exact)
        return n;

    size_t capacity = esp->installed ? LOADER_INSTALLED : round_up(loader->size, LOADER_UNIT);
    out[n++] = (struct image_file){
        .path = esp->arm64 ? "EFI/vectra/BOOTAA64.EFI" : "EFI/vectra/BOOTX64.EFI",
        .data = loader->data,
        .size = loader->size,
        .capacity = capacity,
        .together = true,
    };
    out[n++] = (struct image_file){
        .path = "EFI/vectra/LOADER.OLD", .capacity = capacity, .together = true};
    out[n++] = (struct image_file){
        .path = "EFI/vectra/LOADER.NEW", .capacity = capacity, .together = true};
    for (size_t i = 0; i < sizeof written / sizeof *written; i++)
        out[n++] = (struct image_file){.path = written[i],
                                       .capacity = esp->installed ? NODE_INSTALLED : NODE_CAPACITY};
    return n;
}
