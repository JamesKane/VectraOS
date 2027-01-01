// SPDX-License-Identifier: BSD-2-Clause
// Warm boot and the deadline of an unconfirmed system (platform §4.2, §4.4):
// /svc/machine's warm/{kernel,bootfs,cmdline}, status, and the words of its ctl
// that go with them. The remote operation (services/gate) uses the same files.
#pragma once
#include <node/tree.h>

// Adds warm/ and status under /svc/machine, and, on a trial or warm boot,
// starts the deadline.
void warm_setup(struct treenode *machine);
// A line of /svc/machine/ctl: "warmboot", "confirm" or "deadline SECONDS".
enum node_error warm_command(const char *text, size_t n);
// Loads what the files hold, and if the kernel takes it, stops the system and
// warm boots. NODE_OK: the shutdown has begun.
enum node_error launcher_warm_boot(void);
// This system is good: no deadline any more. For the commit of M05-3 too.
void launcher_boot_confirmed(void);
// Confirmed, and esp has recorded the commit: the kernel is told.
void launcher_boot_committed(void);
// Nothing is left to prove, or it has been confirmed.
bool launcher_confirmed(void);
// Seconds until the reset; 0 for no deadline.
uint64_t launcher_deadline_left(void);
// A manual trial has none (platform §4.2); it stays unconfirmed.
void launcher_deadline_drop(void);
// Everything is stopped. Returns only if no warm boot was asked for.
void warm_shutdown_done(void);

// For push (push.c): the same files, filled from there.
enum warm_file { WARM_KERNEL, WARM_BOOTFS, WARM_CMDLINE };
enum node_error warm_stage(enum warm_file which, uint64_t offset, const uint8_t *data,
                           uint32_t size);
void warm_discard(enum warm_file which);
// The two halves of launcher_warm_boot: the check, and the stop that follows.
enum node_error warm_prepare(void);
void warm_go(void);
// How many warm boots led here.
unsigned warm_count(void);
