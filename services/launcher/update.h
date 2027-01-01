// SPDX-License-Identifier: BSD-2-Clause
// The boot's facts, and commit, rollback and reboot (M05-1 §3, M05-3 §3.3): what
// gate asks of the launcher, and the launcher of `esp`. Files of
// /svc/launcher:
//
//     boot    slot, trial, warm, confirmed, deadline, mode, build, abi,
//             watchdog (hardware or none: platform §4.2)
//     panic   the record of the boot before, decoded, if it panicked
//     op      write "commit stamp=S", "rollback", "reboot", "reboot other N" or
//             "listening"; read (with the wait flag) for what an operation came to
//     stored  read (with the wait flag): whether the last trust list written
//             reached the disk
#pragma once
#include <node/tree.h>

// After the units are known and before the tree is served.
void update_setup(struct treenode *dir);
// Starts the thread that talks to esp.
void update_start(void);
// On the loop, after dispatch_wake.
void update_done(void);
// Everything is stopped: resets, if that is what this shutdown was for.
void update_shutdown_done(void);
