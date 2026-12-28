// SPDX-License-Identifier: BSD-2-Clause
// The scheduler (M01-4 §4.3, §4.4): a ready list per priority on each core,
// budgets and the deadline heap. A core decides what runs on its way out of the
// kernel; the arch then enters it.
#pragma once
#include <kbase/thread.h>

// Forgets every core and makes `cores` of them.
void sched_init(unsigned cores);
unsigned sched_cores(void);
// Where each core's load is published: the support page's entries (kernel §3.9).
void sched_report(struct vx_support_core *entries);
// This core is entered at least this often, whether or not it has work.
void sched_keep_ticking(uint64_t ns);
// Another core has started and may be given threads.
void sched_add_core(void);

// A created thread begins. False if it was not in the created state.
bool sched_start(struct thread *t);

// The thread this core runs, pinned, or null.
struct thread *sched_current(void);
// The current thread gives up the rest of its slice.
void sched_give_way(void);
// The current thread leaves the core for good.
void sched_exit(uint64_t code);

// The way out of the kernel: charges the current thread, ends or requeues it if
// it must go, and returns the thread to enter with its space loaded, or null to
// idle. Arms the timer.
struct thread *sched_next(void);
// The timer fired: refills throttled threads and does one reclaim step.
void sched_timer(void);

// For threads that are not running here.
bool sched_take_ready(struct thread *t);
bool sched_take_throttled(struct thread *t);
void sched_unthrottle(struct thread *t);
void sched_requeue(struct thread *t);
