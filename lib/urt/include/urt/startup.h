// SPDX-License-Identifier: BSD-2-Clause
// The minimal startup block (system §7.1): what a launched program's first
// thread gets as its argument, in memory mapped read-only. Little-endian; the
// offsets are from the block's start.
#pragma once
#include <stdint.h>

#define VX_STARTUP_MAGIC 0x53485441u // "ATHS"
#define VX_STARTUP_VERSION 1u

// Handle types. A record's info word is type | arg << 16.
enum vx_startup_type : uint16_t {
    VX_START_SELF = 1,       // the program's own domain
    VX_START_BOOT_IMAGE = 2, // memory, to launch more programs from
    VX_START_LOG = 3,        // the log's memory, to watch it
};

struct vx_startup_handle {
    uint32_t info, zero;
    uint64_t handle;
};
static_assert(sizeof(struct vx_startup_handle) == 16);

struct vx_startup {
    uint32_t magic, version, size;
    uint32_t handle_count, handle_offset;
    uint32_t arg_count, arg_offset;   // NUL-terminated strings, one after another
    uint32_t name_count, name_offset; // the namespace: none until M3
    uint32_t cwd, reserved[2];
    // The program's TLS segment as loaded, for the runtime (size 0: none).
    uint64_t tls_address, tls_file_size, tls_size, tls_align;
};
static_assert(sizeof(struct vx_startup) == 80);
