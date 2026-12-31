// SPDX-License-Identifier: BSD-2-Clause
// The scheduler (M01-4 §4.3, §4.4): a ready list per priority on each core,
// budgets and the deadline heap. A core decides what runs on its way out of the
// kernel; the arch then enters it.
#pragma once
#include <kbase/thread.h>

// Forgets every core and makes `cores` of them.
void sched_init(unsigned cores);
unsigned sched_cores(void);
// Samples of each core's running user thread, hz a second, into its trace ring;
// 0 stops them. A core takes it up at its next look, within a slice.
void sched_sample(uint32_t hz);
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

// The winner of a wake, when the wait is off its source: the thread is made
// ready, or ended if it has been killed. With `held` a source's lock is, so the
// end is left to the notify queue.
void sched_wake(struct thread *t, bool held);

// Around a wake by a call, reply, notice, raise or ring: handover (M01-4 §4.6).
void sched_hint(bool on);
// Around a call's or fault call's wake of its receiver, and reply_recv's of its
// caller: the waker is about to block, so idle cores do not prevent handover.
void sched_about_to_block(bool on);

// For threads that are not running here.
bool sched_take_ready(struct thread *t);
bool sched_take_throttled(struct thread *t);
void sched_unthrottle(struct thread *t);
void sched_requeue(struct thread *t);
// Out of THREAD_STOPPED, by whoever wins the move: back to ready, or for a kill
// out to exited, true if the caller has to finish it.
void sched_unstop(struct thread *t);
bool sched_take_stopped(struct thread *t);

#if __STDC_HOSTED__
// A host test runs between two steps that another core could fall between: a
// thread's charge and its throttling, and a priority's reading and its storing.
extern void (*sched_test_between)(struct thread *t);
#define SCHED_TEST_BETWEEN(t)                                                                      \
    do {                                                                                           \
        if (sched_test_between)                                                                    \
            sched_test_between(t);                                                                 \
    } while (0)
#else
#define SCHED_TEST_BETWEEN(t) ((void)0)
#endif
