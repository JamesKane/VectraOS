// SPDX-License-Identifier: BSD-2-Clause
// The remote set (platform §7.1): what a boot image must hold for a session
// (remote-loop R3), and that it needs nothing outside itself (R4).
#pragma once
#include <stddef.h>

// Null if the boot image holds the whole remote set and no member's manifest
// requires a service outside it. Else what is wrong, good until the next call.
const char *remote_set_missing(const void *image, size_t size);

// The i-th name of the set in the boot image, or null past the last.
const char *remote_set_member(unsigned i);
