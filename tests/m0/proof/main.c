// SPDX-License-Identifier: BSD-2-Clause
// The M0 boot proof (M00-1 §4.2): serial output, one timer interrupt, a panic.
#include <rt/panic.h>
#include <rt/string.h>
#include "proof.h"

volatile bool ticked;

static void say(const char *text)
{
    panic_write(text, strlen(text));
}

void proof_main(void)
{
    machine_setup();
    say("proof: up\n");
#if !PROOF_SKIP_TIMER
    machine_start_timer();
#endif
    while (!ticked)
        machine_wait();
    say("proof: tick\n");
    panic("proof: done");
}
