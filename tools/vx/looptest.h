// SPDX-License-Identifier: BSD-2-Clause
// The boot scenario for push, run and warm boot over the network (M05-2,
// M05-4): what the host does against one QEMU run.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include "vx.h"

// The kernel and boot image the host warm boots into are kept here as the image
// is made: `changed` is the boot image with a changed service.
void loop_keep(struct config *c, const char *arch, const uint8_t *kernel, size_t kernel_size,
               const uint8_t *bootfs, size_t bootfs_size, const uint8_t *changed,
               size_t changed_size);
// Replaces the first `from` in the bytes with `to`, which is as long. Dies when
// there is none.
void loop_patch(uint8_t *data, size_t size, const char *from, const char *to);
// The host's side, against the port forwarded to gate. Null: all was well.
const char *loop_peer(struct config *c, const char *arch, uint16_t port);
