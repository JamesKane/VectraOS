// SPDX-License-Identifier: BSD-2-Clause
#pragma once

// struct cpu, as start.S reads it through GS.
#define CPU_SELF 0
#define CPU_REGS 8
#define CPU_STACK 16
#define CPU_SCRATCH 24

#define SEL_KERNEL_CODE 0x08
#define SEL_KERNEL_DATA 0x10
#define SEL_USER_DATA 0x1b
#define SEL_USER_CODE 0x23
#define SEL_TSS 0x28

// Where the boot core leaves a starting core its parameters, in the trampoline's
// page.
#define TRAMPOLINE_PARAMS 0xf00
