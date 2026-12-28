// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <handoff/bootinfo.h>
#include <kbase/thread.h>

// Where the first program's image and its struct vx_start are put.
#define VX_USERBOOT_IMAGE UINT64_C(0x10000000)
#define VX_USERBOOT_START UINT64_C(0x20000000)

// Loads the first program from the boot image into the first domain with what
// M01-1 §3.6 says it is given, and starts it. It is given the panic record's
// range if this boot found one.
bool userboot_start(const struct bootinfo *info, struct domain *first, bool panic_record);
