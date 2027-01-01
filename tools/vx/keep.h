// SPDX-License-Identifier: BSD-2-Clause
// What vx keeps between runs, as plain files (host tests: test_keep.c): the
// remote sets whose faults have passed (remote-loop R11), the client built with
// each node's base (R12), and the per-commit record of runs (§3.1). No exit on a
// failure: the caller says what it means.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define KEEP_HEX 65 // a SHA-256 in hex, with its NUL
#define KEEP_STAMP 16

// What identifies the remote set among what is pushed (platform §7.1): the
// kernel, and the boot image's members of the set. Either may be null: what is
// not pushed is not part of it. False if the boot image is not one.
bool keep_set_digest(const uint8_t *kernel, size_t kernel_size, const uint8_t *bootfs,
                     size_t bootfs_size, char out[KEEP_HEX]);

// R11: the faults are owed for a set that has not passed them and is not the
// node's committed base's. `node_dir` may be null.
bool keep_faults_needed(const char *faults_dir, const char *node_dir, const char *set);
bool keep_faults_passed(const char *faults_dir, const char *set);

// R12: what was staged on a node is kept as `staged-<stamp>` in its directory,
// client and set, until it is committed, when it takes the place of the one
// committed before. Only then is the older client gone.
bool keep_staged(const char *node_dir, const char *stamp, const char *client, const char *set);
// False if nothing was staged as `stamp`.
bool keep_committed(const char *node_dir, const char *stamp);
// The client kept with the committed base, into `out`; false if there is none.
bool keep_client(const char *node_dir, char *out, size_t cap);

// The record: one line a step, tab-separated
//     date commit node kind what result seconds
bool keep_record(const char *path, const char *date, const char *commit, const char *node,
                 const char *kind, const char *what, const char *result, double seconds);
// The lines of `commit` (null: all) whose kind is `kind` (null: any) and whose
// result is `result` (null: any).
unsigned keep_record_count(const char *path, const char *commit, const char *kind,
                           const char *result);
