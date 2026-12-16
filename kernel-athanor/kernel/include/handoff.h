// What a loader leaves for the kernel (assembly and C): at RAM_BASE + 0x10000, 8-byte words.
//   0 magic, 1 uart base, 2 PSCI conduit (0 hvc, 1 smc), 3 core count, 4 watchdog control frame, 5 watchdog offset ticks
//   (0: none armed), 6 watchdog refresh frame, 7 counter frequency (informative), 8 GICD base, 9 GICR range base, 16.. MPIDR of core i, masked to
//   0xff00ffffff (the dense index, boot core 0, is the position in this list).
// RAM_BASE and USER_PA come from the build (tools/build-kernel.sh).
#pragma once
#define HANDOFF (RAM_BASE + 0x10000)
#define HANDOFF_MAGIC 0x31524f4e48544100        // "\0ATHNOR1" little-endian
