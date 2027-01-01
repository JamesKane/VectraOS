// SPDX-License-Identifier: BSD-2-Clause
// What vx does around the operations of the remote loop: the faults before a
// push that changes the remote set (R11), the client kept with each base (R12),
// the whole of `update` (platform §3.5), and the record of runs (§3.1).
#pragma once
#include "remote.h"
#include "vx.h"

// ---- the tree (main.c) ----

// This tree, ready to build: tools found, the lock taken, the modules read.
// Once; later calls return the same.
struct config *tree_config(void);

// ---- the faults (faults.c) ----

// `--no-faults` was given.
extern bool no_faults;
// Before `kernel` and `bootfs`, either of which may be null, are pushed to
// `node`. If they change the remote set, this tree's faults are run in QEMU
// first; ends the program if they fail, or if the files are not this tree's.
void faults_gate(const char *node, const struct remote_file *kernel,
                 const struct remote_file *bootfs);

// ---- the client kept with a base (base.c) ----

extern const char *vx_self_path; // of the binary that runs
// Keeps this client, and the set, as staged on `node` under `stamp`.
void base_staged(const char *node, const char *stamp, const struct remote_file *file,
                 unsigned files);
// The node committed `stamp`: what was staged as it is now the base's.
void base_committed(const char *node, const char *stamp);
// The client kept with `node`'s committed base if it is another than this one
// and is to be tried; else null.
const char *base_client(const char *node);
// If this client cannot talk to `node` and the base's can, runs that one with
// the same arguments and never returns.
void base_fallback(const char *node, int argc, char **argv);
// Runs `client` with the words, which end with a null, as the kept client: its
// output goes to `out` if given, else to ours. Its exit status.
int base_run(const char *client, const char *const *words, char *out, size_t cap);

// ---- a conversation that does not end the program (push.c) ----

enum node_answer { NODE_OK_ANSWER, NODE_DOWN, NODE_WILL_NOT_TALK };
// `status` into `out`, within `limit` ns.
enum node_answer push_status(const char *node, char *out, size_t cap, uint64_t limit);
// A request with no data, its reply printed. 0 if the node said yes.
int push_request(const char *node, const char *const *words, unsigned count, char *reply,
                 size_t cap);

// ---- update (flow.c) ----

// Stages the files on the node and, unless `stage_only`, reboots into them,
// reconnects and commits as the mode says (platform §3.5). The exit status.
int flow_update(const char *node, const char *const *settings, unsigned count,
                const struct remote_file *file, unsigned files, bool stage_only);

// ---- the record (record.c) ----

// `vx batch`, `vx host-boot` and `vx record`. -1: argv[0] is none of them.
int record_command(int argc, char **argv);
