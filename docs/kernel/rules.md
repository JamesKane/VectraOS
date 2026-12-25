# Kernel rules

The kernel is Athanor, in Embedded Swift 6.4, with assembly only where Swift can't reach. amd64 and arm64.
It is one Swift module (`kernel/tools/build-kernel.sh`, `build-kernel-amd64.sh`) and assembly. Its design is
Athanor's; where a comment says "design 07 §5", it means that workspace's documents.

Paths below that begin with `kernel/`, `core/`, `lib/`, `tests/` or `tools/` are inside the repository's `kernel/` (its `kernel/core` is `kernel/kernel/core`);
`cmake/`, `man/` and `drivers/` are the repository's.

## Scope

- UEFI and ACPI. The kernel reads what the loader hands it (`kernel/include/handoff.h`) and no devicetree or ACPI table of its own:
  AML, the platform and PCI are devmgr's (D154).
- **The kernel names no board's device by address.** Where a device is comes from the handoff or from the program it is leased to
  (`tools/check-addresses.sh`).
- **Hardware is leased, never owned.** A window, a line and a stream come from a lease and end with it (`core/Hardware.swift`, `LeaseEnd.swift`).
- **The kernel is a setup engine** (principle 4). A job that a ring and a doorbell can do isn't a call. The number of calls has a ceiling that
  only goes down (`vx loc --check`).
- A thing any user of Athanor would need changed is a change to Athanor's design, in the same piece of work.

## Layout

- `kernel/core`: the policy. No architecture type, no `#if arch`, and no import but `Synchronization`, for its fences. The machine is reached through `Crucible` (`CrucibleSurface.swift`) alone.
- `kernel/crucible/{arm64,amd64,host}`: one `Crucible` for each machine and one for the host's tests. A new member lands with its first use, in all three.
- `kernel/src`, `kernel/src-amd64`, `kernel/arch`: the entry, traps, interrupt controllers, console, and the self-tests.
- `lib/memory`, `lib/object`, `lib/ring`: compiled into the kernel, and run by the model checker as they are.
- `kernel/include/athanor/abi.h` is the ABI's source. `core/Abi.swift` is held to it by a host test, and it to `tests/abi-golden.txt`:
  that file is regenerated on purpose, and its difference read.

## Concurrency

- The kernel runs with interrupts masked and isn't preempted. A thread that blocks leaves its core: the kernel keeps no stack for a thread.
- **Work under a lock is bounded by a constant.** Work that grows with a length a program chooses walks what exists, never the address range, gives the
  lock back every so many items, and finds its place again by address, not by a pointer it kept (`Domain`'s walks and `Hold`; `MemoryObject`'s resize, which claims the object).
- **On amd64 whoever waits with interrupts masked serves shootdowns meanwhile** (`Crucible.relax`), or two cores wait for each other for ever. Any new spin loop in
  `core` calls it. (On arm64 it is empty: the hardware carries the invalidation to the other cores.) The console's lock doesn't: whoever holds it waits for no other core.
- Lock order, outermost first:
  - the interrupt table's (`Lines`), then a source's (a signal's, a line's, an endpoint's, a domain's watchers'), then a Wait_Set's, then a core's run queue, then a
    core's deadline lock or a thread's stop lock;
  - the wait table's, then a domain's, then a memory object's, then the frame table's or the contiguous pool's;
  - the wait table's, then a core's run queue, and on as in the first;
  - a stream's, then the frame table's;
  - a scheduling context's configure lock, then a core's run queue.
- The frame table's, the contiguous pool's and an arena slot's lock are leaves, taken under any of these. So are a capability table's, the window table's, the lease
  notices', the address space ids', the wall clock's, a domain's port list's and a thread's call lock, but they are taken alone.
- Two domains' locks, or two cores' locks, are never held together.
- **No frame is taken, no user memory is touched and no object is let go for the last time under an endpoint's, a table's or a Wait_Set's lock.** Drop the lock, do it, look
  at the step again. (The wait table's lock is no such: a wait reads the program's word under it.) A frame may be given back under any of them.
- **A pin's return may be the last one**, whether the pin was taken or refused: give it back once no lock is held that the object's end may take.
- Whoever takes a blocked thread out of what it waits on owes it the wake, and nobody else wakes it (`ThreadKill.swift`).
- Where two cores each store their side and then read the other's (a kill and a sleep, a reap and a new thread), both are sequentially consistent.
- An algorithm of this kind is written over a protocol, so that the model checker runs the file the kernel compiles
  (`kernel/tests/Model`; `LeaseEnd`, `DomainEnd`, `CpuTime`, `Shootdown` and `Pins` are). The models `Sleep`, `Stop`, `Relevel` and `Idle` restate the kernel's steps instead (a sleep's ends, a
  debugger's stop, a queued thread's new priority, a core that goes idle): whoever changes those steps changes the model too.
- Timers never fire early. An idle core arms nothing it doesn't need.

## Memory and calls

- Syscalls touch user memory only through `UserMemory`, or, for the one word of a wait, `Domain.withPage`: both hold the domain's lock while they do.
- Every mapping's address is chosen or checked in one place, `Domain.place`, memory's and a window's alike. Nothing maps over the support page: it is
  in every domain's tables and in no list of mappings.
- No mapping is writable and executable, and an access never rises above the ceiling its mapper's right allowed.
- A frame is zeroed before it is handed out.
- A generation is never reused: a slot, a capability table's or an arena's, that reaches the last one is retired.
- Every status a call can return is in its page (`man/2/ath-*`) and in `kernel/tests/call-statuses.txt`.
- The kernel calls no UEFI service, boot or runtime: what it needs of them the loader asks before ExitBootServices and hands on, and nothing in the loader calls one
  after it, deinits included. On arm64 the kernel does call PSCI.

## Swift in the kernel

- **Nothing in the kernel counts references**: no classes, no stored Swift closures (a hook is `@convention(c)`), no existentials, no Array, String, Dictionary or Set. Use `~Copyable`
  types, frames, and counts kept in words (`cmake/CheckNoArc.cmake`).
- `-strict-memory-safety` is an error: every unsafe use is marked `unsafe`. Memory is reached by `Crucible.readWord`, `writeWord` and `pointer`.
- No floating point and no SIMD (`-mgeneral-regs-only`).
- A record's words are named constants, and the file's header lists them.
- `<<` and `>>` bind tighter than `*`: write `(pages * pageSize) >> 20`.
- Assembly says in its header why it is assembly.

## Devices when the machine stops

These are devmgr's and the launcher's, not the kernel's, but a reset and a warm boot are safe only through them.

- One rule says whether a device may still be writing memory: devmgr's `Quiesce` (`drivers/devmgr/lib/Quiesce.swift`). A driver whose device didn't
  stop says so, and no such device is passed over in silence: `warmboot` is refused for any, `reboot` for one that only the loss of its power stops (reboot(8)).
- A fault of devmgr's or of the launcher's resets the machine while their memory is still theirs. (An exit has a moment between: launcher(8), BUGS.)
- A service has one wait for its `shutdown` line: until it answers or ends, a minute at the last (launcher(8)). Nothing adds a wait of its own.

## Tests and budgets

- Host tests of the core are `AthanorCoreTests` (`kernel/tests`), against the host's `Crucible`; models are `AthanorModelTests`. What only a
  machine shows is a boot: a program in the image and a `check-*.sh` that reads its lines.
- A self-test in the kernel is behind `#if !ATHANOR_RELEASE` (D209). A release link that holds one fails (`cmake/CheckNoSelfTests.cmake`), as does one over the
  size budget (`cmake/CheckKernelSize.cmake`).
- Tests judge state and mechanisms, never time. Timings are judged by `vx bench` on the Orange Pi 6 Plus, never on a build host.
- A regression is fixed or accepted in the open. A limit is never loosened in the change that would fail it.
