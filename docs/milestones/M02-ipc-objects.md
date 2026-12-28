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
