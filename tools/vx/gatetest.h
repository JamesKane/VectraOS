// SPDX-License-Identifier: BSD-2-Clause
// The boot scenario for gate and factotum (M05-1 §7): the node's files, and the
// host that talks to it.
#pragma once
#include <image/image.h>
#include "vx.h"

// Keys made for this run, under the build directory: the node key and the trust
// list with the host's public key, as files of the image. Sets VX_HOME to a
// directory of the run's own.
void gate_files(struct config *c, const char *arch, bool import, struct image_file *files,
                size_t count);
// The public key of the node that gate_files last made.
void gate_node_public(uint8_t out[32]);
// When the host's side gives up, by CLOCK_MONOTONIC in nanoseconds: shortly
// before the run's own limit. Nothing it does has a time of its own.
extern uint64_t gate_until;
// The host's side, against the port forwarded to gate. Null: all was well.
const char *gate_peer(struct config *c, const char *arch, uint16_t port);
// `vx status` through a port relayed to gate's link-local IPv6 address.
const char *gate_peer6(struct config *c, const char *arch, uint16_t port);
// An update pushed from `dir`, whose build is `stamp`, to the node on the same
// port: committed when the host reconnects, or left to fall back.
const char *update_peer(struct config *c, const char *arch, uint16_t port, bool falls_back,
                        const char *dir, const char *stamp);
// The node as gate_files made it, named "test" at the forwarded port, and
// VX_HOME set to the host's.
void gate_node(struct config *c, const char *arch, uint16_t port);
// On a connection made by hand: `run pushed hang`, then closed at once.
const char *gate_drop_run(uint16_t port);
// `vx <words...>` as the host: it must exit with `status` and say `want`. Null:
// it did.
const char *gate_command(struct config *c, const char *arch, const char *const *words, int status,
                         const char *want);
// The node's status once it says `want`, asked again until it does; else null.
const char *gate_status(struct config *c, const char *arch, const char *want);
// Trial modes, rollback, `reboot other`, the whole of `update` by the base's
// client, and a warm boot from a trial (tools/vx/trialtest.c), from the update
// in `dir`, whose build is `stamp`.
const char *trial_peer(struct config *c, const char *arch, uint16_t port, const char *dir,
                       const char *stamp);
// The fault a scenario makes from the host (remote-loop §8).
enum fault {
    NO_FAULT,
    POWER_CUT,   // at each step of an update (M05-3 §4.1)
    NO_GATE,     // a trial whose boot image lacks gate
    LATE_PANIC,  // a trial that panics once the supervisor runs
    NIC_HANGS,   // its driver falls silent
    NIC_REFUSES, // its driver answers no quiesce; the card can be reset
    NIC_STUCK,   // and one whose card cannot be
    LINK_DROPS,  // during a push, and during a commit
    NO_DISK,     // no ESP service
};
// The host's side of one, against gate's port and QEMU's monitor. `dir` and
// `stamp` are an update of the scenario's system. `reset` is readable each time
// the harness has cut the power, and for LINK_DROPS each time the log holds
// another line it waits for (run.c).
const char *fault_peer(struct config *c, const char *arch, enum fault fault, uint16_t port,
                       uint16_t monitor, const char *dir, const char *stamp, int reset);
// One command to QEMU's monitor. False: it was not taken.
bool monitor_command(uint16_t port, const char *command);
// A public key for a second trust entry, as hex.
void gate_done_key(char out[65]);
