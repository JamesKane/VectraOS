// SPDX-License-Identifier: BSD-2-Clause
// The node files in the launcher's tree (M05-1 §3.4). Apart from internal.h:
// lib/slot, which decodes them, has a `struct manifest` of its own.
#pragma once
#include <node/tree.h>

// /node under the root, from VX_START_NODE_FILES.
void node_files_setup(struct treenode *root);
// The pack to hand the next kernel at a warm boot: the one this boot was given,
// with a trust list written since. Null with *length 0 if there is none.
const void *node_files_pack(size_t *length);
// The trust list has just been written: update.c takes it to the disk.
void node_file_written(const uint8_t *body, size_t n);
