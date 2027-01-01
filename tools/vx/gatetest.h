// SPDX-License-Identifier: BSD-2-Clause
// The boot scenario for gate and factotum (M05-1 §7): the node's files, and the
// host that talks to it.
#pragma once
#include <image/image.h>
#include "vx.h"

// Keys made for this run, under the build directory: the node key and the trust
// list with the host's public key, as files of the image. Sets VX_HOME to a
// directory of the run's own.
void gate_files(struct config *c, const char *arch, struct image_file *files, size_t count);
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
// A public key for a second trust entry, as hex.
void gate_done_key(char out[65]);
