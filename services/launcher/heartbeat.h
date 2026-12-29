// SPDX-License-Identifier: BSD-2-Clause
// The heartbeat to the kernel's watchdog (platform §4.5).
#pragma once

// Called every SUPER_PING_PERIOD while every member of the remote set answers
// (lib/super), from the launcher's loop: it must not wait.
void launcher_heartbeat_send(void);
