# LLD M01-2: Objects, handles, budgets

Milestone: [M1](../M01-boot-kernel.md). Reviewer: Fable, because it is lock order and memory safety.
Status: accepted.

## 1. Scope

Object storage and lifetimes, handle tables, accounts and charging, domain end
and reap, long work, the lock order and its check, and the model checker.
[Kernel §2](../../design/kernel.md) gives the rules; [M01-1](M01-1-kernel-abi.md)
the interface.

## 2. Types and ownership

### 2.1 Object header and pools

    struct object {
        _Atomic uint64_t state;     // generation:32, dead:1, pins:31
        _Atomic uint32_t refs;      // handles and holds
        uint16_t kind, reserved;
        struct account *payer;
        struct work_node job;        // destructor queue, linked once ([M02-1 §2.1](M02-1-ipc-waiting.md))
    };

Each kind has a pool: a two-level array of fixed-size slots grown a frame at a
time. A slot's memory is never returned to the frame table, so a stale (index,
generation) pair can always be examined. A slot whose generation reaches the
maximum is retired.

An object has two separate ends:

| | When | What happens |
|---|---|---|
| **ended** (`dead`) | its kind's rule: usually `refs` reaches 0; also `destroy`, `lease_end`, an endpoint's last REPLY | it answers `REVOKED`; the destructor gives its resources back, once |
| **free** | dead and pins 0 | generation + 1; the slot may be reused |

| Word | Means |
|---|---|
| `refs` | handle entries, staged handles of messages, and holds. While it is above 0 the slot holds one pin of its own, so the slot cannot be reused under any entry |
| pins | a core using the object now; a linked wait or wait-set registration; a thread being current on a core; the destructor until it has finished |

A **weak reference** is (kind, index, generation), used by waits, wait-set
registrations, address keys, a memory's pager, a fault endpoint, a badge's
endpoint and a domain watcher's endpoint. To follow one, pin it.

| Hold (counts in `refs`) | On |
|---|---|
| a mapping | its memory or window |
| a stream attachment | its memory |
| a thread's binding | its sched context |
| a counter | its page memory |
| a doorbell | its signal |
| a thread, until it has ended | itself |
| a thread | its domain |
| a domain, until its reap is done | itself |

A wait is not a hold: an object ends with waiters on it, and they are woken with
`REVOKED`. A wait-set source ending is reported as gone.

### 2.2 Operations

    bool pin(weak):    CAS state: generation equal, not dead -> pins+1 (acquire)
    void wait_pin(o):  pins+1 for a link made under o's lock while o is not dead
    void unpin(o):     pins-1 (acq_rel); if that left dead and 0 pins: free the slot
    void end(o):       CAS state: not dead -> dead, pins+1 (acq_rel); winner queues the destructor
    bool hold(o):      refs: increment if not 0 (CAS); caller has o pinned
    void drop(o):      refs-1 (acq_rel); if 0: end(o) if the kind ends so; then unpin the refs' pin
    destructor(o):     release resources in steps; at the end, unpin its own pin

Exactly one transition reaches (dead, 0 pins): after `dead`, `pin` fails, and
`wait_pin` is made only under the object's lock after checking `dead`; `hold`
fails once `refs` is 0; a holder of a ref implies the refs' pin is there. So no
claim word is needed. `end` takes its pin in the same CAS that sets dead, so
the destructor cannot see the slot freed under it.

A hold is taken only by `hold`, which can fail: an operation that looked the
object up and found that the last handle closed meanwhile answers `REVOKED`.
A link onto an object (a mapping record, an attachment) is made under that
object's lock after checking `dead`, as a wait's is, so an end that walks the
links misses none.

A drop is always on a slot that cannot have been reused, because the dropper's
ref kept the refs' pin.

This replaces the claim by atomic maximum of kernel §2.3, which that section
now says.

**Counted rights.** An endpoint counts entries and staged handles with REPLY;
it ends at 0. A domain counts entries with MANAGE **in the tables of its
ancestors** (the account tree), and staged ones sent by an ancestor; when that
count falls to 0 the domain is killed (the first domain is exempt). So two
domains holding each other keep nothing alive.

### 2.3 Handle tables

One per domain: a directory frame naming frames of 128 entries; the table stops
at 15,456. An entry also has an **entry kind**, the object's pool kind except
for a reply token ([M02-1 §2.2](M02-1-ipc-waiting.md)), which lookups match and
the entry hook receives.

    struct entry { uint64_t slot_generation, object_generation; uint32_t index, rights; uint16_t kind, entry_kind; uint8_t pad[4]; };  // 32 bytes

Protected by the domain's handle lock (a leaf), which also holds the `closed`
flag. Free slots form a list through the entries. A value is current if its
slot is occupied with that generation; anything else, a reserved slot included,
is `BAD_HANDLE`. **Lookup**: lock, check the value, copy the entry, pin the
object (failure: `REVOKED`), unlock. The result is a `struct pinned` released
through the cleanup attribute; a debug build counts these per core (not the
longer-lived pins of waits, current threads, refs and destructors) and panics
if any are left on the way out of the kernel. The common entry looks up all of an
operation's handles before it checks any rights.

**Install** reserves all slots first (table frames are allocated and charged
before the lock is taken) and then fills them. Both fail with `REVOKED` if the
table has been closed by reap; `fill` then drops the ref it was given.

### 2.4 Accounts

    struct account { struct account *parent; uint64_t limit, used; uint32_t children; bool dead; };

In bytes (a frame is 4096), under one machine-wide account lock (a leaf; its
cost gets a benchmark). The record has its own pool and outlives the domain.
**Domains nest at most 32 deep** (`domain_create` answers `LIMIT`), so every
walk up the tree is bounded: charges, refunds and the ancestor test of §2.2.
Creating a child adds its limit to the parent's `used` (`BUDGET` past the
parent's limit), so what a subtree can take is bounded by its root.

- A frame taken for a domain, and each pool object's size, are charged to the
  account that was asked; the object records it.
- When a domain has been reaped its account is marked dead: the unused part,
  `limit - used`, goes back up (by `uncharge` on the parent), and `limit` becomes
`used`. A later charge to it
  (a fault on memory handed elsewhere) fails with `BUDGET`, which a fault shows
  as no-memory.
- `uncharge(a, n)` lowers `a->used`; if `a` is dead it lowers `a->limit` too and
  repeats on the parent, up through dead ancestors.
- An account is freed when dead, `used == 0` and `children == 0`; it then
  lowers its parent's `children`.
- `charge` may be called with any lock below the leaves held. A pressure
  threshold it crosses is a deferred raise (§5.1).

Pool frames come from the free frames and are charged by the object's bytes, so
after churn pools can hold more than is charged: at most the peak of each kind,
summed. Accepted for RC1 and reported in `status`.

## 3. Interfaces

    struct pinned handle_get(struct domain *, uint64_t value, uint32_t kinds, uint32_t *status);
    uint32_t handle_reserve(struct domain *, unsigned n, uint32_t slots[]);
    uint32_t handle_fill(struct domain *, uint32_t slot, struct object *, uint32_t rights, uint64_t *value);
    uint32_t handle_close(struct domain *, uint64_t value);
    uint32_t object_new(uint16_t kind, struct account *, struct object **out);   // refs 1, not yet visible
    uint32_t charge(struct account *, uint64_t bytes);  void uncharge(struct account *, uint64_t bytes);

An object is made whole before it can be found: filled, then its entry
installed. A failure part-way drops the one ref.

## 4. Behaviour

### 4.1 Domain state

One atomic word holds the state and the count of its threads:

| State | Meaning | Leaves by |
|---|---|---|
| live | | kill, last thread out, fault with no endpoint, or the MANAGE rule: CAS to walking, whose winner queues the reap job |
| walking | the job is marking threads | job: to waiting if threads remain, else reaping |
| waiting | threads still ending | the thread that counts out last: CAS to reaping and queues the job |
| reaping | | job: dead |
| dead | | |

So the job is queued at one place at a time. A walking job that finds no threads left goes to reaping and
pushes itself again on its own core. The rule that keeps it so: a job
is **popped from its queue before** any step that lets another party queue the
object (the CAS to waiting, the drop of the domain's ref on itself). A
destructor's notify part and reclaim part use the one link in turn. `thread_create` counts in by CAS
that requires live, and links the thread, both under the domain's **thread list
lock** (a leaf). A last thread's count-out does `1 → 0` and `live → walking` in
one CAS.

**Kill** is that one CAS and a queue push: constant time, whatever the domain.
The job then walks the thread list 64 at a time, keeping its place with a
cursor node, under the list lock only to pin each thread, then marks and wakes
it (M01-4 §4.2); this phase is on the notify queue. Running threads also
check the domain's state at every entry and tick, and their cores are kicked.

A thread counts out after its core has left the domain's address space
(M01-3 §4.5).

### 4.2 Reap

In steps, each bounded: (1) set `closed` under the handle lock and close
entries, 64 a step; (2) set the space closed under the domain lock and remove
mappings; (3) free page tables, 64 a step, and the address-space id (M01-3); (4) free the
handle table, 64 frames a step, mark the account dead, set dead, post DOMAIN_GONE, drop the
domain's ref on itself. `domain_info` answers cause 0 until then.

`copy` into a domain, `map`, `unmap`, `protect` and `ports_grant` on another
domain check the closed flag and the state under the lock they change under,
and answer `REVOKED`.

### 4.3 Long work

The kernel is not preemptible and keeps no per-thread kernel stack. The work
queues link **work nodes**, each with its own step: an object embeds one for its
destructor, and some a second ([M02-1 §2.1](M02-1-ipc-waiting.md)).

**Destructors and reap jobs** go on the queueing core's own two queues, which
need no lock: **notify** (the part others are waiting on: waking with
`REVOKED`, doorbell gone bits, counter `gone`, cancelling a call, answering a
dropped token, resuming a stopped thread) and **reclaim** (memory, tables,
entries). Up to 8 notify steps run at each kernel exit; one reclaim step at each tick.
An idle core drains both. A core with either queue non-empty keeps its timer
running. A step that
does not finish leaves its job at the head with its progress in the object.
A core releases the thread it is leaving (M01-4 §4.2) before it runs a step.

**Operations that must have finished on return** (`unmap`, `protect`,
`mem_resize`, `mem_create` of eager memory, `mem_supply`, `mem_dirty`,
`mem_evict`, `destroy`, `lease_end`) **restart**: one step, then, if more
remains, the arguments are advanced or the progress recorded, the program
counter is backed up over the call, and the thread returns to user mode, where
interrupts are taken and it may be preempted. It enters again and continues.

What a restarting call keeps is in one record, `thread->op`: the call number,
the arguments it was left with, references or a cursor it holds, and counts
accumulated so far. It is released when the call completes, when the thread
ends or is held at a Stop, and when the thread enters with any other call or
arguments. A call that resumes without it starts again from its arguments. Nothing else
is held across a return to user mode. A range is never remembered as "what is
left": freed addresses may have been mapped again. A restarted call checks its
handles again, so it may answer `REVOKED` half done.

A step is at most 64 pages or 2,048 simple operations. Closing a handle never
does more than queue.

## 5. Concurrency

### 5.1 Lock order

Ranks, outer first. A core takes a lock only if its rank is greater than that
of every lock it holds; equal ranks are never held together.

| Rank | Lock |
|---|---|
| 10 | lines |
| 20 | address-wait bucket |
| 30 | domain (mappings, page tables) |
| 35 | stream |
| 40 | memory object, window |
| 45 | IOMMU unit |
| 50 | source: signal, counter, line, endpoint, thread watchers, domain watchers |
| 55 | call |
| 60 | wait set |
| 65 | sched context |
| 68 | donation |
| 70 | run queue |
| 75 | core deadline queue |
| 80 | thread (stop state) |
| 90 | leaves: frame table, contiguous pool, pool free list, handle table, domain thread list, account, lease, ASIDs, wall clock, random, log, console |

No leaf is held while another lock is taken. No frame allocation, user-memory
access or last drop happens under an endpoint, handle-table or wait-set lock.
Posting notices detaches the watcher list, releases, then posts.

**Deferred raise.** Code that must raise a signal from under a leaf or a higher
rank (the log, a pressure threshold, lease notices, a destructor) puts the
binding on the core's pending list, drained at kernel exit and tick: the notify
queue (§4.3). A binding has a queued flag under its owner's lock; the core that
sets it owns the link, and the binding's table stays allocated while listed.
The drain clears the flag before it raises, so a trigger during the drain lists
it again. A binding holds its signal weakly
([M02-1 §4.6.1](M02-1-ipc-waiting.md)).

A lock is a ticket lock carrying its rank; a debug build keeps a per-core stack
of held ranks and panics on a violation. Every spin with interrupts masked
serves cross-core requests (M01-3 §4.5), the console lock excepted.

### 5.2 Atomics and the model checker

The protocols of §2.2 and §4.1, M01-4's block, wake and switch, the ring and
CPU time are written over `lib/check/mc.h`: `mc_load`, `mc_store`, `mc_cas`,
`mc_fetch_*` and `mc_fence`, each with its ordering. In the kernel they are the
C11 operations (`refs`: increment relaxed, decrement acq_rel). In a model build
each is a scheduling point; the checker runs the model's threads as host
threads under one baton and explores choices depth-first with a bound on forced
switches (default 3) and on steps.

It has two modes: sequential consistency, and **store buffers** (each thread's
non-seq_cst stores wait in a FIFO whose flushing is a scheduling choice), which
shows a missing seq_cst in the store-then-load pairs. Neither shows everything
arm64 may reorder; the orderings are argued per protocol and stressed in QEMU.

Each model has seeded mutations, and the test is that the checker fails on each.

## 6. Limits

| Limit | Value |
|---|---|
| handles per domain | 15,456 |
| pins per object | 2³¹ - 1 |
| step | 64 pages or 2,048 operations |
| objects | bounded by budgets |
| domain nesting | 32 |

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| one destructor; no reuse while pinned or referenced | model: unpin, end, drop, hold and pin racing, with reuse; mutations: hold that can rise from 0, `end` without its pin |
| a job is on one queue | model (`ReapModel`) with the link; mutation: transition before the pop |
| lookup against close and destroy | model |
| reap once, after the last thread; foreign operators refused | model (`ReapModel`): spawn from outside, exit, two killers, `copy` in, `map` |
| accounts balance and never exceed the root | host test: every create and failure path; death with objects held elsewhere |
| all-or-nothing install | host test with the budget failing at each slot |
| no cycle keeps a domain | host test: two domains holding each other, then the creator closes |
| `thread->op` released | kill a thread in each restarting call |
| lock order | debug ranks in every test; a deliberate inversion panics |

## 8. Findings answered

F-kernel-03 (decision 52), -04, -12, -17, -18.

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1: refs rising from zero; drop on a reused slot | yes | ended and free split; `hold` can fail; the refs pin keeps the slot (§2.2) |
| 1 | 2: thread-domain and self holds missing; job linked twice | yes | holds added; a thread pinned while current; one job per destructor, two-named phases of the reap state |
| 1 | 3: foreign operations race reap | yes | closed flags and state checked under the changing lock (§2.3, §4.2) |
| 1 | 4: kill unbounded and unlocked | yes | kill is a CAS and a push; the job walks under the thread list leaf |
| 1 | 5: create against last exit | yes | one state-and-count word (§4.1) |
| 1 | 6: wait against ended source | yes | a linked wait holds a pin; the slot cannot be reused; the destructor skips waits it does not win |
| 1 | 7: exiting slot reused while running | yes | core pins current from switch-in to switch-out |
| 1 | 8: accounts over-commit and dangle | yes | bytes, one lock; limit becomes used at death; freed only at zero |
| 1 | 9: rank violations | yes | sources at 50; watchers detached before posting |
| 1 | 10: MANAGE cycles | yes | only ancestors count (§2.2); M01-1 and kernel.md follow |
| 1 | 11: reap queue delays notices | no | notify and reclaim queues; no lock; release before a step |
| 1 | 12: raises under leaves | no | deferred raise |
| 1 | 13: staged handles in counts | no | counted |
| 1 | 14: address key generation | no | keys are weak references |
| 1 | 15: pool slack | no | bound stated and accepted |
| 1 | 16: handle details | no | current-value rule; all lookups before rights; allocate before lock |
| 1 | 17: restart state; destroy returns unmapped | no | `thread->op`; destroy and lease_end restart |
| 1 | 18: model checker | no | no fetch_max now; store-buffer mode; refs orderings; kernel.md updated |
| 2 | 1: job linked on two queues | yes | popped before any transition that lets it be queued; in the model, with a mutation |
| 2 | 2: unbounded walks up the account tree | yes | domains nest at most 32 deep (`LIMIT`); M01-1 and kernel §2.8 |
| 2 | 3: notify queue drains too slowly | no | a step budget per exit; in the timer list; idle drains both |
| 2 | 4: hold on an ending window | no | links are made under the object lock after checking dead |
| 2 | 5: thread-walk cursor | no | a cursor node |
| 2 | 6: deferred raise listing | no | pending flag; binding pinned while listed |
| 2 | 7: operator spin | no | waiters block (M01-3 §2.2) |
| 2 | 8: pin count, weak list, account storage, lock cost | no | stated |
