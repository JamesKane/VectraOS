// What user mode may do by itself on arm64, one value for each register, for the assembly that sets them on every core (start.S) and the
// check that they hold (arch_el0_waits, arch.S).
//
// CNTKCTL_EL1: EL0VCTEN (bit 1), EL0 reads the virtual counter and its frequency; EVNTEN (bit 2) with EVNTI (bits 4 to 7) 11, the event stream: an
// event each time bit 11 of the counter goes up, every 4096 counts. Everything else is off: the physical counter and both timers are the kernel's.
//
// SCTLR_EL1: nTWE (bit 18) set, so `wfe` runs in EL0; nTWI (bit 16) clear, so `wfi` traps and is stepped over (ThreadTest.swift). Swift's Mutex
// waits with `wfe` when it is contended, and what frees the lock may send no event: the event stream ends such a wait. Nothing but an
// interrupt would end a `wfi`, and a program has no say in when one comes.
#ifndef ATHANOR_EL0_H
#define ATHANOR_EL0_H
#define EL0_CNTKCTL ((1 << 1) | (1 << 2) | (11 << 4))
#define SCTLR_NTWE (1 << 18)
#define SCTLR_NTWI (1 << 16)
#endif
