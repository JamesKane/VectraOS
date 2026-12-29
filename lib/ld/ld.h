// SPDX-License-Identifier: BSD-2-Clause
// Inside ld.
#pragma once
#include <elf/dynamic.h>
#include <ldabi/ldabi.h>
#include <urt/startup.h>
#include <stdatomic.h>
#include <sys/sys.h>
#include <urt/lock.h>

enum { IMAGES_MAX = 32, SOURCES_MAX = 40, PATH_MAX_LENGTH = 64, ERROR_MAX = 160 };

#define PAGE ((uint64_t)ELF_PAGE)

#if defined(__aarch64__)
#define MACHINE ELF_ARM64
#define ARCH_NAME "arm64"
#else
#define MACHINE ELF_AMD64
#define ARCH_NAME "amd64"
#endif

enum image_state : uint32_t {
    IMAGE_FREE,
    IMAGE_CHECKING,     // mapped to be read only
    IMAGE_READY,        // mapped and bound; its initializers have not run
    IMAGE_INITIALIZING, // by `owner`
    IMAGE_LIVE,
    IMAGE_CLOSING, // its finalizers run; no load sees it
};

struct image {
    _Atomic uint32_t state;
    _Atomic uint64_t owner; // the thread running its initializers
    char path[PATH_MAX_LENGTH];
    struct handle memory; // the file, executable; stays the source's
    const uint8_t *view;  // the file, mapped read-only
    uint64_t view_size;
    struct elf_image elf;
    uint64_t base; // 0: segments not mapped
    struct image *needed[ELF_NEEDED_MAX];
    unsigned opens;      // dlopen references
    bool pinned;         // loaded at start: never unloaded, static TLS
    uint64_t tls_offset; // of a pinned image's block from the thread pointer
};

// ---- tls.c ----

// Lays out the static TLS of the images loaded at start, in their order.
void tls_layout(struct image *const *images, unsigned count);
size_t tls_size(size_t *align);
bool tls_make(void *block, uint64_t *pointer);
void tls_drop(uint64_t pointer);
// Gives every thread a block for a library opened later, or takes it back.
bool tls_add(struct handle self, unsigned slot, const struct image *image);
void tls_remove(unsigned slot);
// The two descriptor words for a variable.
void tls_descriptor(uint64_t out[2], const struct image *target, unsigned slot, uint64_t offset);
// The variable's offset from the thread pointer in a pinned image.
uint64_t tls_static_offset(const struct image *target, uint64_t offset);
// The calling thread's instance.
void *tls_address(const struct image *target, unsigned slot, uint64_t offset);
void tls_start(struct handle self);

// ---- load.c ----

struct source {
    const char *path;
    struct handle memory;
};

// The program and what it needs, checked, mapped and bound. The image of the
// program, or an exit with a refusal.
struct image *load_program(struct handle self, const struct source *program,
                           const struct source *sources, unsigned count,
                           struct vx_status_page *page);
void *load_symbol_of(const char *name); // among all images, or null
void load_initialize(struct image *root);
void *ld_open(const char *path, char *error, size_t size);
void *ld_symbol(void *library, const char *name, char *error, size_t size);
int ld_close(void *library, char *error, size_t size);

// ---- main.c ----

[[gnu::format(printf, 1, 2)]] void ld_log(const char *fmt, ...);
