// SPDX-License-Identifier: BSD-2-Clause
// Starting the launcher, for userboot and for the test userboot.
#pragma once
#include <sys/sys.h>

// node_files, if not none, is handed to the launcher and then closed here: the
// caller keeps no copy of the node key (M05-1 §2).
// boot_facts, if not none, is this boot's struct vx_boot_facts, handed on; so
// is panic_record, the record of the boot before.
// Waits for the launcher to end. *code: its end code, 0 only if it exited with
// 0. VX_UNSUPPORTED: the boot image has no launcher.
enum vx_status bootstart_launcher(struct handle self, struct handle boot_image, struct handle log,
                                  struct handle *node_files, struct handle boot_facts,
                                  struct handle panic_record,
                                  uint64_t *code, const char **why);
