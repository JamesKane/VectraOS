// SPDX-License-Identifier: BSD-2-Clause
// Between the files of the esp service.
#pragma once
#include <espcore/espcore.h>
#include <ns/ns.h>
#include <urt/runtime.h>

// ---- main.c ----

uint64_t esp_now(void); // nanoseconds, monotonic

// ---- disk.c ----

// Looks among devmgr's block units for the one with the boot partition, and
// opens the service's session on it. Waits: not for a handler. True once found;
// `why` says what is missing else. read_only: its driver takes no writes.
bool disk_find(struct ns *ns, const uint8_t partition[16], struct esp_disk *disk,
               struct esp_place *place, bool *read_only, const char **why);
