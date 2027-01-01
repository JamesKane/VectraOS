// SPDX-License-Identifier: BSD-2-Clause
// The host's end of the import boot scenario (services §3.3): a directory made
// here, served to the node as `vx serve` serves one.
#pragma once
#include <stdint.h>
#include "vx.h"

// A listening socket on loopback, which the node reaches as 10.0.2.2.
int import_listen(uint16_t *port);
// Once the image is made (gate_files made the keys): serves the directory in a
// process of its own, whose id is returned.
int import_serve(struct config *c, const char *arch, int listener);
// The node has seen its peer lost: the server answers new connections again.
void import_release(struct config *c, const char *arch);
