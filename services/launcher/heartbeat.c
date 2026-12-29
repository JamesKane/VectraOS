// SPDX-License-Identifier: BSD-2-Clause
#include <urt/runtime.h>
#include "heartbeat.h"

void launcher_heartbeat_send(void)
{
    static bool said;
    enum vx_status status = vx_heartbeat();
    if (status != VX_OK && !said) {
        said = true;
        vx_print("launcher: heartbeat: answered %u", status);
    }
}
