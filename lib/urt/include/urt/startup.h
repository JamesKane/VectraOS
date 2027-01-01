// SPDX-License-Identifier: BSD-2-Clause
// The minimal startup block (system §7.1): what a launched program's first
// thread gets as its argument, in memory mapped read-only. Little-endian; the
// offsets are from the block's start.
#pragma once
#include <stdint.h>

#define VX_STARTUP_MAGIC 0x53485441u // "ATHS"
#define VX_STARTUP_VERSION 1u

// Handle types. A record's info word is type | arg << 16; its second word is
// flags, 0 but for a namespace member.
enum vx_startup_type : uint16_t {
    VX_START_SELF = 1,       // the program's own domain
    VX_START_BOOT_IMAGE = 2, // memory, to launch more programs from
    VX_START_LOG = 3,        // the log's memory, to watch it
    // A member of the namespace (system §5): a badge or endpoint. names[arg] is
    // where it is mounted and names[arg + 1] the path under its root ("" for the
    // root). Members of one path are in the union's order.
    VX_START_NSDIR = 4,
    VX_START_EXPORT = 5,   // the endpoint this program serves
    VX_START_FD = 6,       // stdio: arg is the descriptor
    VX_START_STATUS = 7,   // memory: the exit-record page (§7.2)
    VX_START_SRVBOARD = 8, // granted authority
    VX_START_LAUNCHER = 9,
    VX_START_TRACE = 10,
    VX_START_CLOCK = 11,
    VX_START_NOTES = 12, // signal raised when a note is in the status page
    VX_START_LEASE = 13, // the lease on all hardware: the one hardware service's
    // One entry of a driver's grant, named by names[arg] (drivers §3.3).
    VX_START_DEVICE = 14,
    // Memory of the node files, in the boot-image format: the launcher's alone.
    VX_START_NODE_FILES = 15,
    // Memory holding this boot's struct vx_boot_facts: the launcher's.
    VX_START_BOOT_FACTS = 16,
    // Memory of the panic record of the boot before, if it panicked: userboot
    // passes it on to the launcher.
    VX_START_PANIC_RECORD = 17,
    // For ld, in a dynamic program's block: executable Memory that the info
    // word's argument names, by its index into the names.
    VX_START_PROGRAM = 32, // the program
    VX_START_IMAGE = 33,   // a library it may load, "lib/<file>"
};

// A namespace member's flags.
#define VX_STARTUP_NS_CREATE 1u // takes what is created at the mount point

struct vx_startup_handle {
    uint32_t info, flags;
    uint64_t handle;
};
static_assert(sizeof(struct vx_startup_handle) == 16);

#define VX_STARTUP_SEALED 1u // the namespace takes no further mount (§5)

struct vx_startup {
    uint32_t magic, version, size;
    uint32_t handle_count, handle_offset;
    uint32_t arg_count, arg_offset;   // NUL-terminated strings, one after another
    uint32_t name_count, name_offset; // likewise
    uint32_t cwd;                     // 1 + the index of the path in names; 0: "/"
    uint32_t flags, reserved;
    // The program's TLS segment as loaded, for the runtime (size 0: none).
    uint64_t tls_address, tls_file_size, tls_size, tls_align;
};
static_assert(sizeof(struct vx_startup) == 80);

// ---- the end of a program (system §7.2) ----

#define VX_EXIT_MESSAGE_MAX 127u

// The status page: one page of memory that the launching side makes and the
// program maps. The program leaves its exit message in it, the launching side
// queues notes in it, and ld (for a static program the launching side) lists
// the code it mapped, for crash records. All of it is the program's to scribble
// on: whoever reads it takes one copy of each field and bounds it.
#define VX_NOTE_MAX 127u
#define VX_NOTES 5u         // queued at most
#define VX_NOTES_HANDLED 1u // note_flags: the program has called vx_notify
#define VX_NOTE_SIGNAL 1u   // the bit raised on VX_START_NOTES
#define VX_OBJECTS 32u
#define VX_OBJECT_NAME 32u

// The code of one mapped image.
struct vx_object {
    uint64_t base;         // where the image's address 0 went
    uint64_t offset, size; // of its executable segment, from base
    uint64_t file_offset;
    char name[VX_OBJECT_NAME]; // NUL-terminated
};

struct vx_status_page {
    uint32_t length; // of the exit message
    char message[VX_EXIT_MESSAGE_MAX + 1];

    uint32_t note_flags, note_head, note_tail; // head: written, tail: taken
    uint32_t noted;                            // the launching side ended the program with a note
    char note[VX_NOTES][VX_NOTE_MAX + 1];

    uint32_t object_count, reserved;
    // What ld measured at start (platform §5, dl.*): 0 in a static program.
    uint64_t bind_ns, private_bytes;
    struct vx_object object[VX_OBJECTS];
};
static_assert(sizeof(struct vx_status_page) <= 4096);
