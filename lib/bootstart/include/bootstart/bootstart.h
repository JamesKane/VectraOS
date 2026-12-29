// SPDX-License-Identifier: BSD-2-Clause
// Starting the launcher, for userboot and for the test userboot.
#pragma once
#include <sys/sys.h>

// Waits for the launcher to end. *code: its end code, 0 only if it exited with
// 0. VX_UNSUPPORTED: the boot image has no launcher.
enum vx_status bootstart_launcher(struct handle self, struct handle boot_image, struct handle log,
                                  uint64_t *code, const char **why);
