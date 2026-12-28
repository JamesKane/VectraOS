# LLD M02-1: IPC and waiting

Milestone: [M2](../M02-ipc-objects.md). Reviewer: Fable, because it is centred on
shared-memory and lock-order concurrency.
Status: accepted

## 1. Scope

Endpoints, badges, calls, reply tokens, kernel notices, handle transfer, the
blocking operations of [M01-1 §3.4](M01-1-kernel-abi.md) (32-55), Signal,
Doorbell, address wait, Counter, Wait_Set, deadlines, donation and handover.
It takes in M02-2 (wait objects).

It builds on, and does not repeat: the block, wake and kill protocol
([M01-4 §4.2](M01-4-execution.md)), donation and handover (M01-4 §4.5, §4.6),
object lifetimes, handle tables and work queues ([M01-2](M01-2-objects.md)),
user access and pagers ([M01-3](M01-3-memory.md)), and the operation table and
layouts (M01-1).

Not here: debug stop, domain watch beyond its notice, paged memory beyond how
its requests travel, rings (kernel §3.11).

## 2. Types and ownership

### 2.1 Objects

| Object | Lock (rank) | Holds | Ends when | Counted rights |
|---|---|---|---|---|
| Endpoint | own (50) | refs on linked notices | its last handle with REPLY goes, staged ones included | REPLY |
| Badge | its endpoint's | a weak endpoint; a ref on itself while its notice is linked | its last handle with CALL goes, or `destroy`: one `end` | CALL |
| Call | own (55) | staged handle refs; a ref on itself for each link (queue, notice, timer) | it is DONE and unreferenced | none |
| Signal | own (50) | nothing | refs 0 | none |
| Doorbell | none (immutable) | a ref on its Signal | refs 0 | none |
| Counter | own (50) | its page Memory | refs 0 | SIGNAL |
| Wait_Set | own (60) | a pin on each registered source | refs 0 | none |
| Watch (domain watch) | the domain's watcher lock (50) | a weak endpoint | delivered, or the domain or endpoint goes | none |

"Ends" is M01-2 §2.2's end. A Counter whose SIGNAL count reaches 0 does not end:
its status becomes `gone`. A badge that has ended answers `REVOKED`, so a copy
that raced the last close yields a dead handle.

All are pool objects charged to the maker (M01-2 §2.4). Nothing that must be
delivered is allocated when it happens: every notice is a node inside an object
that already exists (§4.4).

**Work items.** M01-2 §4.3's two queues link **work nodes**, not objects: an
object embeds one for its destructor, and Signal and Counter embed a second,
`walk`, so the two are never one link. A walk node is queued only by whoever
sets `walking` under the object's lock; it holds a pin; its step clears
`walking` under that lock as it finishes. This changes M01-2 §2.1 and §4.3
and `object.c`: the queues link nodes, each with its own step.

### 2.2 The call

One object per call, of kind `PENDING`. It is what a `PendingCall` handle names,
and also what a reply token names. A handle entry (M01-2 §2.3) has the object's
pool kind and its own **entry kind**, which `handle_fill` takes, lookups match
and the kind's entry hook receives: the server's entry is of entry kind `REPLY`.
Neither entry has GRANT, so neither can be copied or sent: each exists at most
once. The hook runs with no lock held, except the +1 of a token filled under
the call lock (§4.1), and the +1 hook of a call entry does nothing.

    struct call {
        struct object object;
        struct lock lock;                 // rank 55
        uint8_t state;                    // QUEUED, TAKEN, DONE, COLLECTED
        bool linked;                      // on the endpoint's queue
        bool token_live;                  // a token entry names it
        uint32_t status;                  // the outcome, set once, with DONE
        struct weak endpoint, badge;      // badge: none for a direct call
        uint64_t cookie;
        uint64_t deadline;  struct timer timer;   // and the core whose heap has it
        uint8_t priority;                 // the caller's when it sent
        struct thread *waiter;            // sync and fault calls: the blocked caller
        uint64_t serial;                  // of the wait that waiter armed
        struct weak holder;               // the thread that took it (donation)
        uint64_t token;
        struct list_node queued, notice;  // on the endpoint
        struct vx_msg msg;                // the request until taken, then the reply
        struct object *staged[3];         // refs for the handles in msg
    };

`waiter` is dereferenced only under the lock while the call is not DONE: a
caller that dies abandons the call, under that lock, before it is freed.

A sync call holds its ref from `thread->op`; an async one from the `PendingCall`
entry. The server's token entry holds one. Each link holds one. A call is
charged to the caller's account.

A **fault call** is a call whose waiter is the faulting thread and whose message
the kernel writes; if the record cannot be allocated the domain dies with cause
fault. A **pager request** is a call with no waiter and no handle. It names its
memory weakly and the page index, never the request record of M01-3 §4.4: after
the call is DONE and its lock released, whoever made it so locks the memory,
looks the record up by page, and acts only if it still names this call.

### 2.3 Timers

The per-core deadline heap of M01-4 §4.4 holds `struct timer` nodes (deadline,
latest, a kind), embedded in threads and calls, keyed by `latest`. It is a
treap: M1's leftist heap found the node to remove by search, which many equal
keys made linear and deeply recursive. A thread's
node serves budget throttling and every wait's deadline except a call's; a
call's deadline is its own node, so that it bounds the call whether or not
anyone is waiting.

**Heap membership holds a ref** on a call. Whoever turns `in_heap` from true to
false under that core's deadline lock (the timer's pop, or a remover) owns that
ref. The interrupt pops at most 32, releases the deadline lock, and only then
takes call locks and drops refs.

## 3. Interfaces

M01-1 §3.4 and §3.5 give the operations, rights and layouts. This design adds
and changes nothing in them. Choices they leave open:

| Question | Answer |
|---|---|
| status of a queued call whose endpoint ends | `REVOKED` |
| status of a taken call whose token is closed unanswered, the server's death included | `CANCELED` |
| donation for `call_start` | none: no thread is blocked on it. It gets donation only through `call` |
| a badge-gone notice and calls already queued through that badge | the notice goes first (notices are ahead of calls); a server ignores calls with a cookie it has dropped |
| `recv` choice among queued calls | highest recorded priority among the first 64, else the oldest |
| `addr_wait` on a page that is absent | it is filled first, as a fault would fill it; a paged hole requests the page and the call restarts |

## 4. Behaviour

### 4.1 The call state machine

    QUEUED --take--> TAKEN --reply--> DONE(OK) --collect--> COLLECTED
    QUEUED --timeout|cancel|caller gone--> DONE(TIMED_OUT|CANCELED)
    QUEUED --endpoint ends, badge gone--> DONE(REVOKED)
    TAKEN  --timeout|cancel|caller gone--> DONE(TIMED_OUT|CANCELED)   + call-gone notice
    TAKEN  --token closed--> DONE(CANCELED)

`state` changes only under the call's lock. DONE is entered once. `linked` and
the queue links change only under the **endpoint's** lock (with the call's).
**No ref is dropped under an endpoint or call lock**: every path below moves the
refs it disposes of into a local array and drops them after its last unlock,
because a drop can end an endpoint or a badge and take rank 50.

**Whoever sets DONE removes the timer**, under the call lock (55, then 75), and
if it turned `in_heap` false drops that ref after its last unlock; if the timer
was already popped, the popper drops it. This holds for every path below: reply,
late reply, token close, gone badge, destructor and abandon. A finished call is
never held until its deadline.

**The one rule for a blocked caller.** Whoever would make a sync or fault call
DONE, other than the caller itself, must first claim the caller's wait (M01-4
§4.2) by CAS on `serial`. If the claim fails, the caller has been woken for
another reason (kill or cancel) and it ends the call itself; the other party
leaves `state` as it is and, if it is a reply, answers `REVOKED`. So a server
that got `OK` knows that the caller will see the reply, and a caller that saw
`CANCELED` knows that no reply was accepted. (The one exception is the caller
dying after the claim: nobody sees anything.)

**The deadline is a fact, not an event.** A call whose deadline has passed is
ended as `TIMED_OUT` by whoever looks at it under its lock: a reply that arrives
late but before the interrupt claims the waiter, sets `DONE(TIMED_OUT)`, takes
off the donation and wakes it, owes no notice (the token is consumed), and
answers `REVOKED`.

**Send** (`call`, `call_start`, a fault):

1. Copy the message once; check `words` and `handles`; look up each handle with
   GRANT and `hold` its object (staged refs, counted rights included). Any
   failure drops what was staged; nothing is sent.
2. A cancel mark pending on a `call`: consume it, answer `CANCELED`, send nothing.
3. Allocate and fill the call. `call_start` also reserves and fills its handle.
4. Lock the endpoint, then the call. Endpoint closed, or the badge `gone`:
   `REVOKED`. Else link at the tail, insert the timer, and for a sync call arm
   the caller's wait (the source is the call). Wake one receiver. Unlock.

**Take** (`recv`):

1. Check the output buffer and populate its pages. Nothing is pinned until
   memory can be pinned (M01-3 §4.3), so another thread may still change the
   mapping before step 4. Try to reserve one handle
   slot for the token and up to three more; remember a failure.
2. Lock the endpoint. Closed: `REVOKED`. A notice: unlink it and deliver it
   (§4.4), whatever step 1 came to. Else scan calls, locking each: one that is
   DONE, or whose badge is gone, is unlinked (a gone badge's is ended
   `REVOKED`, by the one rule) and passed over. A badge is gone if its weak
   reference will not pin, or its `gone` is set. Choose the best of those left. One pass
   unlinks at most 8; after the eighth, unlock and restart the call.
   If there is none but the queue is not empty, unlock and restart the call. If
   step 1 failed for the token, answer that status (`BUDGET`, `NO_MEMORY` or
   `LIMIT`) and leave the call queued. Else `QUEUED → TAKEN`: unlink. Still
   non-empty and receivers waiting: wake one more.
3. Release the endpoint lock, **keep the call's**. Move `msg` and the staged
   refs out to the taker, set `holder`, `token`, `token_live`, fill the token
   slot (a leaf lock) and donate (M01-4 §4.5). Unlock.
4. With no lock: copy the message out and install the staged handles in the
   reserved slots (all of them; if fewer slots were had than `handles`, none:
   flag 2 is set, the words zeroed, the refs dropped). Unreserve the rest. The
   copy-out cannot fail: step 1 resolved and pinned the output pages
   (M01-3 §4.3), and the copy goes through the pins, whatever the mapping has
   become. `call_result`, a woken `call` and `waitset_wait` write the same way;
   an output that can no longer be pinned takes nothing (`call` loses the reply,
   M01-1 §3.2). A receiver that sleeps on a pager for its pages wakes another
   first.

Whoever ends the call after step 3 finds it either not yet taken or fully taken:
the refs have one owner, the donation is linked, and the token a call-gone names
is filled. An end between 3 and 4 is harmless: the server gets the message, its
token names a DONE call, and the notice follows.

Nothing to take: arm a wait on the endpoint under its lock and sleep. A woken
receiver is rewound and takes from step 1: it is handed nothing, so nothing is
lost if it does not run. Because an arrival wakes only one, **the duty passes
on**: a receiver woken for an arrival that does not take it wakes another while
the queue is non-empty. That is: killed, `thread->op` released, step 1 or the
output buffer failing, another `recv` there first, and **before** it blocks on a
pager for its output page.

**Reply** (`reply`, the first half of `reply_recv`):

1. Look up the token (entry kind `REPLY`). A fault call's verdict is checked
   first (`INVALID`, and the token stays). Copy the message once and stage its
   handles; on failure the token stays.
2. Lock the call. Clear `token_live`. Not TAKEN, past its deadline (above), or
   the claim fails: `REVOKED`; the token is consumed and the staged handles
   dropped. Else the message and staged refs move into the call, `DONE(OK)`,
   take off the donation. Unlock, close the token entry, finish the wake or
   signal the `PendingCall`'s watchers.

`reply_recv` checks the receive output buffer before it replies, and records
"reply done" in `thread->op`, so a rewound receive half does not reply again.

**Collect**: the woken caller (rewound, with the call in `thread->op`), or
`call_result`, resolves its output, then under the call lock moves `msg` and the
staged refs out and sets `COLLECTED` (one collector; another gets `REVOKED`).
Then it reserves slots, copies out and installs; if it cannot reserve them it
gets that status and the handles are dropped (M01-1 §3.5). `call_result` then
ends the object: further calls get `REVOKED`.

**Abandon** (`call_cancel`, the `PendingCall` entry closing, a sync caller's
kill, cancel or `thread->op` release, a timeout): pin the endpoint; lock it (if
pinned), then the call. DONE or COLLECTED: nothing. QUEUED: unlink, if the
endpoint is locked; if the endpoint could not be pinned the call stays linked,
and the destructor or a scan, which hold the endpoint's lock, unlink it when
they see DONE. TAKEN: if `token_live` and the endpoint is locked and not closed,
link the notice node. Set DONE and the status, move the staged refs out, take
off the donation. Unlock, drop.

**The token closes** (close, or the server's reap): the entry hook of entry kind
`REPLY` locks the call, clears `token_live`; TAKEN: claim the waiter if any (if
the claim fails the caller ends it), `DONE(CANCELED)`, wake.

**Fault calls.** The replier, after its claim, applies the verdict: retry does
nothing, resume writes the pc, end thread marks it, end domain kills the domain
with the word. A fault call that ends `CANCELED` or `REVOKED` (token closed
unanswered, endpoint ended) is as if there were no endpoint: the domain dies.

### 4.2 Handle transfer

Staging takes one ref, and for counted kinds one count, per handle, before
anything is visible. From then the handles travel with the message, have one
owner at every moment (the sender, then the call under its lock, then the taker
or collector), and are disposed of exactly once by that owner: installed, or
dropped with no lock held. Installation fills slots reserved before the commit,
so it cannot fail. A domain's MANAGE count is carried only if the sender is an
ancestor (M01-2 §2.2).

### 4.3 Badges

`badge_create` needs REPLY. A call through a badge records the badge (weakly)
and its cookie and goes to its endpoint; `recv` sets flag 4. The badge ends
once, by whichever comes first: the CALL count reaching 0, or `destroy`. The
winner of that `end` pins the endpoint, locks it, sets the badge's `gone`, and
if the endpoint is not closed links the badge's notice node (the badge holding
itself) and wakes a receiver. `gone` is read under the same lock by send and
take, so **no call through a badge is delivered after its notice**, and a server
may give the cookie to someone else once it has the notice: calls still queued
through a gone badge end `REVOKED`.

### 4.4 Notices

| Tag | Node is in | Posted by |
|---|---|---|
| 1 badge gone | the badge | §4.3 |
| 3 call gone | the call | abandon of a TAKEN call whose token is live |
| 4 domain gone | the watch record, allocated by `domain_watch` and charged to the watcher | reap; `domain_watch` itself if the domain is already dead |

Notices are a FIFO on the endpoint, delivered before any call, to whichever
receiver comes. They need no handle slot, no charge and no allocation, so none
is dropped while the endpoint lives. **Every link onto an endpoint checks
`closed` under its lock** (M01-2 §2.2) and otherwise disposes of the node. A
call-gone names the token value recorded at take; a slot's generation moves when
it is reused, so it can name no other call.

### 4.5 Waits and why none is lost

Every wait follows one shape: **the condition is tested and the wait armed under
the lock that every change to the condition also holds while it looks for
waiters.** So a change either is seen by the test or finds the wait armed.

| Wait | Condition | Lock | The change is made |
|---|---|---|---|
| `signal_wait` | bits in mask | the signal | under it |
| `counter_wait` | value ≥ threshold or status set | the counter | under it |
| `waitset_wait` | some registration ready | the wait set | by the source, holding source then set |
| `recv` | a notice or call queued | the endpoint | under it |
| `call` | the call is DONE | the call | under it |
| `addr_wait` | word = expected | the address bucket | by user space, then `addr_wake` takes the bucket |
| pager, fault | the request answered | M01-3 §4.4; the call | under them |

A thread that wakes with `TIMED_OUT` or `CANCELED` takes no event: event wakers
claim before they consume (a signal's bits are cleared only after the claim).

**Poll** (deadline 1) tests and answers `WOULD_BLOCK` without arming. A deadline
already past arms nothing and answers `TIMED_OUT`. A pending cancel is consumed
by a cancellable wait before it arms.

**Signal.** `raise` ORs the bits, then walks the waiters in arrival order: for
each whose mask meets the bits, claim, give it `bits & mask`, clear those,
unlink. It stops when no bits are left or the list ends. **Bounded**: at most 32
waiters are looked at inline; if more remain it leaves a cursor node in the
list, sets `walking` and queues the signal's walk node on the notify queue,
whose step does 32 more. While `walking`, further raises only OR their bits and
set `again`, which makes the walk **finish its pass and then make one more** from
the head (starting over at once would let repeated raises of a bit nobody takes
keep the walk from ever reaching a later waiter). A waiter that links
while a walk is pending tests the bits itself under the lock, so it needs no
walk.

**Counter.** `counter_signal`, **all under the counter's lock**: check that the
value does not fall and that the status is set once (`BUSY`); write the **status
to the page first**, then the value (release), so a reader that sees the value
also sees the status that came with it. It then walks its waiters as a signal
does, waking those whose threshold is reached, or all if the status is set, and
tells its wait sets. A walk in steps passes every waiter, since no waiter uses
anything up, and a signal that arrives during it makes one more pass. A falling
value and a second status are both `BUSY`; a status of 0 sets none, so the
value still rises after a status. The SIGNAL count reaching 0 (the entry hook,
no lock held) takes the lock and sets status `gone` by the same path, unless a
status is already set, which stays. The page is a kernel-owned Memory whose
`counter_page` handle has no MAP_WRITE. As a Wait_Set source its event bits are
1.

**Doorbell.** `doorbell_ring` raises the ring bits on its signal. Its destructor
(last handle, domain death included) raises the gone bits, from the notify
queue.

**Address wait.** A fixed table of 256 buckets, each with a lock (rank 20) and a
FIFO of waiters carrying the key (weak memory, offset) and an arrival number.
`addr_wait`: resolve the page under the domain lock (filling it), giving the key
and so the bucket; unlock; lock the bucket, then domain and memory (30, 40);
resolve again **without filling**, and if the page is absent or the address no
longer gives that key, unlock and restart; compare the word, link, arm. The
linked wait pins the memory. `owner` donates (M01-4 §4.5). `addr_wake(count)`
takes the bucket, notes the latest arrival number, and walks: at most 64 nodes a
step, then it leaves a cursor node in `thread->op` and restarts the call, waking
no waiter that arrived after it began. A waker killed half way takes its cursor
off (the op's release, under the bucket lock): the wake is cut short, as if it
had died just before. `thread_exit` does the same walk, waking all, before the
thread is marked exited. Waiters of other keys in the same bucket cost a walk
extra steps; that is accepted.

**Ending a rewound wait.** One that ended with `TIMED_OUT`, `CANCELED` or a
source's end is completed by the common entry, from the wait's reason, before it
looks up any handle: so a source that ended answers `REVOKED`, though the handle
has gone, and the operation's `thread->op` is released.

**Waking a killed thread.** The winner of a wake ends a killed thread instead of
making it ready. A winner that holds a source's lock (an event) may not, since
ending takes locks of lower rank: it queues the thread's own work node on the
notify queue.

**Cancel.** `thread_cancel` sets the mark and claims a cancellable wait (M01-4
§4.2). The thread consumes the mark.

### 4.6 Wait_Set

A set has at most 63 registrations; a source at most 8 sets. Each is a record of
its own, charged to the set's account when it is made (63 do not fit the set's
slot). A registration is
(source weak, pinned; mask; cookie; threshold; `level`; a generation of its
slot). `level` is the source's condition as this set sees it: the source writes
it, under both locks, on every change that can alter it (raise, take of bits,
queue empty or not, call DONE or collected, counter signal, domain or thread
end). So `waitset_wait` reads only the set.

- **Watch**: lock the source (dead: `REVOKED`), then the set; add or replace;
  compute `level` at once. Both full: `LIMIT`.
- **Remove**: under the set lock take a **second pin** beside the
  registration's own (the slot is certain while that one exists, ended or not)
  and note the slot's generation; unlock; lock source, then set; if the
  generation is the same, unlink and drop the registration's pin; drop the
  second **after both unlocks** (it may be the last, and free the slot). This
  works on a dead source. A registration already marked gone has no pin and no
  link: it is cleared under the set lock alone. By cookie (source 0) it does
  this for each match, one a step.
- **Wait**: under the set lock collect up to `max` registrations with a nonzero
  `level`, starting where the last wait stopped; none: arm. A source that makes
  a level nonzero claims the armed waiter. The woken wait is rewound and
  collects again. A second waiter is `BUSY`. Output is checked before anything
  is consumed, and a `gone` registration is removed only after it was copied.
- **A source ending**: its destructor, holding the source lock, takes each set's
  lock in turn, marks the registration gone, unlinks it from the source, wakes,
  and drops the pin. At most 8, so it is one step.
- **A set ending**: its destructor removes registrations one a step, as Remove.

### 4.6.1 Bound signals

`pressure_bind` and `log_watch` bind a signal to something that happens under a
leaf lock, so the raise is deferred (M01-2 §5.1). A **table** of 16 bindings is
under its owner's lock: an account's (made by its first `pressure_bind`, and
charged to it) or the log's (static). A binding holds its signal **weakly**: a
hold would keep a dead program's binding, and one of the 16 places, for ever. A
signal that has ended gives its place back at the next bind. Triggering marks
the binding and, unless it is already queued, puts its work node on the core's
notify queue, which is the pending list; the step clears the marks under the
owner's lock, then pins the signal and raises with no lock held. The table is
counted: the owner and each queued node, so reap may let go of it while a raise
is owed.

A **pressure** binding fires when the free part of the budget (limit less used,
a child's limit included in used) goes from at least `low pages` to under it,
and once at the bind if it is under already. A **log** binding fires on each
record published after it. A nonzero lease is refused by the handle check until
M4 has leases.

### 4.7 Endpoint and reap

An endpoint that ends (REPLY count 0) is destructed from the notify queue: under
its lock it sets `closed`, so nothing more links; then 32 a step, taking the
lock for each, it unlinks queued calls and ends each `REVOKED` by the one rule (if the
claim fails the call is unlinked and left for its caller to end), unlinks
notices, and wakes receivers with `REVOKED`. Each item's refs are dropped
after its unlock, so that a step's stack use does not grow with the step.

A domain's reap closes handles (M01-2 §4.2): a `PendingCall` entry abandons, a
token cancels its caller, a REPLY entry may end an endpoint. A thread ending
releases `thread->op`: a sync call is abandoned, a recv duty passes on, an
address wake is cut short.

**Domain watch.** `domain_watch` takes the domain's watcher lock: if the domain
is `gone` it posts its record at once, else links it, first unlinking up to 8
records whose endpoint has ended. Reap, at dead, in one critical section sets
`gone` and moves the list to a private one; the reap job then posts 32 records
a step, each with no watcher lock held.

**Watch records.** The record is one node, on the domain's list and then on the
endpoint. Each `domain_watch` looks at up to 8 records from the head, drops
those whose endpoint has ended and moves the live ones to the back, so that all
are reached in time and the order among watchers is none. The reap job owns the
list once `gone` is set.

**Fault calls, built.** The faulting thread holds its call in a field of its
own (not `thread->op`, which the next system call reads), taken off by whoever
wakes it or, if it dies, by its `op` release, which abandons the call. The
verdict is applied, and a lost call ends the domain, in a hook of the kernel
call that runs under the call lock after the waiter's wait is claimed and before
it is woken: nobody else writes the thread then. The hook takes no lock of rank
55 or below (a domain kill and a thread mark take none).

**Debug stop against kill.** The stop is a mark on the thread, stored as the
kill mark is: the debugger stores it and then reads the state; a core about to
run the thread publishes the state and then reads the mark, both seq_cst. A
marked thread is not run: its core moves it to STOPPED, then reads the stop and
kill marks again. Three parties can move a thread out of STOPPED, each by a
compare-and-swap on the state, so one wins: that core itself, the resume (to
READY) and the killer (to EXITED). The winner and the core then settle who
enqueues or finishes it through `on_core`, as for a throttled thread. A thread
killed while blocked or ready ends by the paths it always did. Registers are
read and written under the stop's own lock, which the resume takes to clear the
mark, so the thread cannot reach user mode during an access; a blocked thread's
are read only while its wait is armed, and read again as `BUSY` if the wait word
moved. What `set_regs` writes is already free of privileged bits.

### 4.8 Donation and handover

M01-4 §4.5 and §4.6. Here: a sync caller donates to `holder` from take until the
call is DONE; the donation is removed by whoever makes it DONE, before the
caller is woken, under the donation lock. A holder that ends detaches its donors
(M01-4). An `addr_wait` with an owner donates to it for the wait. A thread id
is the thread's pool generation (high half) and index (low half), so the owner
is found in constant time.

The busy-page donation to an operator and the pager-duty cases of M01-4 need
paged memory and come with the pager slice. A fault call with a waiter comes
with the fault slice; the kernel-originated call has verdict and done callbacks
and no waiter.

A wake carries a hint from the waker (call, reply, notice, raise, ring); the
scheduler applies handover when the conditions of M01-4 §4.6 hold.

## 5. Concurrency

### 5.1 Lock order

M01-2 §5.1's ranks, with "pending call" being the call lock at 55:

| Rank | Lock here |
|---|---|
| 20 | address bucket |
| 30, 40 | domain, memory (address wait, user access, pager records) |
| 50 | endpoint, signal, counter, domain and thread watcher lists |
| 55 | call |
| 60 | wait set |
| 68, 70, 75 | donation, run queue, deadline heap |
| 90 | handle table (leaf) |

Two locks of one rank are never held together: no path holds two sources. A
change to a source that must reach another source (a destructor raising a
signal, a domain's end posting to an endpoint) releases the first or goes
through the work queue. No handle-table lock is taken under an endpoint or wait
set lock (a token slot is filled under the call lock only); no ref is dropped
under an endpoint, call or wait set lock. Withdrawing a pager request goes
memory, endpoint, call.

### 5.2 Atomics

The wait word and `on_core` as in M01-4. Everything else here is under a lock,
except the counter page (status store, then release store of the value; readers
load the value with acquire) and the ring (kernel §3.11).

## 6. Limits

| Limit | Value |
|---|---|
| queued calls scanned by one `recv` | 64 |
| watch records posted a step | 32 |
| timers popped an interrupt | 32 |
| waiters woken inline by a raise or counter signal | 32 |
| address-bucket nodes a step | 64 |
| sets per source, sources per set | 8, 63 |
| calls ended a step by an endpoint's destructor | 32 |
| queued calls, waiters | bounded by budgets |

Every section with interrupts masked is one of these, or constant.

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| a call ends exactly once; no reply accepted that the caller does not see; no token, thread or message leaked | model: take and reply against timeout, cancel, kill, token close and endpoint end; mutations: reply without the claim, unlink without the endpoint lock, take releasing the call lock before the refs have moved, a timer without its ref |
| staged handles are installed or dropped once | host: every failure point of send, take, reply, collect; full table; budget out |
| notices are never dropped | host: full handle table, exhausted budget, many at once |
| no lost wakeup, no bits lost or taken twice | model: raise against wait, timeout and a second raise with a walk pending; mutations: test before lock, clear before claim |
| counter status before value | model in store-buffer mode; mutation: the stores swapped |
| registration against source death and wait | model: remove, source end and set end against each other; mutation: level written without the set lock |
| a walk node is never on two queues | model: raise walk against last close |
| address wait against wake | model; host: many waiters over several keys in one bucket, the wake stopping at later arrivals |
| no call through a badge after its notice | host and model: destroy and last close against send and take |
| `recv` duty passes on | host: kill the woken receiver with a second waiting |
| donation | M01-4 §7 |
| every operation and status | host table and QEMU, extending M1's |
| a finished call holds no timer | host: reply early, then check the caller's account and the heap before the deadline |
| deadlines within leeway | host heap test with mixed leeways |
| no lost wakeup on a counter | model: counter wait against signal, timeout and a walk; mutation: test before lock |
| bounded work | `vx boot --slots` "bounded work", with 10,000 waiters on one signal and one address |

## 8. Findings answered

F-kernel-05 (Stop closes), -06 (the deadline bounds the call), -07 (cancel), -08
(Wait_Set, signal wait), -09 (no queue limit), -10 (badges charged, no cap), -11
(donation).

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1 | yes | call lock kept while msg and refs move, token filled and donation linked (§4.1 take 3) |
| 1 | 2 | yes | no drop under endpoint or call lock (§4.1, §4.7, §5.1) |
| 1 | 3 | yes | heap membership holds a ref; the winner of in_heap owns it (§2.3) |
| 1 | 4 | yes | `linked` changes only under the endpoint lock; DONE-but-linked is unlinked by scan or destructor; every link checks `closed` (§4.1, §4.4, §4.7) |
| 1 | 5 | yes | second pin copied from the registration, not through the weak reference (§4.6) |
| 1 | 6 | yes | work nodes separate from objects; `walking` under the lock; address cursor dropped on death (§2.1, §4.5) |
| 1 | 7 | yes | `gone` and detach in one section; 32 posts a step (§4.7) |
| 1 | 8 | yes | one `end` posts once; `gone` under the endpoint lock; queued calls of a gone badge end REVOKED (§4.3) |
| 1 | 9 | yes | reserve status remembered; notices delivered regardless (§4.1 take 2) |
| 1 | 10 | yes | the call holds weak memory and page, never the record (§2.2, §5.1) |
| 1 | 11 | no | entry kind beside pool kind; M01-2 §2.3 follows (§2.2) |
| 1 | 12 | no | the late replier ends the call itself (§4.1) |
| 1 | 13 | no | `token_live` (§4.1) |
| 1 | 14 | no | `COLLECTED` state (§4.1) |
| 1 | 15 | no | "reply done" in `thread->op` |
| 1 | 16 | no | verdicts applied by the replier; a lost fault call kills the domain (§4.1) |
| 1 | 17 | no | checks under the counter lock |
| 1 | 18 | no | `server` dropped; the `waiter` invariant stated |
| 1 | 19 | no | key re-checked under the bucket lock; shared buckets accepted |
| 1 | 20 | no | the duty cases listed |
| 1 | 21 | no | kernel §3.6, §4.1 and M01-2 §2.1, §5.1 updated; badge holds its endpoint weakly |
| 1 | 22 | no | `domain_watch` unlinks dead records, bounded |
| 2 | 23 | yes | whoever sets DONE removes the timer and drops its ref (§4.1); §7 test added |
| 2 | 24 | no | second pin dropped after unlock; gone registrations cleared under the set lock (§4.6) |
| 2 | 25 | no | M01-2 §2.1, §2.3, §4.3 updated |
| 2 | 26 | no | a failed pin counts as gone (§4.1) |
| 2 | 27 | no | hook statement narrowed (§2.2) |
| 3 | 23 closed; no blocking finding open | | accepted, 2026-12-28 |
