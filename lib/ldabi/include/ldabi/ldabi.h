// SPDX-License-Identifier: BSD-2-Clause
// The interface between ld, which stays mapped in every dynamic program, and
// the C runtime (system §11.2, §11.5, §11.8).
#pragma once
#include <rt/export.h>
#include <stddef.h>
#include <stdint.h>

struct vx_startup;

// A refusal ends the program with VX_LD_EXIT | reason, after a line in the log
// that names the image. None of the refused images' code has run.
#define VX_LD_EXIT 0x1D00u
enum vx_ld_refusal {
    VX_LD_FORMAT = 1,
    VX_LD_ARCH,
    VX_LD_RELOCATION,
    VX_LD_TEXTREL,
    VX_LD_WX,
    VX_LD_STAMP,
    VX_LD_INTERFACE,
    VX_LD_MISSING,
    VX_LD_SYMBOL,
    VX_LD_DUPLICATE,
    VX_LD_TLS,
    VX_LD_MEMORY,
};

// Errors of dlopen and its siblings are written into the caller's buffer.
struct vx_ld {
    uint64_t stamp; // VX_LOADER_STAMP: the interface hash of this header
    void *(*open)(const char *path, char *error, size_t size);
    void *(*symbol)(void *library, const char *name, char *error, size_t size);
    int (*close)(void *library, char *error, size_t size);
    // A thread's static TLS and what the runtime allocates for it: bytes and
    // alignment (at most a page).
    size_t (*tls_size)(size_t *align);
    // Sets up a zeroed, aligned block and gives its thread pointer. False if
    // there is no memory for the libraries opened since start.
    bool (*tls_make)(void *block, uint64_t *pointer);
    void (*tls_drop)(uint64_t pointer); // when the thread is gone
};

// What the C runtime exports for ld to call, before any initializer runs.
VX_EXPORT void vx_ld_attach(const struct vx_startup *start, const struct vx_ld *ld);
