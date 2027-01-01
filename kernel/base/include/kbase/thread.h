// SPDX-License-Identifier: BSD-2-Clause
// Threads and sched contexts (M01-4 §2, §4). A thread holds its domain and its
// context, and itself until it has ended.
#pragma once
#include <kbase/addr.h>
#include <kbase/cputime.h>
#include <kbase/domain.h>
#include <kbase/source.h>
#include <kbase/timer.h>
#include <kbase/wait.h>

enum thread_state : uint32_t {
    THREAD_CREATED,
    THREAD_READY,
    THREAD_RUNNING,
    THREAD_BLOCKED,
    THREAD_THROTTLED,
    THREAD_EXITED,
    // Held by a debugger at its way to user mode; thread_info says blocked.
    THREAD_STOPPED,
};

#define NO_CORE UINT32_MAX
#define FP_BYTES 1024

struct sched {
    struct object object;
    // Under the context's lock (sched_lock).
    uint32_t kind, priority;
    uint64_t quantum_ns, budget_ns, period_ns;
    uint64_t left_ns, refill_at;
    struct thread *bound;
};

// What a call that must finish before it returns keeps between its steps
// (M01-2 §4.3). Released when it completes, when the thread ends, or when the
// thread enters with any other call.
struct op {
    uint32_t number; // 0: none
    uint64_t arg[6];
    struct memory *memory; // held
    uint64_t next;         // eager fill
    struct resize resize;
    uint64_t old_pages;
    struct addr_walk walk; // addr_wake, thread_exit
    bool waiting;          // a rewound wait: the reason says how it ended
    struct ipc_call *call; // a sync call in flight, held
    struct weak receiving; // an endpoint this thread waited on to receive
    bool replied;          // reply_recv: the reply half is done
    struct pager_op page;  // mem_supply, mem_dirty, mem_evict, mem_fail
    struct object *doomed; // destroy waiting for a window, line or stream to be gone, held
    // stream_attach's and stream_detach's record, the caller's to let go.
    struct attachment *attach, *detach;
    struct user_pins out; // attach's part of its output
    uint64_t segments;    // written so far
    struct vx_segment last;
};

struct thread {
    struct object object;
    _Atomic uint32_t state, on_core, core, queued_core, kill;
    _Atomic uint8_t priority; // effective
    uint8_t queued_priority;  // under the run lock
    struct thread *ready_next, *ready_prev;
    _Atomic uint32_t cancel; // a mark, consumed only by this thread
    mc_u64 wait_word;
    struct thread_wait wait;
    struct timer timer;          // the refill while throttled, else a wait's deadline
    struct lock watch_lock;      // rank 50
    struct watchers watchers;    // wait sets watching for its exit
    struct work_node end_job;    // ends it, when its waker held a lock
    struct list_node in_domain;  // under the domain's thread lock
    struct domain *domain;       // held
    struct sched *_Atomic sched; // held
    // Held to change which context that is: by thread_bind and thread_finish,
    // so that a bind cannot fall between a thread's end and its context, nor two
    // binds cross.
    struct lock bind_lock; // rank 64
    uint64_t id;
    struct cputime cpu;
    uint64_t exit_code, tls;
    bool exiting;              // set by its own core: leave at the next kernel exit
    _Atomic uint32_t starters; // handles with START
    struct op op;
    // The page request it last slept on, to take it back if it dies there.
    struct weak paging;
    uint64_t paging_page;
    struct ipc_call *fault; // its fault call in flight, held
    uint64_t syndrome[2];   // of the fault it took last
    _Atomic uint32_t stop;  // a debugger's mark (debug.c)
    // Donation (donate.c), all under the donation lock.
    struct thread *_Atomic blocked_on; // whom it donates to
    struct list_node donating;         // on blocked_on's donors
    struct list_node donors;
    struct work_node detach_job;
    uint64_t donor_bits[VX_PRIORITIES / 64];
    uint16_t donor_count[VX_PRIORITIES];
    uint8_t donated_at, base_priority;
    bool no_donors; // ending
    struct user_regs regs;
    alignas(64) uint8_t fp[FP_BYTES];
};

#define THREAD_OF_NODE(n) ((struct thread *)((uint8_t *)(n) - offsetof(struct thread, in_domain)))

void thread_register(void);

// The lock of a context: one of a fixed set, so that it outlives the slot.
struct lock *sched_lock_of(const struct sched *s);

// A context with one ref. The arguments are already checked.
uint32_t sched_new(struct account *payer, uint32_t kind, uint32_t priority, uint32_t quantum_us,
                   uint32_t budget_us, uint32_t period_us, struct sched **out);
void sched_configure(struct sched *s, uint32_t priority, uint32_t quantum_us, uint32_t budget_us,
                     uint32_t period_us);

// A created thread of d with one ref, bound to s: VX_BUSY if s is bound,
// VX_REVOKED if d is not live.
uint32_t thread_new(struct domain *d, struct sched *s, uint64_t entry, uint64_t sp, uint64_t arg,
                    uint64_t tls, struct thread **out);
uint32_t thread_bind(struct thread *t, struct sched *s);
// Marks it: a thread that is not running is ended at once, a running one when
// it next enters the kernel.
void thread_kill(struct thread *t);
// The end of a thread no core holds any more.
void thread_finish(struct thread *t);
void thread_release_op(struct thread *t);
void thread_set_priority(struct thread *t);
uint64_t thread_cpu(struct thread *t);
