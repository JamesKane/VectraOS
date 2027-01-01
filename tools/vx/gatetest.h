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
// An update pushed from `dir`, whose build is `stamp`, to the node on the same
// port: committed when the host reconnects, or left to fall back.
const char *update_peer(struct config *c, const char *arch, uint16_t port, bool falls_back,
                        const char *dir, const char *stamp);
