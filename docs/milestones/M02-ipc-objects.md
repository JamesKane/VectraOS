# M2: Kernel IPC and objects

Needs: M1. QEMU arm64 and amd64.

## Goal

Programs talk, wait and share memory through the kernel's objects, with
cancellation and peer death stated everywhere, and userboot starts test
programs from the boot image.

## Scope

| In | Out |
|---|---|
| endpoints, badges, reply tokens, `call`, `call_start`, cancel, CALL_GONE, BADGE_GONE, donation | wire format, sessions, Node (M3) |
| address wait, Signal, Doorbell, Wait_Set, Counter | leases and device objects (M4) |
| rings between domains | the queue library's event and SQ/CQ layer (M3) |
| paged Memory, supply, dirty, evict, fail; fault endpoint; domain watch and info; pressure Signal on a budget | a real pager (`fs`, M9); machine-wide pressure (lease right, M4) |
| debug stop, get and set registers | a debugger |
| userboot, boot image, the minimal startup block, user runtime (entry, heap, threads, TLS) | the bootfs *service*: it speaks Node, so M3 |

## Parts

| Part | Design | Notes |
|---|---|---|
| IPC | [kernel §3.4](../design/kernel.md), §4.1 | deadline bounds the whole call; several calls in flight |
| Waiting | [kernel §3.6](../design/kernel.md) | one Wait_Set wait with deadline and leeway; 63 sources |
| Pager and faults | [kernel §3.5, §4.3](../design/kernel.md) | fault call carries a thread handle |
| Rings | [kernel §3.11](../design/kernel.md) | M1's module, now with sleep, ring and Doorbell between domains |
| First program | [kernel §3.12](../design/kernel.md) | userboot gets domain, boot image, log, command line, node files, boot facts |
| User runtime | [system §2](../design/system.md) (`Sys`) | `Handle`, `ReplyToken` with debug-build ownership checks; a fake endpoint for host tests |

## Order

1. `Sys` types and stubs from the interface description (M01-1); userboot runs a test list.
2. Signal, Doorbell, address wait, Wait_Set (IPC and everything later wait on these).
3. Endpoints and calls, then pending calls, cancel, deadlines, notices, donation.
4. Counter; rings across domains.
5. Fault endpoint, domain watch and info, debug stop.
6. Paged memory and pager operations; pressure Signal.
7. User threads with TLS, benchmarks.

## Interfaces others rely on

- `Sys` ([system §2](../design/system.md)) and its host fake: all user code.
- Reply-token, badge, CALL_GONE and BADGE_GONE semantics: M3's dispatcher.
- DOMAIN_GONE, fault call, `info(domain)`: M3's launcher.
- Counter: M4 port kit, GPU, audio, display.
- Pager operations: M9 `fs`. Settle them now though the user comes late
  (R-19 in [consistency](../architecture/consistency.md)).

## Findings to close

F-kernel-05, -06, -07, -08, -09, -10, -11 (donation and max priority);
F-services-14 and F-system-07 (kernel half of cancel).

## Carried from M1

Designed in the M1 LLDs, and moved here because M1 has nothing that uses or
tests them. Each is owed with the feature.

| What | From |
|---|---|
| priority donation, and its tests: three-thread inversion, chain, cycle, holder exits; donate against enqueue and steal under the model checker | M01-4 §4.5, §7 |
| the operations that block, on M1's wait word (`kbase/waitword.h`, already model-checked); `random_read` before the seed still answers "would block" | M01-4 §4.2 |
| deadline leeway: the heap keyed by latest, tested with mixed leeways | M01-4 §4.4, §7 |
| waiting on a busy page or a memory's `operator` (M1 answers `BUSY` to a second resize), and the one-core low-priority evict test | M01-3 §2.2, §7 |
| evict, dirty and supply races, scripted on the host | M01-3 §7 |
| `TIMED_OUT` and `CANCELED`, and each new operation's rows in the check-order and status tests | M01-1 §7 |
| `thread->op` released by a kill in each new restarting call | M01-2 §7 |
| `pressure_bind` on a domain's own budget (the rest of F-kernel-17) | M01-1 |
| `log_watch`: readers woken, not polling (the rest of F-services-34) | M01-1 |

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M02-1 | IPC and waiting | call state machine against kill, timeout, cancel; handle transfer all-or-none; badge and notice delivery that is never dropped; handover and donation; bounds on the queue walk; a lost-wakeup argument for each wait; Wait_Set registration and source death; Counter status-before-value; lock order extensions. Takes in M02-2 | Fable: shared-memory and lock-order concurrency |

userboot and the runtime need none: kernel §3.12 and system §7.1 are enough.

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M02-2 Wait objects**: merged into M02-1.
- **M02-3 Faults and pagers**: merged into M01-3. [kernel §4.3](../design/kernel.md) gives the fault call; debug stop against kill is checked in code review.

## Hardware sessions

None.

## Exit criteria

On both arches:

- Test programs exercise every operation and every status it can return
  (kernel invariant 7).
- Kill, timeout and cancel raced against deliver and reply: no leaked token,
  thread or frame; model checks for call, signal raise and Counter.
- Death of a ring peer is seen through the Doorbell; a Counter goes `gone`.
- A test pager supplies, tracks dirty pages, evicts, fails; its death turns
  holes into faults.
- A test supervisor receives an end with code, cause, CPU time and pages.
- `kernel.ipc_rtt`, `kernel.cross_core_wake`, `ring.*`,
  `lock.uncontended_calls`, `idle.wakeups` reported.

## Risks and unknowns

- Handover and donation interact with budgets; the original had neither right.
- amd64 runs under TCG on an arm64 host, so timings there mean nothing.
- A change to the kernel ABI found here is made in the interface description
  and in LLD M01-1; nothing is frozen yet.

## Questions

None.

## Results

Shown in QEMU 11.2 on arm64 (`virt`, GICv3, Cortex-A76) and amd64 (`q35`, Ivy
Bridge), 4 cores, 2026-12-28.

| Exit criterion | Shown by |
|---|---|
| every operation and status | `tests/m2/{status,wait,ipc,supervise,pager}` and `tests/m1/userboot`, run by `./vx boot`; checked by recording each (operation, status) pair returned. The rest are below |
| kill, timeout, cancel against deliver and reply, nothing leaked | `tests/m2/ipc` (leaks show as budget not coming back); the call model in `test_ipc_model.c` |
| model checks for call, signal raise, Counter | `test_ipc_model.c`, `test_raise.c`, `test_counter.c` in `./vx test`, each with mutations that must be caught; also Wait_Set registration, walk node and address wake (`test_waitreg.c`) |
| ring peer's death seen through the Doorbell | `tests/m2/ring` |
| a Counter goes `gone` | `tests/m2/wait` |
| a test pager supplies, tracks dirty, evicts, fails; its death faults holes | `tests/m2/pager` |
| a supervisor receives code, cause, CPU time and pages | `tests/m2/supervise` |
| benchmarks reported | `tests/m2/bench`, `idle.wakeups` from `userboot` |

Emulated timings, which say nothing about hardware (release, arm64 / amd64):
`kernel.ipc_rtt` 81 / 77 µs, `kernel.cross_core_wake` 27 / 29 µs,
`ring.rtt_spinning` 209 / 249 ns with no doorbell, `ring.throughput`
14 / 12 M slots/s. `lock.uncontended_calls` and `idle.wakeups` are 0.
`size.kernel` (release) is 134 / 146 KiB against 800 KiB.

### Changed while building

Each is written in the design it changes.

- Handover also applies when the waker is about to block, idle cores or not
  (M01-4 §4.6, owner). It removes the inter-core interrupts of a call and its
  reply but moves `kernel.ipc_rtt` by nothing measurable under emulation.
- "Bounded work" boots the first program alone (owner). With the test programs,
  arm64 reads tens of milliseconds because `-icount` counts every core's
  instructions and the emulator changes core after a TLB flush, inside a masked
  section; the longest section's own work was 1.6 ms. The 10,000-waiter case is
  in the first program.
- A binding holds its signal weakly (M01-2), so a dead program keeps no log slot.

### Findings

| ids | Answered by |
|---|---|
| F-kernel-05 | a debug stop is closed to resume, and cannot outlive its handle |
| F-kernel-06 | the deadline bounds the whole call, send to reply |
| F-kernel-07, F-services-14, F-system-07 | `call_cancel` and `thread_cancel`; the server gets call-gone (the kernel half) |
| F-kernel-08 | Wait_Set and `signal_wait`, one wait with deadline and leeway |
| F-kernel-09 | no queue limit: a queue is bounded by its callers |
| F-kernel-10 | a badge is charged to its maker, with no cap |
| F-kernel-11 | donation, up to each domain's maximum priority |

### Not shown

- Statuses no program can provoke, host tests only: `NO_MEMORY` (budgets never
  promise more than the frames there are) and `random_read` `WOULD_BLOCK`.
- Statuses with no run at all: `BUSY` from the pager operations, which wait
  instead; `pressure_bind`, `waitset_watch` and `destroy` `UNSUPPORTED`, which
  need objects of M4; `REVOKED` from the caller's own domain ending.
- The models copy the locking of `ipc.c`, `waitset.c`, `signal.c` and `addr.c`
  and do not compile them, so they can drift. The call model is bounded to two
  preemptions.
- Debug stop against kill is checked in code review, as planned, not by a model.
- Executable paged memory, and paged memory hammered from several cores.
- `vx_mutex` passes no owner to `addr_wait`, so its holder is lent no priority.
- The user startup block is a minimal layout; M3 reconciles it with system §7.1.
