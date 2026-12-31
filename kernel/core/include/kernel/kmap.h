// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <handoff/bootinfo.h>

// Builds the kernel's tables once and switches to them: the direct map of all
// memory, never executable; the image with text read-execute and constants
// read-only, read-only in the direct map's view too; the console.
bool kmap_init(const struct bootinfo *info, const struct memory_range *ranges);

// Maps device pages into the direct map after the tables are in use.
bool kmap_device(uint64_t pa, uint64_t size);

// Walks every table of the kernel half: no entry is writable and executable,
// and the image's text and constants are writable nowhere.
bool kmap_check(const struct bootinfo *info);

// Maps a core's kernel stack, with nothing mapped below it, and returns its top;
// 0 if there is no memory.
uint64_t kmap_stack(unsigned core);
// The top of a stack mapped before.
uint64_t kmap_stack_top(unsigned core);
