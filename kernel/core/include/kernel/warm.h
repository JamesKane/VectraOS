// SPDX-License-Identifier: BSD-2-Clause
// Warm boot (platform §4.4, kernel §4.5): the running kernel loads the next one
// and starts it without firmware.
#pragma once
#include <handoff/bootinfo.h>

// This boot's record, which the next one's is made from.
void warm_init(const struct bootinfo *info);
