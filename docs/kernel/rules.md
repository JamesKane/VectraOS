# Kernel rules (from croi)

Zircon rewritten in Embedded Swift 6.4; C23 or assembly only where Swift can't. amd64, arm64, rv64.
Reference source: `../fuchsia/zircon/` at `e8b19ec722db74727411b941cf3cd5d1fae5dfc8` (port semantics, not C++ structure).

## Scope

- UEFI + ACPI only. The kernel reads no devicetree: on a DT-only board the loader makes the ACPI tables, devmgr reads the tree (D154).
- No hypervisor. IOMMU support is core (VT-d, AMD-Vi, SMMUv3, RISC-V IOMMU). Observability (trace, debuglog, crashlog, lockup detection) is in scope.
- Check `docs/kernel/roadmap.md` before designing a subsystem: MSI-capable interrupts, IRQ affinity, scheduling contexts, device-local VMOs and shared read-only pages must be designed in from the start.
- Read `docs/kernel/design/<subsystem>.md` (boot, memory, cpu, hardening, user, objects, debugging, drivers, iommu) before changing a subsystem, and update it in the same change. `docs/kernel/zircon-divergences.md` lists every deliberate difference from Zircon.

## Build

One CMake/Ninja tree per arch, `build/<arch>/`: `cmake --workflow --preset amd64`, `cmake --build --preset arm64`, `ninja -C build/rv64 run`. QEMU uses edk2 from `/usr/share/edk2` (`-DCROI_EDK2_DIR=`); `build/<arch>/esp/` is its FAT drive.
Layout: `boot/` UEFI loader (ELF static PIE converted by `vx elf2efi`), `kernel/`, `lib/` (handoff, fmt, pagetables, acpi, fdt, dtacpi, rt, elf, ring, check, dmalife), `user/`, `system/` (userland lifted from todhchai), `tools/toolchain/`, `ld/image.ld`, `cmake/`.

## Timing discipline

- Tests judge correctness; timings are judged by `vx bench` on the Orange Pi 6 Plus against `bench/history/sky1.tsv`, never on a build host or in CI. Self-tests check mechanisms, not timing outcomes.
- Every budget is a `budget name=... value=... unit=... [limit=...] [target=...]` line. Limits fail a boot only with `croi.enforce_budgets=1` on a quiet machine.
- A regression is fixed or accepted in the open, never silently; a limit is never loosened in the change that would fail it. Before calling one a regression, compare interleaved (`--compare`): sequential runs mostly measure the machine.
- A missed budget is first checked against Zircon (`vx bench --zircon`): Zircon meets it, diff the paths; neither does, a roadmap decision; only croi in one configuration, record the dependency.
- A new m2 budget croi misses is mirrored in `parity_bench.cc` and ZirconCommand.swift's budgetNames, together.

## Rules that cut across subsystems

- Never wait for vmLock (map, unmap, free) with interrupts masked (inside a SpinLock): its holder may wait for this CPU's shootdown ack. A list that maps under its lock takes a Mutex (D196). vmLock is `SpinLock(holderShootsDown: true)`; debug builds panic if it is taken masked. An address space's lock is a Mutex (D221): never taken under a SpinLock or masked, except by `tryLock` (a masked fault: SHOULD_WAIT if held); it pins its holder to its CPU (`pinsHolder`).
- Lock orders: job -> process -> thread object -> scheduler; object -> scheduler -> port packets (debuglog lock is a leaf); aspace (Mutex) -> vmo (child -> parent) -> account -> heap -> pmm, and vm -> heap -> pmm for the kernel aspace; object -> vmo (ZERO_CHILDREN); supply -> object (an ending drops the supply's lock first, D169); IRQ table -> object -> controller; MSI frame -> object (mask lock a leaf); IOMMU unitsLock -> unit -> table, domain -> unit; `Dma.deviceLock` (Mutex) -> the BTI's object lock and the IOMMU unit; panic quiesce list lock -> aspace -> heap -> pmm (replay takes none, D196); `Loans.mutex` outermost; reclaim registry and timer queue locks are leaves. Nothing takes an object lock under the scheduler lock.
- Nothing calls firmware after ExitBootServices, deinits included.
- Under a SpinLock, work is bounded by a constant or hard cap. Work that grows with a length a program chooses walks what exists (present pages, actual mappings), never the address range, and drops the lock every so many items, finding its place again (VMO walks; `mapPresent` drops every `UserAspaces.chunk` pages; mappings capped by `UserAspaces.maxEntries`).
- Kernel atomics count with one AMO (`wrappingAdd`, `wrappingSubtract`, `exchange` on a word), never checked `add`/`subtract` or a byte exchange (LR/SC loops starve on the X60; `cmake/CheckAtomicsAreAmos.cmake`).
- Never send a waiting IPI (`Ipi.call`) holding the scheduler lock. Code that frees or unmaps kernel memory runs with interrupts on.
- Re-read `Cpu.current` after any `switchAway`. Timer ids are per CPU; a timer never outlives its thread. Timers never fire early; an idle CPU arms nothing it doesn't need (`idle.wakeups` always enforced).
- Syscalls touch user memory only through `UserCopy` (range checked); only `.croi_fixups` instructions may fault on user memory.
- A thread object's `thread`, used after its lock drops, needs `Processes.pinnedThread`.
- No mapping is writable and executable outside a JIT reservation.
- A failed `guard` may end `~Copyable` lifetimes early (deinit runs before the else branch): join threads before judging them.
- A test is its own file in `Kernel/Tests`, reached through a `KernelTests` stage with an empty form in `Kernel/Release/Stages.swift` (D209); a release link holding one fails.

## Conventions

- C or asm: say why in the file's header comment (UEFI shims, entry/start code, compiler runtime, user runtime). C boundary: declare in a header, implement in Swift with `@c @implementation`, keeping the C name (`@c(name)`/`swift_name` don't work in 6.4.0). C constants Swift must see are typed C23 enums (`enum : uint64_t {...}`), not macros with casts.
- `-strict-memory-safety` is an error: mark every unsafe use `unsafe`; pointer-wrapping types are `@safe` with `@unsafe` initializers documenting the contract.
- Prefer `Span`/`MutableSpan`/`RawSpan`, `InlineArray`, `~Copyable`, `UniqueBox`/`UniqueArray` (no CoW), typed throws, `Atomic`, `@section`/`@used`. Avoid existentials and untyped `throws` in kernel paths (they allocate). Span-returning properties need `@_lifetime(...)`.
- No floating point in kernel code (amd64 would compile `Double` to x87).
- The loader has no heap: a hidden allocation fails the link (`ld.lld --why-live=swift_slowAlloc`). Use `InlineArray` stack buffers, not `withTemporaryAllocation`.
- **The kernel is ownership-only: no ARC.** Higher-half addresses have bit 63 set, which Embedded Swift treats as immortal, so retain/release are no-ops and uniqueness checks fail: classes, captured-var boxes, existentials and Array/String/Dictionary/Set storage would leak. Use `~Copyable`, `UniqueBox`/`UniqueArray`, and an intrusive atomic count for shared records (`ObjectHeader`, `Vmo`). `cmake/CheckNoArc.cmake` fails the link on any refcounting entry point.
- Kernel flag types are `BitFlags` (`Rights`, `VmRights`) combined with `|`, never `OptionSet` (array literals allocate; `cmake/CheckNoOptionSet.cmake`).
- Reading a `~Copyable` value through an `unsafeAddress` accessor makes the owner unconsumable in 6.4.0: use `_read { yield ... }`. `borrow` accessors can't return through a raw pointer's `pointee`; key paths don't support `~Copyable`.
- `discard self` in Embedded Swift needs `@frozen` (public types) or `@export(interface)` on the method; croi uses the latter.
- A non-mutating method on a large global struct copies the whole struct (`rep movsb`), and indexing an `InlineArray` field can copy again (`pmm.page(for:)` copied ~1.6 KB, K14l). Make lookups on big globals `mutating`; check hot paths with `llvm-objdump -d`.
- `<<`/`>>` bind tighter than `*`: write `(pages * pageSize) >> 20`.
- Small Swift globals are fine (`nonisolated(unsafe) var`, zero/nil initializers static at -Osize). Large tables and stacks go in assembly `.bss` (Swift emits lazy initializers).
- Linking uses `--orphan-handling=error`: place new sections in `ld/image.ld`.
