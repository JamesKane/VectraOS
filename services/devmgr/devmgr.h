// SPDX-License-Identifier: BSD-2-Clause
// Inside devmgr: what discovery found.
#pragma once
#include <devrec/devrec.h>
#include <urt/runtime.h>

#define DEVICES_MAX 256
#define SEGMENTS_MAX 8

struct segment {
    uint64_t base; // of config space for bus first
    uint16_t number;
    uint8_t first, last;
};

struct machine {
    struct handle lease; // on all hardware
    struct segment segment[SEGMENTS_MAX];
    unsigned segments;
    struct pci_function function[DEVICES_MAX];
    size_t functions, left_out;
};

// Reads the firmware's tables and enumerates every segment, and tells the kernel
// each segment's ranges no DMA may be given. Bus mastering goes off on every
// function that nothing inherits. False: there is no table to read.
bool discover(struct machine *m, uint64_t rsdp);
