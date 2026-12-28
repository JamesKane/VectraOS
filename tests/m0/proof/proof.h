// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stdint.h>

// Set by the timer interrupt.
extern volatile bool ticked;

// One per machine.
void machine_setup(void);
void machine_start_timer(void);
void machine_wait(void); // enables interrupts, sleeps, masks them again

[[noreturn]] void proof_main(void);
