// SPDX-License-Identifier: BSD-2-Clause
// Loader to boot stage, as the stage's load options (platform §4.1). The loader
// is rarely replaced, so this layout changes rarely: a slot adds files without
// it changing.
#pragma once
#include <stdint.h>

#define HANDOVER_MAGIC UINT64_C(0x31444E41485856) // "VXHAND1"
#define HANDOVER_FILES 24
#define HANDOVER_NAME 32

struct handover_file {
    char name[HANDOVER_NAME]; // slot files by name, node files as "node/..."
    uint64_t address, size;
};

struct handover {
    uint64_t magic;
    uint32_t size;
    uint16_t arch; // enum manifest_arch
    uint8_t slot, trial;
    uint8_t boot_partition[16];
    uint64_t loader_build;
    uint32_t files, reserved;
    struct handover_file file[HANDOVER_FILES];
};
static_assert(sizeof(struct handover) == 48 + HANDOVER_FILES * 48);
