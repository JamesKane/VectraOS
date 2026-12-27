# M1: Boot and kernel core

Needs: M0 (static freestanding and hosted targets). QEMU arm64 and amd64.

## Goal

A slot on the ESP boots, falls back when it is bad, and runs a kernel with
memory, domains, threads, scheduling, console, panic record and trace, driven
by a test program.

## Scope

| In | Out |
|---|---|
| loader, boot stage, slot record, manifest, handover, BootInfo, trial counting, fallback | `update`, commit, rollback from a running system (M5) |
| kernel: handles and lifetimes, memory and mappings, domains, budgets, threads, scheduling, SMP, deadlines, random, support page, kernel log, panic record, trace | IPC and wait objects (M2); leases, Window, Line, Stream, Trap, IOMMU (M4); warm boot (M5) |
| GICv3 and LAPIC as far as timer and inter-processor interrupts; PL011 and 16550 | ITS, device interrupts (M4) |
| boot-image format and loading one first program | real userboot and bootfs (M2, M3) |
| the ring module (the kernel log and trace need it) | ring use between programs (M2) |
| the kernel wall clock, set from the firmware clock | RTC driver and `time` service (M12) |
| one test harness, host kernel tests, model checker, benchmark program | board |

## Parts

| Part | Design | Notes |
|---|---|---|
| Loader | [platform §3.1, §3.2, §4.1, §4.2](../design/platform.md) | rarely replaced afterwards, so it is complete here, including `other(N)` and trial counting |
| Boot stage | [platform §4.1](../design/platform.md), [§3.3](../design/platform.md) | one BootInfo module for boot stage and kernel; one ACPI and one ELF module (§3.8) |
| Portability seam | [kernel §2.7](../design/kernel.md), §6 | `Machine`: arm64, amd64, host |
| Objects | [kernel §2](../design/kernel.md) | pins, destroy, budgets; lock order §2.6 |
| Memory | [kernel §3.5](../design/kernel.md) | anonymous, resizable, uncached; `paged` and pager operations are M2, `contiguous` M4 |
| Threads and scheduling | [kernel §3.3, §4.1, §4.2](../design/kernel.md) | a fault with no fault endpoint kills the domain (§4.3) |
| Log, trace, panic | [kernel §3.8, §4.5](../design/kernel.md) | trace hand-out to user space needs a lease (M4); until then it is read by the harness from the panic or console dump |
| Watchdog | [platform §4.5](../design/platform.md) | armed by the boot stage, refreshed by the kernel; supervisor heartbeat is M3 |

## Order

1. Pure modules with host tests: slot record, manifest, ELF, ACPI, ring.
2. Kernel ABI written as the one interface description ([kernel §3.3](../design/kernel.md)), all groups, before anything calls it (LLD M01-1).
3. Loader and boot stage to a kernel that prints, on both arches.
4. Frame allocator, address spaces, object lifetimes; host `Machine` with them.
5. Traps, syscall entry, one user thread, the first program loaded from the boot image; then threads, scheduler, SMP.
6. Panic record, watchdog, trace, benchmarks, slot scenarios.

The harness ([platform §4.6](../design/platform.md)) comes with step 3 and every later step adds to it.

## Interfaces others rely on

- The interface description: numbers, stubs, rights, statuses, build stamp.
- Handle, rights and lifetime rules; budget charging.
- BootInfo, the user-visible boot-facts page, the support page.
- Slot record and manifest (M5 `update` writes them; they are costly to change
  once the board is deployed, [remote loop §5](../architecture/remote-loop.md)).
- Boot-image format: build tool, M2 userboot, M3 bootfs.
- Ring format ([kernel §3.11](../design/kernel.md)); log and trace records.
- Harness verdict protocol; `test.arch_run` and kernel budget rows.

## Findings to close

| Area | ids |
|---|---|
| boot and update | F-platform-02, -04, -05, -06, -07, -11, -12, -13, -14, -15, -16 |
| harness and budgets | F-platform-20, -21, -22, -23, -24, -25 |
| kernel | F-kernel-03, -04, -12, -13, -14, -15, -16, -17, -18, -19, -20, -21, -22, -23, -24, -26 |
| records | F-services-34; F-system-109 to -112 (kernel side) |

F-kernel-25 (speculation): see Questions.

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M01-1 | Kernel ABI | every operation of RC1 as one set (M2 and M4 included): registers, message layout, rights, statuses, check order, what each wait takes. [kernel §3](../design/kernel.md) gives the outline and the interface description is the code; numbers may change until the freeze | Fable: the isolation boundary, and everything builds on it |
| M01-2 | Objects, handles, budgets | pin and destroy, last-handle rules, domain reap, kill, slab pools, charging, the lock order and its check | Fable: lock order and memory safety |
| M01-3 | Memory, address spaces and pagers | frame and table ownership, map/unmap/protect in bounded pieces, shootdown, ASIDs, exec publication, user-memory access, W^X; fault call and verdicts, supply and evict against map and DMA pin, pager death. Takes in M02-3 | Fable: isolation |
| M01-4 | Execution and scheduling | entry and exit, block, wake and rewind protocol, run queues, deadlines with leeway, budget periods, core start | Fable: concurrency |

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M01-5 Boot chain**: [platform §3.1 to §4.5](../design/platform.md) gives record, handover, BootInfo, slot states and power cuts. Watch, because the loader is rarely replaced: record and manifest bytes, write order, placement, watchdog arming, firmware input checks.
- **M01-6 Ring and records**: [kernel §3.11](../design/kernel.md) gives every ordering; §3.8, §4.5 and [system §13](../design/system.md) the records. Model-check the ring.

## Hardware sessions

None on VectraOS. One **data collection** (H1), any time: the owner, in the
board's host OS, dumps the ACPI tables, the PCI listing and the firmware's
memory map. They become parser test input here and for M4.

## Exit criteria

Shown in QEMU on both arches unless said:

- Boot from either slot; a corrupt manifest, a boot stage that returns or
  hangs, a kernel that does not boot and an expired try count each end in the
  good slot ([platform §4.2, §4.6](../design/platform.md); images prepared on
  the host). A power cut between record writes leaves a bootable record.
- A test program creates domains and threads, maps and protects memory,
  exhausts a budget, faults, and is reaped with every frame returned.
- Several cores run threads; a budgeted thread is throttled.
- A provoked kernel panic resets and the next boot prints the record.
- A page-table walk finds no writable and executable mapping.
- Model checker passes for pins, ring, domain reap, CPU time, and fails on the
  seeded mutations.
- Benchmarks report `kernel.null_call`, `boot.userboot`, `size.kernel`.

## Risks and unknowns

- The ABI is fixed before IPC exists. It may still change (decision 30), but
  M01-1 is where that is cheap.
- Hangs before the kernel timer need the SBSA watchdog; whether the QEMU
  machines offer one is unverified. Expect the watchdog to be board-tested.
- UEFI watchdog behaviour and hardware coherence cannot be shown in QEMU.
- amd64 has no panic-surviving cache discipline to copy from a board; QEMU only.

## Questions

None. Decided (35): no speculative-execution mitigations beyond firmware
defaults (a hobby system, not hardened), and the entry path is left able to take
them later.
