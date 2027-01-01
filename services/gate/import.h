// SPDX-License-Identifier: BSD-2-Clause
// `import` (services §3.3; system §6): another node's tree, served at
// /n/<name> of gate's own tree, read-only, and `ctl` that starts and ends it.
//
//   import ADDR NAME [TREE]   ADDR is [tcp!]host[!port] of literal numbers; NAME
//                             is both the directory and the name of the trust
//                             list's entry, of role server, whose key the peer
//                             must hold; TREE is what is asked of it (NAME)
//   unimport NAME
//
// The write of `import` is held until the tree is there, or answers why not; a
// name that failed is free again. From then a lost connection is dialled again
// until `unimport`. Only a session whose grant has the word `admin` may write.
#pragma once
#include "gate.h"

void import_init(struct treenode *root); // adds /n and /ctl
// Dials, sends, and gives up on what is late. Outside any handler.
void imports_tick(uint64_t now);
uint64_t imports_deadline(void);
void imports_drop(void); // the session with net or factotum is going
void imports_status(struct nodetree_text *out);
