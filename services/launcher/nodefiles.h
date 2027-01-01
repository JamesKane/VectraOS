// SPDX-License-Identifier: BSD-2-Clause
// The node files in the launcher's tree (M05-1 §3.4). Apart from internal.h:
// lib/slot, which decodes them, has a `struct manifest` of its own.
#pragma once
#include <node/tree.h>

// /node under the root, from VX_START_NODE_FILES.
void node_files_setup(struct treenode *root);
