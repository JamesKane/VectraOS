# LLD M01-4: Execution and scheduling

Milestone: [M1](../M01-boot-kernel.md). Reviewer: Fable, because it is concurrency.
Status: accepted.

## 1. Scope

Entry and exit, thread states, the block, wake and switch protocol, run queues,
priorities and donation, budgets, deadlines, core start and idle, CPU time,
randomness.

## 2. Types and ownership

    struct core {
        unsigned index;  struct thread *current, *idle;
        struct lock run_lock;                        // rank 70
        struct list ready[256];  uint64_t ready_bits[4];
        struct lock deadline_lock;                   // rank 75
        struct timer *timers;                        // a treap by latest (M02-1 §2.3)
        struct job_queue notify, reclaim;            // M01-2 §4.3
        // one kernel stack with a guard page
    };
    struct thread {
        struct object object;
        _Atomic uint32_t state;        // created, ready, running, blocked, throttled, exited
        _Atomic uint32_t on_core;      // ON, OFF, or ON_WANTED (make ready when it is off)
        _Atomic uint32_t core;         // where it runs or last ran
        _Atomic uint32_t queued_core;  // whose ready list holds it, or none
        _Atomic uint8_t priority;      // effective
        uint8_t queued_priority;       // under the run lock
        _Atomic uint32_t kill, cancel;
        _Atomic uint64_t wait_word;    // serial:56, reason:8 (UNARMED, ARMED, ARMED_CANCELLABLE, or why it was woken)
        struct wait wait;              // lock and pinned object (either may be none), links, heap node, in_heap, latest, deadline
        struct frame_regs regs;  struct fp_regs fp;
        struct op op;                  // M01-2 §4.3, and a blocking call in flight
        struct domain *domain;  struct sched *sched;
        struct thread *blocked_on;     // whom it donates to
        uint16_t donors[256];  uint64_t donor_bits[4];  struct list donor_list;
        uint8_t donated_at;            // the bucket of blocked_on that counts this thread
        uint64_t id;
        _Atomic uint64_t cpu;          // §4.8
    };
    struct sched { struct object object; struct lock lock;   // rank 65
                   uint8_t kind, priority; uint32_t quantum_us, budget_us, period_us;
                   uint64_t left_ns, refill_at; struct thread *bound; };

A sched context is bound to at most one thread; `bound` is cleared at thread
end under its lock.

## 3. Interfaces

    [[noreturn]] void block(struct wait_args);  // the wait's lock held, if it has one
    bool claim(struct thread *, uint64_t word_seen, uint8_t reason);   // the CAS
    void finish_wake(struct thread *);                                 // the winner's duties
    [[noreturn]] void schedule(void);

`Machine`: `enter(thread)`, `timer_set(absolute_ns)`, `now()`, `kick(core)`,
`idle()`, `core_start(index)`.

## 4. Behaviour

### 4.1 Entry and exit

The kernel runs with interrupts masked on the core's one stack, from entry to
`enter` or `idle`. A trap saves registers into the current thread's record, then
calls C. There is no kernel preemption and no sleeping in the kernel. An
interrupt in the idle loop is the only maskable kernel-mode interrupt. A kernel
fault is a panic.

amd64: `syscall` does not switch stacks, so NMI, #MC, #DF and #DB run on their
own IST stacks, decide on `swapgs` by reading GS base, not the saved CS, and
may interrupt the entry sequence; SFMASK clears IF, TF, DF, AC and NT;
CR4.FSGSBASE is off.

**Return state** is built from an allowlist. arm64 PSTATE takes from the saved
value only NZCV, DIT, SSBS, TCO and BTYPE (where present); everything else is
EL0 with interrupts enabled. amd64 takes CF PF AF ZF SF DF OF AC ID, forces IF
and the bit 1, forces CS and SS, and zeroes a non-canonical instruction
pointer. FP and vector state is saved on the way in and restored on the way
out, always.

### 4.2 Block, wake, switch

One protocol, model-checked. Each wait has a serial number, so a waker can only
win the wait it saw.

    block(source):                      // source lock held, source not dead
        w = serial+1
        link the wait on the source; wait_pin(source)
        if timed: insert in this core's heap (deadline lock)
        state = blocked
        a = ARMED_CANCELLABLE or ARMED, by the kind of wait
        store wait_word = (w, a)        // seq_cst; the last step
        unlock source
        if kill or (cancellable and cancel)  (seq_cst):  claim((w, a)) -> finish_wake(self)
        schedule()

A waker may claim only a word it read as armed, by CAS on that exact word;
cancel claims only ARMED_CANCELLABLE (pager, fault and `random_read` waits are
not):

| Waker | Holds | Reads the word |
|---|---|---|
| event | the source lock, having found the wait linked | under it |
| deadline | the deadline lock, the node still in the heap | under it |
| kill, cancel | nothing; after storing its mark (seq_cst) | a lockless load (seq_cst), retried if the CAS fails |

The lock and the pinned object are recorded separately: an address wait locks a
bucket and pins the memory, a pager wait locks the memory for a request record,
`random_read` pins nothing.

The cancel mark is consumed only by its thread: `exchange(cancel, 0)` when it
takes a `CANCELED` outcome, whether it claimed itself in `block` or resumes with
that reason. A canceller never clears it (the `flags` form of `thread_cancel`
excepted, on the thread itself).

A wait is armed only after it is on every queue, under the source lock, so
whoever claims it finds it complete. A claim that fails means the wait is over;
a kill or cancel mark stays and the next `block` sees it.

    finish_wake(t):                     // only the claim's winner
        if the source link is still there: lock source, unlink, unlock; unpin(source)
        if in_heap: under that core's deadline lock, remove
        unlink its donation (§4.5)
        set the outcome
        make_ready(t)

An event waker is already under the source lock: it unlinks and unpins there.
The other winners hold no lock when they start. The timer pops and claims under
the deadline lock only, into a batch of at most 32, releases it, then finishes
each. A source that ends walks its waits under its lock, claiming and unlinking;
a wait it cannot claim belongs to a winner that will unlink it, and the pin
keeps the slot until then (M01-2 §2.2).

**Outcomes** are three: results written into the saved registers; **rewind**
(the program counter backed up over the call: arm64 and rv64 4 bytes, amd64 2,
done before any result register is touched, since on amd64 they are also
arguments); or nothing. An operation with out-buffers (`recv`, `call`,
`reply_recv`, `waitset_wait`) is always rewound: the waker records in
`thread->op` what arrived, and the thread completes the call itself on re-entry
(copying out, installing handles). A call already sent is in `thread->op`, so a
rewind never sends it twice. A fault or pager wait writes nothing.

**Switching out** never spins:

    the leaving core: writes to t (after arming, only accounting: `regs` and `op` are
                      the claim winner's); load the next root (M01-3);
                      old = exchange(t.on_core, OFF); if old == ON_WANTED: enqueue or end t
    make_ready(t):    old = exchange(t.on_core, ON_WANTED) if it is ON;  if it was OFF: enqueue or end t

(`make_ready` is a CAS loop: ON becomes ON_WANTED and it returns; OFF stays and
it enqueues.) Exactly one of the two enqueues. A preempted or yielding thread is
enqueued only after the core's last write to it. A core that enqueued the thread
it left onto its own queue picks again before it enters or idles.

**Kill**: store the mark (seq_cst), then read `state` (seq_cst). Under a lock the
killer only **takes** the thread (unlink, CAS the state); ending it (clearing
`sched.bound`, detaching donation, releasing `thread->op`, counting out) is done
after the lock is released, holding none.

| State | Action |
|---|---|
| created | CAS to exited: the winner ends it |
| ready | under the run lock of `queued_core`, if still there: take it. If `queued_core` is none, someone is about to enqueue it or a picker has it, and each reads the mark afterwards (below) |
| running | kick `core` (written before the `state = running` store, both seq_cst, with the mark read after) |
| blocked | claim with reason killed; the winner ends it instead of making it ready (through `on_core` if it is still switching) |
| throttled | take `in_heap` under the deadline lock (below), then end, through `on_core` |
| exited | nothing |

Every path into a ready list reads the mark: **the enqueuer, after its seq_cst
store of `queued_core`, reads `kill` (seq_cst)**, and if set unlinks, unlocks and
ends the thread; a picker reads it after its `ready -> running` CAS. So one side
of each pair sees the other. A killed thread is ended by whoever holds it; it
never needs to be scheduled to die. Every transition out of `ready` is a CAS.

A **throttled** thread is in one heap. Whoever flips its `in_heap` from true to
false under that core's deadline lock owns the move out of `throttled`: the
timer (refill), `sched_configure` or `sched_bind` (made unlimited or rebound),
or a killer. The mover goes through `on_core`, since the throttling core may not
have left the thread yet. The throttling core, after inserting the node and
storing the state, reads `kill` (seq_cst); if set it takes `in_heap` back and
ends the thread, so a kill that found no node yet is not left until the refill.

### 4.3 Run queues

Per core, 256 priorities, higher first, FIFO in one. Enqueue: lock the target's
run queue, store `queued_core` (seq_cst), read `priority` (seq_cst), link at it,
read `kill` and the target's current priority, unlock; end it (§4.2) or kick if
it outranks. A woken thread
goes to its last core if idle, else to the least loaded among the fastest; if
it lands on a busy core while another is idle, one idle core is kicked to
steal; a core marks itself idle before its last look for work. An idle core takes the last-queued thread of the highest priority from
the busiest. Every 2 ms a running core looks for a waiting thread that outranks
its own. Run-queue locks are held one at a time.

### 4.4 Time

The kernel keeps nanoseconds. The timer is one-shot and absolute, set to the
earliest of: the end of the slice (timeshare), `now + left_ns` (budgeted), the
top of the core's heap, 2 ms on while a thread runs, 1 ms on while notify or
reclaim work is queued. An idle core with nothing pending takes no tick.

**Deadlines.** The heap is keyed by `latest` = deadline + leeway, saturating.
On a timer interrupt entries are popped while the top's deadline is not after
now, at most 32, and the timer is set again if more remain. So no wait is woken
later than its `latest`.

**Quantum**: a timeshare thread that uses its quantum goes to the back of its
priority. A fixed thread runs until it blocks, yields or is outranked.

**Budget**, under the context's lock (the charging core takes it too). Looking
at a budgeted context: if `now >= refill_at`: `n = (now - refill_at) / period +
1; refill_at += n * period; left = budget`. A charge saturates at 0. At 0 the
thread is **throttled**: a state of its own, not a wait, with a node in the
heap at `refill_at`. A thread woken with `left` 0 becomes throttled when the
picker looks at its context (under the sched lock), in the picking core's heap. cancel does not touch it and nothing is written to it.
`sched_configure` never refills: a smaller budget cuts `left`; a context that
was unlimited starts full. Making a context unlimited, or binding another to a
throttled thread, makes it ready.

`yield` goes to the back of its priority, charged for what it used.

### 4.5 Priority and donation (decision 53)

`priority` = max(min(context priority, own domain's maximum), highest donor).
Donation is not clamped by the receiver's ceiling.

| Waiting for | Donates to |
|---|---|
| a call a server thread has taken | that thread, until the call ends |
| a call still queued | nobody; `recv` takes the highest-priority queued caller, scanning at most 64 |
| `addr_wait` naming an owner | the owner, until this wait ends |
| a busy page, or a memory's `operator` (M01-3 §2.2) | the operator thread, until this wait ends |

A holder counts its donors by priority (`donors`, `donor_bits`), so adding,
removing and finding the highest are constant time. A donor records the bucket
it was counted in (`donated_at`), and removal and re-counting use that, never its
`priority`, which a chain cut off at 8 links can leave different. A donor that
would be the 65,536th of one priority is not linked. When a holder's priority
changes and it is itself blocked on someone, the change follows the chain, at
most 8 links. One machine-wide donation lock (rank 68) covers `blocked_on`,
the counts and the lists. Calls and replies take it; its cost is in
`kernel.ipc_rtt`. A donor behind a throttled holder waits.

After storing a new `priority` (seq_cst) the donor reads `queued_core`
(seq_cst) and, if set, requeues under that run lock if it is still there; with
the enqueuer's order of §4.3, one of the two sees the other. A running holder
whose priority changes, or a queued one that now outranks what runs, gets its
core kicked.

A thread that ends detaches its donors, 64 a step on the notify queue, clearing
their `blocked_on`; its slot is pinned until the list is empty.

### 4.6 Handover

A thread woken by a call, reply, notice, raise or ring goes to the front of the
waker's queue and runs for the rest of the waker's slice, only between timeshare
contexts of equal priority with no budget, one per core at a time, and only if
one of these holds:

- no core is idle; or
- **the waker is about to block**: the wake is a `call` or a fault call waking
  its receiver, or the reply half of a `reply_recv` waking its caller. The
  waker's core is free at once, so no other core is woken for the heir.

Changed in M2 (owner, 2026-12-28): with the first rule alone, a call and its
reply each woke an idle core, and a round trip cost two inter-core interrupts
and two idle exits.

Under either condition, a waker with no slice left hands nothing over: the woken
thread is placed as any other. Otherwise a pair calling each other would take a
fresh quantum at the front each time a slice ran out inside the kernel.

The second condition is a guess, since the reply may arrive before the caller
sleeps, a `reply_recv` may find a call already queued, or another thread may
outrank the pair. So it is checked on every way out of the scheduler: **if the
core is about to run anything but the heir and the heir is still on its queue
(looked at under the run lock), an idle core is woken to take it, and the core
forgets its heir.** This covers a waker that did not block, one that was
outranked, and one that blocked while something higher was queued. A kill, a
timeout or a cancel that takes the waker off the core leaves the heir at the
front of its priority, where it is picked next unless something higher is queued.

### 4.7 Cores

The boot core starts the others (arm64 PSCI CPU_ON by the conduit BootInfo
names; amd64 INIT, SIPI through a trampoline below 1 MiB that the boot stage
reserves), one at a time, each with its own stack fixed beforehand. A started
core claims itself by CAS on a per-core word; the boot core, after 5 s, CASes
it to abandoned, and the loser parks. It then checks its counter against the
boot core's (amd64: over 16 rounds the boot core reads t0, the new core t1, the
boot core t2; left out and logged only if no round has t0 - slack ≤ t1 ≤ t2 +
slack, with 10 µs of slack; arm64's counter is shared and is not checked), sets its tables and
interrupt controller, and enters `schedule`.

A thread's stack is 16-byte aligned at entry on both arches; a program's entry
code makes what its own calling convention wants of that. amd64 saves FP with
XSAVE (XCR0 = 7).

A core also loads the kernel-only root when the thread it leaves is ending,
before the domain can be reaped. Idle: the core loads the kernel-only root; interrupts stay masked; arm64 `dsb
sy; wfi`, amd64 `sti; hlt; cli`. A kick is an interrupt, so none is lost.

### 4.8 CPU time

One atomic word per thread: bit 63 running; the rest, nanoseconds run, minus
the start time while running. A reader that sees the bit adds `now()`, which may
be later than the time the stopping core took, so each reading is also held at
the highest one given out (a second word, raised by CAS). Each charge is added to
the domain as it is made. Readings never decrease (model-checked).

The reclaim step a core runs is due at an absolute time, so that a thread that
keeps entering the kernel does not put it off.

### 4.9 Randomness

A ChaCha20 generator under a leaf lock, keyed at boot from RNDR, RDSEED or
RDRAND, BootInfo's 32 firmware bytes and the counter; rekeyed after every draw.
Reads wait until a real source has seeded it.

## 5. Concurrency

| Data | Protected by | Ordering |
|---|---|---|
| ready lists, queued_priority | run lock | lock |
| heap, in_heap | deadline lock | lock |
| wait_word | CAS; armed under the source lock | seq_cst store, CAS acq_rel |
| kill, cancel against wait_word and state | atomics | seq_cst store then load on both sides |
| on_core | exchange | acq_rel |
| queued_core against priority | atomics | seq_cst store then load on both sides |
| left, refill_at, bound | sched lock | lock |
| donation | donation lock | lock |

Ranks: source (20, 30, 40, 50, 60) below deadline (75); donation 68 before run
70.

## 6. Limits

256 cores, 256 priorities, donation chain 8, one kernel stack of 16 KiB per
core, 32 deadlines per interrupt, 65,535 donors of one priority on one thread.
No masked loop is longer than a step, the core count, 32 or 64 items or the 8
links.

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| exactly one wake; no thread on two cores; none lost | model: block against event, timer, cancel after re-block, timer after re-block, kill, source end; mutations: arm first, no serial, check kill before arming, enqueue before OFF |
| kill ends every state without scheduling | model over each state, including between ready and queued (mutation: enqueue without reading the mark) and while being throttled; a killed low-priority thread under full load |
| requeue on donation | model: donate against enqueue and steal; store-buffer mode |
| priority order, FIFO, steal | host `Machine`, several cores, scripted |
| budget throttles and refills | host test with a scripted clock, late by less and more than a period; QEMU spinner gets its share |
| donation | host: three-thread inversion, chain, cycle, holder exits |
| deadlines within leeway | host test with a heap of mixed leeways |
| CPU time never decreases | model |
| return state | entry, sp, tls, flags with privileged values; amd64 TF before `syscall` |
| SMP | QEMU with 4 cores: create, yield, kill in a loop for a set count |

## 8. Findings answered

F-kernel-07, -11, -14 (panic: note M01-5), -24, -26.

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1: CAS could win the wrong wait | yes | wait serial; armed last (§4.2) |
| 1 | 2: deadline insert unplaced | yes | before arming, under the source lock |
| 1 | 3: timer path against ranks | yes | claim in a batch of 32, finish unlocked |
| 1 | 4: source freed under a waker | yes | a linked wait pins the source |
| 1 | 5: ready against picker and stealer | yes | CAS out of ready; killer ends the thread itself |
| 1 | 6: on_core honoured only by wakers | yes | exchange handoff; no spinning; written last |
| 1 | 7: throttle reused blocked | yes | its own state |
| 1 | 8: two outcomes cannot carry M2 | yes | three outcomes; `thread->op` |
| 1 | 9: donation requeue cannot find the queue | yes | queued_core and atomic priority |
| 1 | 10: holder ending leaves donors | yes | detached in steps; slot pinned |
| 1 | 11: unbounded priority recompute | yes | counts by priority |
| 1 | 12: deadline key, overflow, bound | yes | keyed by latest, saturating, 32, intrusive |
| 1 | 13: budget arithmetic and protection | yes | whole periods + 1; saturate; in timer list; sched lock |
| 1 | 14: amd64 entry | yes | IST, SFMASK, allowlist |
| 1 | 15: which core to kick | no | `core` written before running |
| 1 | 16: arm64 PSTATE bits | no | kept |
| 1 | 17: not work-conserving | no | kick an idle core; read current under the lock; 2 ms in timer list |
| 1 | 18: late core | no | claim word; 5 s; own stacks |
| 1 | 19: clamping; queued callers | no | stated |
| 1 | 20: CPU time word; counter sync | no | encoding; checked at start |
| 1 | 21: small gaps | no | random leaf; thread lock is stop state; bound cleared; timer absolute |
| 2 | 1: kill missed a thread between ready and queued | yes | enqueuer reads the mark after storing `queued_core`; mutation added |
| 2 | 2: cancel claimed uncancellable waits; mark lost | yes | two armed values; only the thread consumes the mark |
| 2 | 3: donor counts by changing priority | yes | `donated_at` |
| 2 | 4: kill ended threads under locks; throttled arbiter | yes | take under the lock, end after; `in_heap` flip owns it |
| 2 | 5: counter check under TCG | no | interval containment; arm64 unchecked |
| 2 | 6: both sides writing after arming | no | stated |
| 2 | 7: idle with a thread queued locally | no | pick again |
| 2 | 8: lock and pinned object differ | no | recorded separately |
| 2 | 9: releasing an op that holds a delivered call | no | releasing ends the call with `CANCELED` and closes staged handles (M02-1) |
| 2 | 10: woken with no budget | no | throttled at pick |
| 2 | 11: exited row | no | added |
