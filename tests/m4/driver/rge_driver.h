// SPDX-License-Identifier: BSD-2-Clause
// The RTL8126 driver as it ships, over the model chip (rge_world.h).
#pragma once
#define vx_main rge_main
#include "../../../drivers/rge/chip.c"
#include "../../../drivers/rge/code.c"
#include "../../../drivers/rge/net.c"
#include "rge_world.h"

static const struct driver driver = {.name = "rge",
                                     .probe = probe,
                                     .status = status,
                                     .interrupted = interrupted,
                                     .quiesce = quiesce,
                                     .deadline = deadline,
                                     .expired = expired,
                                     .port = &rge.port,
                                     .host = &host};
