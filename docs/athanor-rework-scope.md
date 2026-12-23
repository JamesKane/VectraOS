# Scope: replacing Croi with Athanor

Status: a scope, not a decision. Nothing here is built. Sizes are lines and
files, measured from this tree on 2026-12-16 and from
`../Athanor-workspace` (design drafts 3, spikes S1 to S7, kernel
milestones 1 to 9). Athanor is not fully specified; where this page leans
on a rule that may move, it says so.

## 1. The verdict

This is not a swap of `kernel/`. Athanor changes the kernel's ABI, and
VectraOS's userland is written to Croi's Zircon-shaped one. Athanor drops
channels, ports and counters (design 00 §2) and replaces job and process
with Domain, VMO and VMAR with Memory, and BTI, PMT, resource and
interrupt with Lease, Part, Stream, Line and Window. What the swap
costs is the userland's port to a new object model. The seam that
limits it is `system/sys` (about 6k lines), and the callers above it
are the bulk: roughly 80 files use `Channel.`, 150 use VMO or VMAR names,
150 use `Job.`/`Process.`, 40 use `Counter.`, 30 use `Interrupt.`,
and 32 suites in `user/test/swift` import `CroiSyscall`.

Three things make it tractable. The data plane (one ring, D43) is
unchanged in layout and in principle. The model-checked lifetime
libraries and the hardware Crucible work carry over. And Athanor's own
spikes already pin down the parts most likely to go wrong.

Two things make it hard. **Node's messages do not fit an Endpoint**
(§4.1), and **Athanor today is 4.2k lines on arm64 only** against Croi's
~33k kernel lines and 5.2k of arch code on three architectures (§2).

## 2. Where each side stands

| | Croi (here) | Athanor (workspace) |
|---|---|---|
| Kernel Swift | 42.7k in `kernel/Kernel` (Object 9.5k, Tests 10.0k, Vm 5.4k, Iommu 4.2k, User 4.0k, Sched 3.9k, Irq 2.4k, Time 1.7k, Trace 1.1k, Acpi 0.5k) plus the top-level files | `kernel/src` and `lib/*`, 4.2k in all, with the checker |
| Arch code | amd64 1.8k, arm64 2.2k, rv64 1.2k | arm64 only |
| Objects | ~25 kinds (job, process, thread, VMO, VMAR, channel, port, counter, futex, interrupt, MSI, BTI, PMT, resource, pager, account, supply, ...) | 14, in design only |
| Syscalls | 91 (the status line; `syscall.h` names 109) | roughly 80 listed, none numbered |
| Hardware | Boots and runs the desktop on the Sky1, amd64, rv64 in QEMU | S3 and S4 ran on the Sky1; nothing else |
| Open | none at the kernel level | S1 hardware leg, S3 cross-core target missed, S5, S6, S8, Q13 (generation width) |

## 3. Object map

| Croi | Athanor | Change |
|---|---|---|
| job, process | `Domain` | Cheap create, no ambient authority, budget in the domain. Job policy has no home (§5) |
| thread | `Thread` | Same; fault endpoint replaces exception channels |
| scheduling context (EDF, CBS) | `Sched_Context` | Gains core classes, capacity-normalised budgets; loses deadline *donation* for priority lending (D3 of Athanor) |
| VMO, VMAR | `Memory` + `vm_map` | Address space is a domain property, not an object; kinds are Zero, Eager, Paged, Contiguous, Device; sealed memory is new |
| channel | `Endpoint` + `Badge` | Synchronous call, no kernel queue of messages (§4.1) |
| port, `object_bind`, port rings | `Wait_Set` | The kernel-written port ring (D44) has no equivalent (§5) |
| counter | `Signal` (bits or timeline) + `Doorbell` | Doorbell adds last-ringer notice, which replaces peer-closed on the negotiating channel |
| futex | `addr_wait`/`addr_wake` | Direct |
| interrupt, MSI | `Line` | Timestamp, mask, moderate |
| BTI, PMT | `Stream` (Translated, Direct, Shared-address) | Kernel computes device addresses; Direct streams are listed (K.49) |
| resource | `Lease` + `Part` | Spec is wider (DMA identity 32 bits, wired interrupts) |
| MMIO VMO | `Window` | Lease-derived; severed on lease end |
| supply (D169, D170) | `Supply` | Already `[C]`; semantics kept, `Pinned` kept |
| pager | `Memory` Paged, `mem_pager`, `mem_supply` | Clone-of-paged reads through (chains of 32) |
| account | domain budget (reserve, limit, quantum draw) | Hierarchical; pressure is a `Signal` |
| debuglog, trace | none | Gap (§5) |
| exceptions | fault endpoint | Direct |
| SMC | `Trap` | Direct |

## 4. The two problems that shape the work

### 4.1 Node does not fit an Endpoint as specified

A channel carries 65,536 bytes and 64 handles
(`kernel/include/ipc.h`, `system/ipc/wire/Limits.swift`). Node batches
(D18, D64) are built to fill that, and servers read many channels at once
and reply to all (D41). An Athanor Endpoint carries 256 inline bytes and 3
capabilities, one call per thread, queue bounded by `Busy`
(design 03 §1).

Four ways out, to be chosen by the owner (§9):

1. **Raise the Endpoint limits** to Croi's (64 KiB, 64 caps). Cheapest for
   userland; the kernel then copies up to 64 KiB per call, which the design
   avoids on purpose. It also puts a frame-sized buffer in every blocked
   call.
2. **Carry the batch in a `Memory` and the call in the Endpoint.** The call
   names an offset and length in a sealed request region both sides map;
   the 256 bytes hold the header. This is the ring's large-payload shape
   (02 §4) used for control. Node's codec changes where it reads; its wire
   format (D6) does not.
3. **Move Node onto a ring pair** with a Doorbell and use Endpoints only to
   open and badge the session. This is what D67 already does for bulk
   reads, extended to everything. It makes Node a ring protocol and gives
   up `Endpoint`'s direct handoff for its hot path.
4. **Have Athanor add a queued-message channel.** Rejected in advance: it
   is the thing Athanor deliberately left behind and breaks one mechanism
   per job.

Recommendation, to be tested rather than assumed: option 2 for the batch
and the capabilities, because it keeps one wire format and the two-entry
shape. Needs a spike with Node's real batch sizes before the ABI is fixed.

Beside it: D41's many-channels-at-once server becomes one Wait_Set over
Endpoints plus `ipc_reply_recv`, which is D220's idea (a reply that takes
the next request) already in Athanor's ABI. The owner rejected D220 on
Croi at 0.13 µs saved of 0.43 needed, so Athanor's call target (2.1 µs
cross-core today, 1.5 µs wanted) is a gate, not a given (§8).

### 4.2 The Sys API is Zircon-shaped

`system/sys/api/Objects.swift` (1.5k lines) exposes `Channel`, `Port`,
`Counter`, `Vmo` and the rest. A "port to Athanor" that keeps this
surface is a compatibility shim over a different kernel: principle 1
forbids it, and it costs a copy at the seam. So the Sys API changes
shape, and every caller moves with it. The host backend
(`SysHost`, 307 lines) already shows the seam supports two
backends, so the new API can be built and tested on the host before any
kernel runs it.

## 5. Gaps: Croi has it, Athanor has no equivalent

Each is either *extend Athanor* or *VectraOS drops it*. Verified in
Croi's tree; whether Athanor's text covers it is from design 00 to 09.
The per-call map of all 91 is phase 0's deliverable; this is by group.

| Croi feature | Athanor | Lean |
|---|---|---|
| Debuglog and trace as kernel-produced rings (D38, D50) | None. 03 says the kernel queues calls, never data | Extend: a kernel *producer* of the one ring, sealed, one writer. Not a new mechanism; an OVERWRITE-mode ring |
| Kernel-written port rings (D44) | `waitset_wait` returns several events by syscall | Drop; the wait set is the one wait. Check `ring_kicks = 0` and the wake budgets still hold |
| JIT reservations, dual-view (Vm/Jit.swift) | W^X with `MINT_EXEC`; dual-view is open (Q6) | Extend: decide Q6 before ABI freeze. Only matters if a program generates code (not yet, architecture §2) |
| Process memory read/write, suspend, hardware breakpoints and single-step | `debug_op`, no detail | Extend: a debug authority on a domain. Needed by `vx cpu`, crashd and the debugger |
| Job policy, CPU reservations, per-job limits | Domain budgets; core reservation not described | Extend or fold into `sched_configure`; check what launcher and `vx` use |
| `vmo_set_size` (resizable, Taisce's mapped files) | Sealed memory refuses resize; Paged is not described as resizable | Extend |
| Page loaning (clean paged memory lent to the contiguous pool) | Deferred to Q11 | Defer; matters only on 1 to 2 GB machines |
| EDF/CBS deadline *donation* on calls | Priority lending only (D3) | Accept the loss, but re-run the audio and display budgets (D213, D214): a deadline thread must not call synchronously |
| Account pressure ports | Pressure `Signal` | Direct |
| Event, eventpair, socket, fifo, stream, clock, timer | Already cut in V1 (D20 to D31) | No work |
| Several scheduler classes (intent: frame, interactive, ...) | Fixed, Timeshare, Deadline plus `hint` | Map by the Sys layer; check D68 (capacity-aware thermal scheduling) lines up with `capacity`/`efficiency` |
| ACPI-only, no devicetree (kernel rules) | Crucible's boot group | Keep: the loader already makes the tables |

## 6. Blast radius by layer

| Layer | What changes | Size |
|---|---|---|
| `boot/`, `lib/{handoff,elf,pagetables,fmt,acpi,fdt,dtacpi,rt}` | Carries over; handoff gains Athanor's profile and platform report | small |
| `kernel/arch/*` | Becomes Crucible per arch; the traps, context and timer code stay, the Zircon-shaped entry changes | 5.2k, adapted |
| `kernel/Kernel/{Iommu,Irq,Acpi,Time}` | Crucible implementations behind `Stream`, `Line`; mostly kept | ~9k, adapted |
| `kernel/Kernel/{Object,Vm,Sched,User}` | Rewritten against Athanor's objects | ~23k replaced by the new kernel |
| `kernel/Kernel/Tests` (50 files) and `user/test/swift` (35 suites) | Rewritten for the new objects; model checks (ChannelLife, PortLife) go, SupplyLife, DmaLife, TlbLife, Quiesce stay | ~10k + suites |
| `user/include/croi/*.h`, `user/vdso` | New ABI headers, new vDSO and support page; `idlc` emits the C headers | 465 lines of headers, plus per-object headers |
| `system/sys` (api, floor, backend/native, host) | New API shape, new backend, floor's thread and wait code | ~6k |
| `system/{libc,ld,launch,node,ipc,fdio,trace}` | Move to the new Sys API; Node onto §4.1's choice; libc's pthread and futex onto `addr_wait` | ~50 files |
| Services, drivers, fs, ui, graphics (the 30-plus targets importing Sys) | Port by class; devmgr changes most (Parts and Leases replace its BTI/MSI grants) | the long tail |
| `user/userboot`, `user/m2`, `user/icount`, `tier1` | Rewritten; m2's budgets keep their names and history | 6 targets |
| `tools/toolchain` | The `*-vectraos` sysroot's C ABI headers and libc port; tier 1 relinks | 12 llvm patches to check |
| `tools/vx` | `boot`, `test --changed` map, `bench` (m2 names), `icount`, and the Zircon parity bench retire | `docs/risk.tsv` rows rewritten |

## 7. Phases

Sized by what each leaves working, not by calendar. The work lives on one
long-running feature branch (§9). Croi stays buildable and tested on it
until the last phase, with the new kernel beside it (`kernel-athanor/`
next to `kernel/`, chosen by a CMake option). Do not build a
compatibility layer between them. Main keeps Croi; V6h is on hold (§9), so main moves little, and the
branch rebases on main
for as long as main moves.

**Phase 0: paper and spikes.** The per-call syscall map; the Node decision
(§4.1) with a spike on real batch sizes; the §5 gaps decided and written
into Athanor's designs; Q13, Q6 and the syscall numbers settled; S1's
hardware leg and S3's target closed; D2 superseded. No tree changes except
decisions and docs. Runs beside phase 1, not before it (§9 item 8): the
branch opened on 2026-12-16 and phase 0's items close as the build needs
them, in the order §8 gives.

**Phase 1: the Athanor kernel reaches Croi's floor on arm64 QEMU.**
Domain, Thread, Memory and `vm_map`, Endpoint with Badge, Signal and
Doorbell, Wait_Set, `addr_wait`, scheduling contexts, per-core queues over
the split lock S4 chose, fault endpoint, the kernel's ring producer for
the log. Exit: userboot starts bootfs's first process, with host and QEMU
checks, and the model-checked libraries pass on the real code.

**Phase 2: userland base.** The new Sys API, floor and native backend;
libc, ld, launch, Node (§4.1) and the wire format over them; rc. Exit:
V2's `cat /svc/*/status` under rc, as it ran on Croi.

**Phase 3: hardware.** Lease, Part, Window, Line, Stream, Trap, Supply;
IOMMU and interrupt controllers as Crucible; devmgr; virtio, input,
block; Taisce on disk, the bring-up link. Exit: V3 and V4's checks.

**Phase 4: the desktop and the other arches.** Radharc, GPU through Venus,
audio, net, the SDK; amd64 and then rv64 Crucible (rv64 at milestone
exits, per CLAUDE.md). Athanor builds rv64 *early* to keep Crucible
honest (09 §2); do that here, before phase 4 is declared done.

**Phase 5: the board.** The Sky1: Mali, display, NVMe, video, NPU; every
`vx bench` budget judged against `sky1.tsv`; the budgets that still miss
are fixed or accepted in the open. Then Croi is deleted, with its
provenance row and decisions marked superseded.

## 8. Gates from Athanor's open items

The branch is open (§9 item 8), so these gate *work on it*, not its start.
Status from `../Athanor-workspace` at `6209e01` (2026-12-16):

**Gate phase 1's ABI (nothing is minted in a user ABI before these):** Q13,
Q6, and the §5 gap designs, which this repository now writes into Athanor's
designs. **Gate phase 2:** the Node carriage spike, the call-ABI choice, and
S3's target recorded as met or revised. **Gate phase 3:** S6's EL0 leg and
S8's board leg. **Gates anything that clones address spaces:** S5's
multi-space leg. **S1's hardware leg** gates only a change to the ring.

- **S3 (call round trip).** Settled in substance: handoff is out (margin
  8.0 to 12.4 % across eight builds, a link-layout effect), and the split
  lock is `Run`'s default. Cross-core is 1.87 µs (full frame) and 1.68 µs
  (short frame) in `wfe`, against a 1.5 µs target and Croi's 2.45 µs limit.
  Only polling cores reach 1.5 µs, and the owner has ruled polling out. To
  record: the target revised or the miss accepted; the call ABI (short
  frame 1.75 µs, full frame 2.13 µs); AMD64's leg.
- **S4 (lock).** The one lock collapses (2 to 5 % of linear at 8 cores);
  the split scales. Start phase 1 with the split lock, in the order
  design 07 §5.3 gives. The design's *own* rule cannot be read literally.
- **S5 (clone), S6 (direct DMA), S8 (two supplies).** S5 and S6 have board
  legs (milestones 17, 18): a 1 GiB clone is 9 to 13 µs; 0 late DMA writes
  in 20 of 20 kills. Open: S5 with more than one address space or core;
  S6 with a real EL0 driver crash and a device that ignores reset; S8's
  board leg (no device chosen). S8's host leg found that D169's refusal of
  a revoked bind lets a provider cut under a live translation, so
  VectraOS's supply code carries that fix. S6 and S8 gate phase 3, S5
  gates anything that clones address spaces (Taisce's mapped files,
  `rfork`).
- **Q13 (generation width).** 31 bits wrap in minutes of a tight loop.
  Settle before any handle is minted in a user ABI.
- **S1 hardware leg.** If the shared line is not slower, keep Croi's
  ring unchanged; S1 is inconclusive, so no ring change before it closes.
  Only the *wake* changes (counter and port to Doorbell and Signal).
- **Arm64 only.** Athanor has no amd64 or rv64 code. The branch's `vx ci`
  matrix runs the new kernel on arm64 until the second arch exists; the
  merge to main waits for all three (§9).

## 9. Decisions (the owner, 2026-12-16)

1. **Beside, on a long-running feature branch.** Not in place. D2 (2026-10-15)
   rejected a new kernel mined from croi because it reached a boot slower;
   that held when a boot was the point. Here the ABI differs throughout, so
   in-place edits would pass through a hybrid with two bulk and two wait
   mechanisms.
2. **Node's carriage (§4.1) is decided by a spike**, on real batch sizes,
   not by argument. Option 2 stays the lean to beat. The spike can run on
   the host against `SysHost`, before any Athanor kernel exists.
3. **Every §5 gap is extended in Athanor**, not dropped. The owner calls
   them design misses, inspection above all: process memory access,
   suspend, breakpoints and the log and trace rings are Athanor's to
   specify, so the debug authority's design comes before phase 1 and goes
   back into Athanor's `08`/`09`. (Page loaning stays deferred as Q11, and
   the kernel-written port ring goes with ports.)
4. **The Sys API changes shape** (§4.2); the caller edits follow.
5. **V6h is on hold** while the kernel is replaced. Its table stays in the
   roadmap; the roadmap's "Where things stand" says so when the branch
   opens.
6. **Superseded by item 8.** *Was:* the branch opens when the phase 1 gates close (§8): S1's hardware
   leg, S3's target, Q6, Q13, the gap designs of item 3 and the Node
   carriage spike, each answered by a spike or an owner decision. S5, S6
   and S8 gate phase 3, not the branch. Phase 0's paper work that
   Athanor's text does not depend on (the per-call syscall map, the Node
   spike) runs meanwhile.
7. **VectraOS owns the Swift kernel build; Athanor owns the design.**
   `../Athanor-workspace` exists to go or no-go the design. When the
   kernel developed on the branch is complete, it moves there as a
   reusable component. Until then, implementation findings go back as
   follows:
   - A change any consumer of Athanor would need is **patched directly
     into Athanor's designs** (and its decisions), in the same piece of
     work as the code that found it.
   - A change only VectraOS needs (its Sys API, Node, the Zircon-shaped
     userland it keeps compatible with) stays in this repository's
     Athanor divergence file (§10).
   - The test for which is which: would a second consumer of the kernel
     have to make the same change? If yes, it is the design's.

8. **The branch opens now (the owner, 2026-12-16).** Athanor's spikes have
   run far enough (S3 and S4 settled on the board; S5 and S6 have board
   legs) that building is the best way to close what is left. VectraOS
   takes ownership of development *and* of updating Athanor's designs, as
   item 7 says: a gap or an open question is closed by writing the design
   in `../Athanor-workspace/design/` and building to it, not by waiting for
   a spike. Items 6's list stays the work list, ordered by §8's gates: no
   handle is minted in a user ABI before Q13 and Q6 are decided, and phase
   2 waits for the Node spike. The first lifted code is Athanor's kernel
   milestones and BM libraries, byte-identical, in `kernel-athanor/`.

   *Status, 2026-12-16:* the CMake wiring and the loader's Athanor profile are in.
   `-DCROI_KERNEL=athanor` builds the loader (`CROI_KERNEL` selects the profile at compile
   time; the croi path is the same code) and the kernel for the board's layout (RAM at `0x1_0000_0000`), and
   `athanor-uefi-boot` starts it from an ESP under edk2: the loader claims the RAM the
   kernel is linked in, copies its ET_EXEC image, fills the flat handoff from ACPI and enters
   it with the MMU off. The kernel says which platform it took, so the test fails without a
   read handoff. The handoff also carries bootfs (read to `RAM_BASE + 2 GiB`, the third
   GiB, which the kernel maps read-only) and the firmware's memory map as typed ranges;
   the kernel checks the table against its own layout and the test reads bootfs back
   (size, first word, sum of all its words). The kernel's frames are still its fixed
   layout: the memory manager is what takes over the table. It carries the ACPI RSDP's address
   (the tables are in firmware memory the kernel does not map yet, so devmgr will read them) and the
   kernel command line (`\croi\cmdline`, a NUL-terminated string in the handoff's page); the test
   checks both, the RSDP against the one the loader printed. Open: the handoff's words are fixed at
   `RAM_BASE + 0x10000` and the image at `RAM_BASE + 0x80000`, so a loader that picks
   addresses (KASLR) needs a handoff that is passed, not found: a question for Athanor's
   design (its boot group). The SBSA watchdog's arm and kick never ran: QEMU virt's GTDT has
   none, so its first test is the board, where a missed kick resets it. The athanor ctests are
   not in `vx test --changed`'s plan, and their risk rows name none: `vx test --check` reads the
   croi tree's tests (and passed vacuously until `build/arm64` existed). Run them with
   `ctest --preset arm64-athanor`; teaching vx that preset is open.

Still open: which tests count (the 35 suites and 50 kernel test files port
or are re-derived, dropping any that are timing-shaped, per the owner's
standing rule). Athanor's kernel is Embedded Swift too, so its spike
results are measured on the branch's language and count as they stand.

Design questions go to the owner with a Fable agent's recommendation, one
agent at a time.

## 10. Repo obligations when it starts

- A decision superseding D2, and one each for §9's items.
- `docs/provenance.md` and `IMPORTS.tsv`: Athanor as a fourth source, each
  lifted file a row, imported files byte-identical at import.
- `docs/kernel/` (`rules.md`, `README.md`, `roadmap.md`, `design/*`,
  `zircon-divergences.md`): the divergence file becomes the ledger of
  differences from Athanor's design that only VectraOS needs (§9 item 7).
  A row names the difference, its evidence and why it is not the design's.
  A finding any consumer would need goes into Athanor's design instead, and
  gets no row; the `../fuchsia` pin and `vx bench
  --zircon` retire or are rewritten, since Zircon is no longer the
  reference.
- Every syscall's man page (D86), in the same commit as the call, and
  `man/missing` stays empty.
- `CLAUDE.md`'s kernel section and status; `docs/architecture.md` §2;
  `docs/syscall-audit.md` (its ceiling "only goes down": the new count is
  set, not inherited).
- Budgets keep their names and their `sky1.tsv` history; none is loosened
  in the change that would fail it. New budgets (Athanor's 07 §9 list:
  zero-fill fault, unmap, clone, longest masked step) land with their
  check and a milestone.
- `docs/risk.tsv`, so `vx test --changed` knows the new paths.
- New tests are Embedded Swift suites (D20, D21), not `usertest.c`.

## 11. Risks

1. **Two lineages, one kernel** (Athanor's own risk 1), and now a third:
   VectraOS's userland, written to the first. Item 7 of §9 is the
   mitigation: one design, patched directly, and the kernel moves to
   Athanor when complete. The risk that stays is a finding sorted into the
   wrong side (VectraOS-only when any consumer would need it), which the
   second-consumer test is there to catch.
2. **The long tail.** The kernel is the smaller half. Dozens of drivers and
   services, each with hardware-only behaviour proved on the Sky1, must be
   re-proved there, and the board is shared.
3. **Draft churn.** Athanor is at draft 3, revised after review and again
   after spikes S1 and S2 (the pin rule changed). The branch opens only
   when the phase 1 gates close, which removes most of it. What is left
   is design patches the build sends back; those land in Athanor first and
   the branch rebases on them.
4. **Performance is unproved on the rebuilt paths.** Athanor measures a
   spike, not a kernel carrying the desktop; `timer.wake_error_p99` and the
   glmark2 shadow budget are already near their limits on Croi.
5. **A gap found late.** §5 was read from the design text and Croi's
   tree, not from every call site. The per-call map in phase 0 is what
   closes it.

## 12. The goal and its plan (the owner, 2026-12-17)

**Goal:** complete the Athanor implementation for arm64 and amd64 in QEMU. Design decisions go to Fable and, where
the choice is not clear, to the owner (answers below are the owner's).

1. **Done means phases 1 to 3 on both arches, plus one desktop boot without Venus.** Every call in Athanor's `00` §6
   is numbered, has its manual page and a suite check, and the `lib/check` models pass on the real code;
   userboot starts bootfs's first process; `cat /svc/*/status` runs under rc; the bring-up link (`vx cpu`, warm
   boot), `/data` across reboots and DMA through each IOMMU pass; `boot-rio` draws with software scan-out and the
   screen is judged in-guest. **Deferred:** GPU through Venus, audio, net beyond the link, TLS, 9gate, swarm, SDK hot
   reload, rv64, the board, Croi's deletion, `Submit_Ring`, Q9, Q11, NUMA. The debug calls (`design/10`), `mem_resize`
   and Paged memory stay: `vx cpu` and Taisce need them. Done is a branch that passes, not a merge: §8 still makes
   the merge wait for rv64.
2. **amd64 comes early:** right after arm64's userboot and before phase 2, so the Crucible boundary is proven by two
   arches before the libc and syscall entry are built on it. Crucible groups needed first (`07` §2): Boot,
   Translation, TLB, Context, Traps, Time, Interrupts with IPIs, Barriers, instruction-cache sync. The handoff
   becomes passed (a register), not found at `RAM_BASE + 0x10000`, and the kernel runs in the higher half, because
   UEFI starts amd64 in long mode.
3. **Order of phase 1 (Fable's, each commit-sized with its own check):** (1) the Crucible cut, with a host Crucible;
   (2) frames from the handoff's range table; (3) arenas, handles, `K.47`'s word with D8, `cap_*`, trap entry;
   (4) Domain, Memory (Zero, Eager), `vm_*`; (5) Thread, `Sched_Context`, core locks, timer, IPI; (6) Endpoint,
   Badge, `ipc_*`; (7) Signal, Doorbell, Wait_Set, `addr_wait`; (8) fault endpoint and `domain_kill` in `K` steps;
   (9) log ring and support page; (10) userboot, then amd64's Crucible. The ABI is minted in one C23 header with
   `static_assert`s; each call is numbered in the commit that implements it, with its manual page.
4. **Still the owner's, asked when reached:** the call ABI (Fable recommends the short frame, needed by slice 6),
   which Croi tests port, the syscall ceiling. The Node spike and the per-call map of Croi's 91 syscalls run on the
   host before slice 6, because Node's carriage can change the Endpoint's message limits (`03` §1).

**Slice 1 (2026-12-17): the Crucible's first cut.** `kernel-athanor/kernel/core/` holds the portable part and imports no
C (`CrucibleSurface`, the handoff reader); `crucible/arm64/` and `crucible/host/` each define the one `enum Crucible`
a build has. The core builds in the image (`tools/build-kernel.sh`) and on the host (`swift test --filter
AthanorCoreTests`, 6 checks, three of them controls): a core file that names an `arch_` function fails the host build.
The harness (`kernel/src`, from the spikes) still calls `arch_*` directly; each file moves behind `Crucible` in the slice
that rewrites it. Surface so far: `ramBase` and `readWord`. No behaviour changed: the six ctests pass as before.

**Slice 2a (2026-12-17): frames from the handoff's range table.** `core/FrameTable.swift`: one 16-byte `Frame` record per
frame of the free and bootfs ranges (no records for holes, the kernel's own, or RAM the machine cannot map), the table at
the start of the largest free range with its own frames reserved, a free stack, K.43 (a frame is zeroed before it is
returned), refusal of a free of anything not allocated. Its size equals `Sizing.budget`'s frame table for the same map
(checked at 128 MiB and 1 GiB). The Crucible gained `writeWord`, `zeroPage` and `mapDirect` (Translation): the arm64 one
maps each range in 1 GiB blocks where a GiB is whole and 2 MiB blocks elsewhere, rounded in, never executable, splitting
the read-only bootfs GiB so the RAM after bootfs is writable. In the image, the boot core builds the table and exercises
it (256 frames dirtied, freed, retaken zeroed, freed): `athanor-uefi-boot` checks the line and a control expects a failure.
Open for 2b: the higher-half kernel and the handoff passed in a register (amd64 needs both), per-core magazines (with
the scheduler), the section index of 07 §4 (a sorted range list stands in), and the lower 3 GiB the board-layout kernel
leaves device-mapped in this QEMU configuration.

**Slice 3's ABI, as Fable recommends it (2026-12-17; the owner's to approve before it is minted).**
- **Handle:** `u64` in one register: slot in bits 0 to 23 (2^24 slots a domain at most), `slot_generation` in bits 24 to 63. Raw 0
  is the null handle, generations start at 1, all ones is retired and never minted. Stale handles as 01 §1 says: out of
  range, empty, ahead or wrong kind is `BadHandle`; behind, or a failed `try_pin`, is `Revoked`. (Quark's is 32/32; 40 bits of
  generation take about 30 hours of a tight loop to wrap, where 31 took minutes.) `cap_close` must work on a slot whose object
  is dead, without a pin (01 does not say).
- **Rights:** `u32` in the slot. Common bits 0 to 7: `GRANT`, `DESTROY`, `INSPECT`, `DEBUG`, `MANAGE`; kind-specific from bit 8
  (Domain `KILL`, Endpoint `CALL`/`REPLY`, Signal and Doorbell `SIGNAL`, Memory `RESIZE`), each numbered in its kind's slice.
  `MINT_EXEC`, `PAGER` and `RESERVE` are domain authorities fixed at creation (01 §2), not rights. Missing from the design,
  to add: Memory's map rights (read, write, exec), `WATCH` (a wait-set source), `WAIT`. No `TRANSFER`: `GRANT` covers copy and send.
- **Status:** small non-negative integers, 0 is `Ok`, alone in x0/rax, results in other registers. Quark's wire values 0x00 to
  0x16 kept, then `Canceled` 0x17, `Stale` 0x18, `Poisoned` 0x19, `Limit` 0x1A (distinct from `BudgetExceeded`).
- **Registers:** arm64 `svc #0`, number in x8, arguments x0 to x5, status x0, results x1 to x3; amd64 `syscall`, number in eax,
  arguments rdi, rsi, rdx, r10, r8, r9, status rax, results rdi, rsi, rdx. Numbers sequential from 1 in implementation order
  (`cap_close` 1, `cap_attenuate` 2, `cap_copy` 3, `cap_info` 4), 0 invalid, never reused. Only `ipc_call`, `ipc_recv` and
  `ipc_reply_recv` would take the short frame (about 190 ns cross-core, but it clobbers callee-saved registers and makes
  `debug_regs_get` define those as zero for a thread blocked in a call): **the owner's call, needed before slice 6.**
- **Home:** one C23 header, `kernel-athanor/kernel/include/athanor/abi.h`, with typed enums and `static_assert`s (Q15),
  a golden-value check, and an ABI version word in the support page. A retired number is renamed `..._RETIRED_n`, never reused.

**Slice 3a (2026-12-17): arenas, capability tables and the four cap_* calls, on the host and in the image's build.** `core/Arena.swift`
(boot-sized arrays of 64-byte slots run by lib/object's `CountedSlot`, with D8's word and retirement; one exchange claims a
free slot) and `core/CapTable.swift` (01 §1's lookup with both generations; `cap_close`, `cap_attenuate`, `cap_copy`,
`cap_info`). Decisions the design left open, taken there: attenuate shrinks the slot's rights in place, copy stays in one
table until `Domain` exists, close takes no pin. 27 host checks over real pages (the host Crucible's pages are real memory
now, with `Crucible.pointer` for atomics): every way a handle can be wrong, a reused slot never named by an old handle, an
object's destruction revoking every handle in O(1), a pin holding the slot until the step ends, both retirements, full
table and arena. **Not yet:** the trap entry and the calls from EL0 (the image's harness still has its own `svc`
handlers; replacing them is slices 4 to 8), the per-domain lock, and the call-by-number dispatch table.

**Slice 3b (2026-12-17): the ABI's calls from EL0.** `core/Syscall.swift` dispatches the four `cap_*` calls from registers (number,
three arguments in; status and three results out; 0, retired or unmade numbers answer `unsupported`) and has host checks.
The image's lower-EL trap hands an `svc` to it while `abiMode` is set (the harness's own call numbers are not the ABI's, so
the harness's dispatcher is untouched until slices 4 to 8 replace it). `arch/arm64/abi_test.S` is an EL0 program that makes
17 checks through `svc` with the numbers of `abi.h` (a stale, null, wrong, dead-object and over-asking handle among them) and
reports through call 0xff, which exists for the test only; `arch_run_user` / `arch_leave_user` let the boot core run it and
carry on booting. `athanor-uefi-boot` checks "17 of 17", a control expects "16 of 17" and must fail; the whole athanor ctest
set (8 tests) runs in 97 s. No man page yet: the calls' pages come with the Athanor manual (D86 applies from the merge);
the athanor kernel is not what `vx man` documents today. **Next:** per-domain lock and `Domain` (slice 4), then Thread, scheduler and timer (5).

**Slice 4a (2026-12-17): Memory, Domain and the address space's bookkeeping, on the host.** `core/MemoryObject.swift` (Zero and Eager
objects over lib/memory's page index and the frame table; the index header's referrer count is the object plus every mapping,
so destroying the object leaves its mappings working), `core/MemoryWorld.swift` (`CoreFrames`, lib/memory's `MemWorld` made of
frame records: referrers in the high half of a record's first word, page-table entries in the low half), `core/Domain.swift`
(a domain's root and up to 127 mappings in one frame; `map`, `unmap` and `protect` with partial ranges splitting a mapping,
W^X, a ceiling that a protect never rises above, a zero-fill `fault`) and the Crucible's Translation group (`CrucibleTranslation`:
`newRoot`, `map`, `unmap`, `protect`, `translate`, `destroyRoot`, table frames lent by the core). The host Crucible has a
software page table; arm64's is a placeholder until 4b. 38 host checks, among them: only the touched page appears, zero-filled;
two domains see different memory at one address; a 600-page object, split three ways by a protect, leaves not one frame behind;
a full mapping list and a full frame table say `NoMemory`. **Known limits:** `MemoryObject.destroy` drops the object's reference
at once, which a step still pinning the object would race (slice 5, with the scheduler, brings the lock and a part 2 hook);
the domain lock is not taken yet. **4b:** the arm64 Crucible's page tables, an ASID, the fault path from EL0 and `vm_*` / `mem_create`
as calls (with their numbers, and Memory's map rights, which the design lacks: MAP_READ, MAP_WRITE and MAP_EXEC are proposed).

**Slice 4b (2026-12-17): the arm64 user address space, run.** `Crucible` (arm64) builds the user half of the page tables: a domain's
level-1 table is a copy of the boot table's kernel entries plus user entries in [128 GiB, 512 GiB) (4 KiB pages, tables lent by
the core, ASID in the root's top bits, `tlbi vae1is` per change, UXN unless execute, read-only or read-write at EL0). Until slice 2b
the kernel is identity-mapped under TTBR0, which is why user space sits above 128 GiB and why ASIDs run out at 255 domains (no
recycling yet). `vm_test.S` is an EL0 program in its own Domain: zero-fill on touch, write-back, a write to a read-only page and a
load from nowhere are refused and stepped over; the kernel then reads the frames behind the pages, destroys everything and counts
frames. Boot checks `athanor-uefi-boot` (7 of 7, 0 frames leaked) and `athanor-uefi-boot-vm-control` (6 of 7, must fail).
**Open for slice 4c:** `vm_*` and `mem_create` as calls (numbers, Memory map rights), the per-domain lock (slice 5), a second core
unmapping (stale TLB) and an ASID allocator that recycles.

**Slice 4c (2026-12-17): the memory calls.** `mem_create(pages, flags)` (5), `vm_map(domain, memory, offset, len, hint, prot)` (6),
`vm_unmap(domain, address, len)` (7), `vm_protect(domain, address, len, prot)` (8); the dispatcher now takes six argument registers.
Memory's own rights (design 04 lacked them): MAP_READ (1<<8), MAP_WRITE (1<<9), MAP_EXEC (1<<10); a mapping's ceiling is the
handle's map rights and the access it asks for must be inside them, so `mem_create` (read and write only) can never yield
executable memory, which comes from MINT_EXEC. A Domain handle needs MANAGE for the three `vm_*` calls. Known: `eager` is not
passed through `vm_map` (an Eager object's pages exist already; mapping stays lazy); the design should say so.

**Slice 5a/5b (2026-12-17): the object's part 2, locks, and the run queues on the host.** Owner decisions taken for slice 5: `addr_wait`
and `addr_wake` come forward from slice 7 (private key, no `owner`); the thread calls are `thread_create(domain, sched, entry, sp,
arg)` (made, not started), `thread_start`, `thread_exit`, `thread_info`, no `thread_yield`; the workspace's lib/object gained
`World.scrub` first (workspace b74242f; S2 models the hook and a scrub-at-kill flaw), re-lifted here. Done: `CoreWorld` runs the
arenas and its `scrub` gives a Memory object's reference back after the last pin; the frame table's free list and each domain's
address space take their locks; `core/SchedContext.swift` (priority, quantum, budget taken in slices by `beginRun` and given back by
`endRun`, a refill), `core/Thread.swift` (one frame: bookkeeping and the Crucible's register frame), `core/Scheduler.swift` (a record
per core with its own lock and a 256-level queue; place, start, pick, leave, wake, throttle and release); the Crucible gains the Cpu
(`coreCount`, `currentCore`, `kick`) and Context (`frameWords`, `initFrame`, `setResult`) groups. **Deviations to record:** a wake
takes the target core's lock instead of posting to a mailbox (no compare-exchange in `World` yet; the mailbox can replace it without
changing a caller); a Sched_Context and a Thread are one frame each (packing later); a thread that is queued or running is not freed
by `scrub` (domain_kill, slice 8, takes it off first). **Next:** 5c, the arm64 context switch, timer and the thread calls on the boot
core (replaces `abiMode` and `arch_run_user`), then 5d, secondaries.

**Slice 5c (2026-12-17): threads on the boot core.** `Kernel.enter(core, cause, frame)` (core/Kernel.swift, host-tested) is the trap's one
upcall: a tick preempts (the frame goes into the thread, the next thread's registers come out over it), a call goes through the
dispatcher, a fault is filled by the domain or ends the thread. New calls: `sched_create` (9), `thread_create` (10), `thread_start` (11),
`thread_exit` (12), `thread_info` (13); rights BIND (a context) and START (a thread). The arm64 machine part: the IRQ-from-EL0 vector,
`arch_run_frame`, the virtual timer (PPI 27) armed per slice, TTBR0 per domain. EL0 check (`thread_test.S`, boot line "threads: 8 of 8
checks passed, preempted yes, 2 exits, 1 fault kill, 0 frames leaked"): a thread makes a context and a thread through the calls and
spins without yielding until the child has run, which only the timer allows on one core; a second thread faults and ends with the
fault's code; a thread handle is refused where a context's is wanted. No timing is asserted. **Still the harness's:** `abiMode` routes
the tests; 5d moves the secondary cores into the scheduler and removes Sched.swift, Faults.swift, User.swift and the Croi bench glue.

**Slice 5d (2026-12-17): the other cores run threads.** Each core has its own save area for entering EL0 (`user_save` by core index); the
cores other than the boot core run `athanorCoreLoop` while a test is on: pick a thread, run it until the core has nothing left, wait
for the SGI a wake sends, stop when told. The EL0 check (`thread_mc.S`, "threads on 4 cores: 7 of 7 checks passed, 0 frames leaked"):
the boot thread makes eight workers through the calls, each adds to one shared word 400000 times with an atomic add, and the sum is
exact; the kernel checks every worker exited, every core ran a thread, no core's timer was still armed when it went idle, and no
frame leaked. A bug the run found: two cores faulting on the same page, the second must retry, not be refused (`Domain.fault`
answers true for a page another core filled; a permission fault is never filled). **Not yet:** the cross-core unmap-and-touch check
(slice 8's kill makes it the same story), Croi's `Sched.swift`, `Faults.swift` and the bench glue still in the image (they go with
userboot, 5f and 10), stealing, the mailbox.

**Slice 5e (2026-12-17): `addr_wait` and `addr_wake`.** `addr_wait(address, expected, deadline, owner)` (14) sleeps while the 32-bit word
at a private address still holds `expected`, `WouldBlock` (0x04, new) if it does not; `addr_wake(address, count)` (15) wakes the oldest
waiters of (domain, address) and returns how many. The check and the queuing are one step under the wait lock, and the caller leaves
its core under that lock, so a wake that follows a change cannot be lost; records are a bounded pool of 127. `deadline` and `owner` are
refused `Unsupported` for now: a deadline needs a timer queue per core, `owner` needs the priority lending that comes with Endpoint
(slice 6). EL0 check: the boot thread and a second thread hand a turn to each other 500 times across cores through the two calls, and
the count is exact (the multi-core boot line is now "9 of 9 checks"; the boot core is a scheduler core like the others until the boot
thread reports, wherever it ran). **Next:** 5f (`sched_configure`, `sched_info`, `core_info`, the budget refill timer and the deadline
timer queue, stealing if kept), then slice 6 (Endpoint) needs the owner's short-frame decision.

### Slice 6a (2026-12-17): Endpoint, Badge and the IPC calls

`endpoint_create` (20), `badge_mint` (21), `ipc_call` (16), `ipc_recv` (17), `ipc_reply` (18), `ipc_reply_recv` (19), with the
short frame (owner, 2026-12-17) and the 64-call ceiling (`ATH_CALL_LIMIT`). `core/Ipc.swift`: an endpoint is one frame
(lock, call queue with a limit, receiver list); a caller or receiver leaves its core under the endpoint's lock, so a reply cannot
beat the block. A request is up to 32 words copied through the caller's thread record (`UserMemory`, the one way into a
domain's memory). The reply token is a capability of kind ReplyToken (no rights, the call's serial in the slot's extra word),
spent by the reply, dead with its call. A badge is a capability (kind Badge, extra word = value) with CALL. Status `Busy` (0x0a)
past the queue limit. An ended endpoint fails its queued callers and waiting receivers `Revoked`. Not yet: capabilities in
messages (6b), priority lending and addr_wait `owner` (6c), direct hand-off (out of the first kernel), badge_revoke and the
`BADGE_GONE` notice. Tests: host `IpcTests` (5), and the 4-core EL0 program now makes 200 calls through a server thread
(checks 6 and 7, 11 in all).

### Slice 6b (2026-12-17): capabilities in messages

Up to 3 capabilities each way. The last `n` words of a message are handles; `n` rides in bits 8 and 9 of the `words` argument of
`ipc_call`, `ipc_reply` and `ipc_reply_recv`, and comes back in bits 32 and 33 of the words result. Each handle needs GRANT and
moves with the rights it has (attenuate first to send less); the sender keeps its own. The kernel stages them in the thread
record, installs them in the other side's table at delivery, and writes the new handles over the words. A reply token has no
GRANT, so it cannot be sent. A full table fails the call `NoMemory` and undoes the installs. Tests: host `IpcTests` (2 more).

### Slice 7a (2026-12-17): Signal, bit mode

`signal_create` (22), `signal_raise` (23, RAISE), `signal_wait` (24, WAIT; flag 1 polls). `core/Signal.swift`: 64 sticky bits and a
waiter list under the signal's lock; a raise that satisfies a waiter's mask hands it the bits and clears them in the same step, so
two waiters never share a raise. A destroyed signal fails its waiters `Revoked`. Not yet: a deadline (needs 5f's timer queue),
timeline mode, poison, Doorbell, Wait_Set. Tests: host `SignalTests`.

### Slice 5f-1 (2026-12-17): deadlines and the per-core timer queue

`core/Deadlines.swift`: each core's scheduler record holds up to 80 waits with a deadline (design 06 §4). The deadline is absolute
nanoseconds on the Crucible's monotonic clock (`Crucible.nanoseconds`; arm64: the virtual counter, converted in 128 bits); 0 means
none, and a time already past never sleeps (`TimedOut`; for `signal_wait`, deadline 1 is the poll and says `WouldBlock`). A wait with
a deadline is entered on the core it blocks on; that core's timer takes it off, pins the object it waits on (kind, arena index,
generation), takes the thread out of the object's queue under the object's lock and wakes it with `TimedOut` (0x15). A waker that
got there first makes the cancel find nothing, so a wait ends once; a wake removes the entry (`Scheduler.wake`). The core's
timer is set to the sooner of the slice's end and the earliest deadline (`Deadlines.program`); a tick before the slice ends and with
nothing queued resumes the thread. Calls: `addr_wait` a2, `signal_wait` a2, `ipc_call` a5, `ipc_recv` a3; `ipc_reply_recv` has
no deadline (its registers are full: use `ipc_reply` then `ipc_recv`). `owner` is still refused. Tests: host `DeadlineTests`, and
the 4-core EL0 program waits on a signal for 3 ms (check 8, 12 in all).

### Owner decisions, 2026-12-17 (after the Fable design review of Wait_Set, domains and userboot)

- **Call ceiling:** fit the full design under 64 by merging by rule now: one `info(handle, topic)` for the info calls, one mint call for
  the lease kinds, one line-control call. Numbers 25 to 32 are planned: `waitset_create/watch/wait` 25-27, `domain_create` 28,
  `domain_kill` 29, `fault_bind` 30, `domain_info` 31, `log_write` 32.
- **Console before Leases:** `log_write(buffer, len)` (32), gated by a LOG authority on the domain.
- **Userland port:** rewrite the floor, Sys and the native backend on Athanor's calls; no Croi-syscall compatibility layer (scope §7, §9).
- Wait_Set design (Fable): one waiter per set; 63 registrations a set, 8 per source; 4-word event records, at most 8 a wait; a watch
  copies what is already set; a destroyed source posts one DEAD event per registration. Domain lifecycle and userboot as in the
  review (kill in restartable steps; fault delivery as a kernel call on a bound endpoint; userboot gets Domain, bootfs Memory, Sched_Context).

### Slice 7b (2026-12-17): Wait_Set

`waitset_create` (25), `waitset_watch` (26), `waitset_wait` (27), `core/WaitSet.swift`, as the Fable review recommended: one waiter a set,
63 registrations a set, 8 watchers a source, events of 4 words (cookie, bits, kind | DEAD << 32, 0), at most 8 a wait. Sources so
far: Signal (its bits) and Endpoint (READABLE, posted on every queued call). A poster wakes the waiter by restarting its call
(`Crucible.restartCall`: the saved pc moves back over the `svc`), so the waiter drains in its own context and no user page is touched
under a lock. A fault while copying out puts every bit back. Not yet: Thread and Domain sources (with `domain_kill`), timelines, `BADGE_GONE`.
Tests: host `WaitSetTests` (7).

### Findings for slice 8 (2026-12-17, before it starts)

- **Arena size:** every kind's arena is one frame, so at most 63 objects of a kind (63 threads, 63 endpoints, 63 domains). Phase 2's
  userland needs far more threads and endpoints: the arenas must grow to several frames (the frame table has no contiguous
  allocation; the kernel maps RAM directly, so either a contiguous allocator or an arena of chained frames). Decide before userboot.
- **Domain record:** its 127 mappings fill the frame (words 4 to 511); the lifecycle words (state, exit code, parent, live-thread count)
  need room: take the mapping limit to 120.
- **domain_kill needs:** every blocking site records what the thread waits on (only deadline waits do today); `Scheduler.remove` for a
  queued thread; a pending-kill flag and a kick for a thread running on another core (it ends at its next entry); a count of live threads
  so the last one reaps the domain (mappings, root, table slots); the call's serial moved on so a server's reply to a killed caller is `Revoked`.

### Slice 8a (2026-12-17): domain_create, domain_kill, domain_info

`domain_create` (28), `domain_kill` (29, KILL), `domain_info` (31); `fault_bind` (30) is numbered and answers `Unsupported` until the
supervisor (8c). Every object records the domain that made it (arena slot byte 56; the capability table's header names its domain), and
`cap_copy` gained a2 = destination domain (MANAGE), the way a parent hands a child its first capabilities. A kill marks the domain
dying and every thread of it (`core/ThreadKill.swift`): a queued thread is discarded when a core picks it, a running one is kicked
and ends at its next entry to the kernel, a sleeping one is taken out of its wait (every blocking site records its object) and woken to
be discarded, a call a server holds has its serial moved on (the reply is `Revoked`). The last thread to end reaps the domain
(`Domain.reap`): mappings and page tables, every capability (a reply token closed unanswered tells its caller `Canceled`), and everything
the domain made, including child domains. The record and table go with the arena object (`Domain.release`). Every core drops a dead
thread's address space (`Crucible.activateBoot`) before it counts the thread out, so the tables can be freed. Mapping limit per domain: 120.
Not yet: budgets (`charge()`), the fault endpoint, EXITED/DEAD events for watchers, a kill racing `thread_create` into a dying domain
beyond the state check. Tests: host `KillTests` (5).

### Slice 8b (2026-12-17): log_write

`log_write(buffer, length <= 256)` (32): bytes to the console, whole under the console lock. It needs the LOG authority, a bit on the domain
record that `domain_create(flags)` passes on only if the caller has it (the root domain has it). It reads user bytes at any alignment
through `UserMemory.readBytes`. Tests: host `LogTests`.

### Slice 8c: the fault endpoint (2026-12-17; the owner approved Fable's design)

`fault_bind(domain, endpoint or badge with CALL)` (MANAGE on the domain; 0 unbinds; the binding is three words of the domain record, weak,
not inherited). A fault the kernel cannot fill becomes a call the kernel makes for the faulting thread on that endpoint, past the queue limit:
tag 0, eight words (thread id, kind 1 unmapped / 2 permission, address, pc, sp, syndrome 0 = ESR, syndrome 1, flags bit 0 = write), and bit 63
of the words value `ipc_recv` returns set (no `ipc_call` can set it). The reply tag is the verdict: 0 Resume, 1 ResumeAt (words pc, [sp, [x0]]),
2 KillThread (exit code `faultExit | address`), 3 KillDomain (word 0 the code). An unknown verdict, a capability or too few words is Invalid and
keeps the token. With no endpoint bound, or one that ended, or a server that ends or cannot take 8 words, the faulting domain ends (design 01 §6;
before this only the thread ended). Not built: a Thread handle as the target, the interposer (`debug_interpose`), the REPLY-holder count (a
server that closes its handle without destroying the endpoint leaves its faulters parked, though they stay killable). Tests: `FaultTests` (host,
9), and userboot proves it on arm64 (a second thread reads unmapped memory; the first answers ResumeAt, then takes the thread's ordinary call
with bit 63 clear); the thread test's boot thread answers a fault with KillThread.

## 13. Deleting Croi (from 2026-12-23)

Croi goes from this branch in commits of their own; what a later job needs of it is named here by commit and path, not kept in the tree.

### For the kernel that loads anywhere (the owner, 2026-12-23: the first job after the switch)

It reuses Croi's mechanism: a static PIE that the loader places where firmware has room, and relocates.

| What | Commit | Where |
|---|---|---|
| Placing and relocating the image, and the order of the whole path | ac4105b8 | `boot/Loader/Main.swift`: `bootKernel` (`allocatePages` for `elf.size`, then `elf.load(from:into:runningAt:)`) |
| The relocation: zeros, segments, then R_*_RELATIVE only | ac4105b8 | `lib/elf/Elf/ElfImage.swift`: `load`, `relocate` |
| The jump with the handoff's address in a register | ac4105b8 | `boot/arch/{amd64,arm64}/enter.S`: `croi_arch_enter_kernel` |
| Linking the kernel as a static PIE | 88d9b4ea | `kernel/CMakeLists.txt` (`croi_image`, which the loader's own link still uses: `cmake/CroiImage.cmake`, `ld/image.ld`) |
| The kernel's first steps from a handoff in a register | 1c150d19 | `kernel/arch/{amd64,arm64}/start.S`, `kernel/Kernel/Main.swift` |
| A place for a panic record the next boot finds, derived from where RAM starts | ac4105b8 | `boot/Loader/Main.swift`: `claimCrashLog`; `MemoryMap.lowestRam` |

Only for a higher-half kernel with KASLR (slice 2b, undecided), at ac4105b8: `kaslrEntropy` and `CROI_KASLR_*` (`lib/handoff/include/handoff.h`),
the boot page tables (`boot/Loader/BootPageTables.swift` over `lib/pagetables`, whose builder stays for the Mali driver),
`croi_arch_entropy` (RDRAND, RNDR), and arm64's MAIR and TCR in `enter.S`.

Things to know from it:
- Firmware's `AllocatePages` doesn't zero; `BootServices.allocatePages` and `ElfImage.load` both do, before the relocation.
- An image linked as ET_EXEC is refused by Croi's loader and a PIE by today's: the two change in one commit.
- Today's warm boot copies segments to their link addresses (`kernel-athanor/kernel/core/WarmBoot.swift`) and needs the same relocation.
- arm64 must have the relocated image cleaned to the point of coherency before the MMU goes off; the loader cleans what it knows to be the
  kernel's, so the range moves with the image.

### The panic's list of register writes (kept until the owner decides)

Croi's kernel could stop devices itself on the way down (D196): devmgr registered register writes ahead of time, and a panic replayed them before
its warm boot. Whether Athanor's kernel gets such a list, to stop the GPU's firmware for one, is open. Until it is decided these stay, though
nothing on the device uses them: `drivers/devmgr/host/PanicList.swift` with `drivers/devmgr/tests/PanicListTests.swift` (the sets devmgr made), and
`lib/quiesce` with its tests (the format, the checks and the replay). The call's layout is in
`system/sys/host/abi/include/power.h`. The kernel's side is only in the history, at 1c150d19:
`kernel/Kernel/PanicQuiesce.swift` (the registration and the replay over the machine), and its callers `Power.swift` and `WarmBoot.swift` beside it.

### The loader (the third commit)

It has one path now. `croi_handoff_t` is gone: `lib/handoff` keeps the memory ranges, which the kernel reads, and the loader's own records of
the console and the framebuffer. The options it read from the kernel's command line are gone with it (`croi.kaslr=off`,
`loader.console=dbg2`, `croi.panic=warmboot`). rv64's part is in the board's notebook (`docs/boards/orangepi-rv2/README.md`).

### The rest of userland (the fourth commit)

`user/m2` and the unused `kernel-athanor/lib/supply` are gone. m2 was the only measure of the kernel's and IPC's budgets: what it measured, how, and
the limits it held are in `docs/performance.md` ("Kernel and IPC"), for the speed pass; the source is at defc95fb. node-test stays as tier 1's.

Croi's launch-test and desktop-test are gone too, compared with Athanor's suites check by check. What no suite had is in one now: keys through
`/dev/kbin` and records through `/dev/mousein` (InputTest), an ARP conversation with the card (NetSuite), a name only dns could find and 9gate
before it is told (NamesSuite), a commit nobody asked for, a file removed before its mapping was read, and one let go for others and read again
(FsSuite), a pass session denied (lock-test), and what rc passes to rc (check-cpu.sh). Two have no counterpart, for want of the kernel's part:
a mapped file's page can't be evicted, as the kernel takes none back, and a service's memory can't be read, as it counts none. One is hosted
alone: a manual on the volume, bound before the image's. launch-test's budgets are in `docs/performance.md`, "Files, memory and ciphers".

### The ABI headers (the fifth commit)

The 20 headers of module CroiAbi are in `system/sys/host/abi/include`, beside the hosted Sys that speaks them. The device reads three of them for
itself: `processargs.h` (linkmap(6)'s record), `shared.h` (the processor's feature bits), and through `croi/runtime.h` what `croi/syscall.h`
includes. Croi's ABI tests are gone with the kernel's enums they compared: SysTests checks the hosted Sys's statuses against `object.h`, and TraceTests
the trace ring's layout against `trace.h`, and LdTests hold linkmap(6)'s record to its version. The lists of every constant and field a program built earlier relied on (`facts-<arch>.txt`) are at
19777736; Athanor's own is `kernel-athanor/tests/abi-golden.txt`.

### The rest of `kernel/` and its libraries (the sixth commit)

Nothing built them. Eleven libraries held the protocols of Croi's kernel, which its model checks explored: `lib/{cbs,channellife,chunked,clock,
dmalife,handletable,mutexlife,portlife,supplylife,tasklife,tlblife}`, last at cad61867. Athanor's kernel has its own models of the like
(`kernel-athanor/kernel/tests/Model`: leases, pins, a domain's end, the shootdown, sleeping, stopping), on the same checker (`lib/check`).

What an rv64 port of Athanor's kernel can start from:

| What | Commit | Where |
|---|---|---|
| CSRs and instructions: interrupts, Sv39 and ASIDs, Sstc, Zicbom, AIA's registers, V's state, the PMU, SBI calls, entering a new kernel | cad61867 | `kernel/arch/rv64/cpu.S`, their C declarations in `kernel/include/{kernel,aspace,cache,xstate,user}.h` |
| The trap entry, with the emergency stack; the context switch; user access with its fixups | cad61867 | `kernel/arch/rv64/{exceptions,thread,usercopy}.S`, `kernel/include/{stack,thread,usercopy}.h` |
| The first entry, and a hart that starts with its MMU off | cad61867 | `kernel/arch/rv64/{start,smp}.S`, `kernel/include/smp.h` |
| The interrupt controllers, timers, page tables, extended state and SBI's use of them | 1c150d19 | `kernel/Kernel/Irq/{Aia,Interrupts,Ipi}.swift`, `Time/{Clock,Timers}.swift`, `Vm/ArchAspace.swift`, `Sched/ExtendedState.swift`, `Smp.swift`, `Power.swift` |
| The RISC-V IOMMU | 1c150d19 | `kernel/Kernel/Iommu/RiscvIommu.swift` |
| The ISA from the RHCT, and the harts from the MADT | 1c150d19 | `kernel/Kernel/Acpi/{Rhct,Madt}.swift` |

The devicetree code, `firmware/dts` and the board's notebook stay in the tree (`docs/boards/orangepi-rv2/README.md`, "rv64's build and tests").

### Croi's calls in the manual (the seventh commit)

Section 2 has no page of Croi's calls now: the 31 were last at ed40f68b (`man/2/{account,bti,channel,counter,cprng,debuglog,exception,futex,handle,
interrupt,iommu,ioports,job,msi,null,object,pager,pmu,port,process,profile,resource,smc,supply,syscall,system,task,thread,trace,vmar,vmo}`).
Athanor's are the ath-* pages, and the Sys over them the sys-* pages. `vx man --check` asks for a page of every call in `abi.h`, and `vx loc` counts
those calls against a ceiling of 38 (D227).

### Croi's documents (the eighth commit)

`docs/kernel` holds only `rules.md` now, rewritten for Athanor. Croi's design notes were last at 2ac66a8f: `docs/kernel/README.md`, `roadmap.md`,
`zircon-divergences.md` and `design/{boot,cpu,debugging,drivers,hardening,iommu,memory,objects,user}.md`. A decision, a notebook or a source comment that names
one means it there. The board facts that only they had are in the boards' notebooks (the Radxa Dragon Q8B's is new). What a later piece of the kernel may want from them:

| For | Read, at 2ac66a8f |
|---|---|
| Driving an IOMMU: VT-d, AMD-Vi, SMMUv3 and v2, the RISC-V IOMMU; what QEMU's models do and don't | `docs/kernel/design/iommu.md`; the code is `kernel/Kernel/Iommu` at 1c150d19 |
| Pointer authentication, branch targets, SMEP and SMAP, KASLR | `docs/kernel/design/hardening.md`, `docs/kernel/roadmap.md` (K14j to K14s) |
| Timers under KVM: a TSC deadline runs on the host's clock, about 30 ppm off, and one past about 6000 s wraps | `docs/kernel/design/cpu.md` |
| Idle states, and a wake timer for those that stop a core's own | `docs/kernel/roadmap.md` (K15c), `docs/kernel/design/cpu.md` |
| Eviction and reclaim | `docs/kernel/roadmap.md` (K14a, K14f), `docs/kernel/design/memory.md` |

QEMU's arm64 `virt` has only the console's PL011: a second one crashed edk2 before the loader ran.
