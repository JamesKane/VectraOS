// SPDX-License-Identifier: BSD-2-Clause
// The export part of the gate scenario (services §3.3; system §6). The node
// exports the log, as shipped, and for the scenario the boot image.
#pragma once

// As the node "test", VX_HOME set. Null: all was well.
const char *export_peer(void);
