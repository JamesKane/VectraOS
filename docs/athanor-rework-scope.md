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

**Phase 1's ABI gates, now designed (Athanor `9071d5f`, 2026-12-16):** Q13 and Q6 are decided (D8: a 16-bit pin count, 47-bit generation, retire at saturation; D9: a JIT-flag `Memory`), and the §5 gaps are designed in Athanor (`design/10` debugging, `02` §10 log rings, `04` §7.1 resize, `06` §4.1 reservation) and reviewed, **but none has run**. Their checks, S9 and the S2, S5 and S7 additions, are what remain **Gate phase 2:** the Node carriage spike, the call-ABI choice, and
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

## 12. Replacement plan (the owner, 2026-12-18)

The goal: finish the reimplementation so VectraOS runs on Athanor instead of Croi, and judge Athanor for replacing Croi on main. The branch
`athanor` (worktree `../VectraOS-athanor`, `kernel-athanor/`) has the kernel's phases 1 to 3 core, the launcher with supervision, Radharc's
desktop (`desktop-test`, 183 checks), taisced on virtio-blk, virtio-input, and V3's first slice (a byte link to the host over virtio-console, in
the clear; Noise is deferred, so D77 is superseded for that transport only). arm64 passes 13 ctests, amd64 10, the host `AthanorCoreTests` 118.
Deferred and waived from the exit: IOMMU (VT-d, SMMUv3), rv64, the board, Venus, audio, net beyond the link, TLS, 9gate, swarm, hot reload and
the SDK, Noise IK; and (slice 5, §12.9) devmgr, NVMe, xhci and usb-storage, sdhci, virtio-gpu 2D, an rtc driver, per-client `grant`, Croi's
`terminal` (superseded by `vt`).

### 12.1 What is missing (survey, 2026-12-18)

- **Build and vx.** `vx test` and `vx ci` build only Croi (`allArches` in `tools/vx/main.swift`). Athanor builds through the CMake presets
  `arm64-athanor` and `amd64-athanor` and the script `kernel-athanor/tools/build-user.sh`; `vx test --changed` boots nothing for an Athanor
  change, and `docs/risk.tsv` has four arm64-only rows. Six manifests against main's roughly 100. No release build (D209), no `vx boot`.
- **Kernel suites.** No counterpart to the 32 suites in `user/test/swift`, to `syscall-statuses`, or to the boot-baseline, panic, stuck, oom,
  lean, icount, devicetree, EL2, APIC, entry and reboot checks. `man/2` (104 pages) is Croi's.
- **Drivers.** Only virtio blk, input, console and PCI. Missing: devmgr, NVMe, USB (xhci, ehci, storage), sdhci, virtio-gpu 2D scan-out,
  RTC and clock, edu.
- **Services.** Present: launcher, taisced, console, linkd, radharc. Missing: proc, plumber, kbdfs, mouse, time, power, crashd, fatfs, ramdisk,
  bootfs, factotum, ndb, cpu; install, update, settings, trace.
- **Desktop and apps.** Radharc and its test exist. Not ported: terminal, vt, deskbar, tracker, notices, guide, inspector, preferences, about,
  chords, layouts, drive, the `ui/kit` apps, and the `man/1` commands (cp, dd, disk, ls, mkdir, mv, ps, kill, log, man, plumb, send, ...).
- **Host tools.** `vx cpu`, `trace`, `install`, `update`, `remote`, `icount`, `bench`, `mutate` target Croi images or protocols.
- **Docs.** `docs/roadmap.md` and `man/` sections 3 to 8 describe Croi's system; no Athanor call pages exist.

Open items inside finished work: no Signal on a lease (STATE is polled), no owner-death sever of a lease, no frame quarantine after a forced
stream end; the launcher has no apps from the volume (needs MINT_EXEC and the executable-attribute rule); factotum, the clipboard, the
windows-list events and the real launcher's client grants are not ported into desktop-test; last-reference death covers Memory and Signal only.

### 12.2 The exit test

`vx ci` passes with Athanor as the kernel on arm64 and amd64, with nothing run outside `vx`. `vx test arm64 amd64` on the Athanor presets runs the
ported suites: boot-smoke (against Athanor's ABI), lean, baseline and below-baseline, panic, stuck, oom, reboot, entry, release, log, trace and
trace-collect, launch, node, ipc, sys, pci, irq, acpi, desktop, terminal, vt, deskbar, tracker, notices, guide, kit, workspaces, settings, lock,
disk, fat, persist, power, cpu (over virtio-console), crash, warmboot, install. `vx man --check`, `vx loc --check`, the risk check and
`vx rc-oracle` are green. Retired as Croi-specific: `syscall-statuses` (an `abi.h` golden check replaces it) and the Channel, Port, PortRing,
PortRace, Counter, Vmo and Bind suites. The deferrals above are waived, listed in the exit run's note. rv64 is waived by the owner's deferral
(decision pending: scope §8 and §12 earlier said it blocks the merge).

### 12.3 Slices

Each slice lands with its ctests on both arches, its `docs/risk.tsv` rows, and (once D86 gates, see decisions) its man pages.

1. **vx and CMake wiring (M).** `vx test`, `ci` and `boot` take a kernel choice; the Athanor userland becomes CMake targets with real manifests
   and bootfs; `tools/qemu.sh` drives Athanor ESPs; risk.tsv rows per ctest; Croi stays the default until the exit run.
2. **Kernel conformance (L).** Athanor's boot-smoke suites from `user/test/swift`; panic, stuck, oom, baseline, lean, reboot, release; the
   `abi.h` golden check; `man/2` rewritten.
3. **System base services (L).** proc, time, kbdfs, mouse, plumber, power, ramdisk and bootfs, settings, log, trace; the `man/1` commands under rc;
   the launcher's volume apps and the desktop-test ports (factotum, clipboard, windows-list, client grants).
4. **Link services (M-L).** V3 slices 2 to 6 over virtio-console: 9P files and `vx cpu -c`, session with cons, interrupt and dial-out, rings
   (D103), warm boot and `vx remote boot` (a new kernel op), crashd, `vx trace`.
5. **devmgr and storage drivers (L).** devmgr, NVMe, xhci and usb-storage, sdhci, fatfs, disk, virtio-gpu 2D, rtc.
6. **Shell apps (XL, two slices).** `ui/kit`, terminal, vt, deskbar, tracker, notices, guide, preferences, each with its test. Its size depends on
   how much of `shell/` and `ui/kit` compiles over Athanor's `user/sys` and FDIO (to be measured first).
7. **Install and update (M).** boot-install and its slots, `vx install`, `vx update`.
8. **Exit run and docs (S-M).** roadmap, risk.tsv, man sections 3 to 8, the waiver list, a full `vx ci` on brimstone.

### 12.4 Decisions open for the owner

- Wiring: a `--kernel` flag on `vx`, or Athanor the branch's default kernel? (proposed: the flag, Croi default until the exit run)
- rv64: waived (the deferral) or still a blocker of the merge?
- Man pages: gate from slice 2, or owed until the exit run?
- Which QEMU-only drivers count for replacement (NVMe, USB, sdhci)?
- Unlock without Noise: factotum-based unlock in or out?
- Warm boot needs a kernel op outside Trap's closed set; the interrupt mechanism (D77's notes in Croi) is undecided.

### 12.5 Progress (2026-12-19, branch `athanor` at d7f3cd5f)

- Decision (owner, 2026-12-18): Croi is being replaced, so it need not keep working on this branch. Athanor is the kernel `vx` builds and tests
  (arm64 and amd64; rv64 left vx's arches); the `--kernel` switch is dropped.
- Slice 1 done (e1515da3): `vx test arm64 amd64` builds and passes; `docs/risk.tsv` maps to Athanor's ctests.
- Slice 2, mostly done: `abi-golden.txt` and its test (any change fails until regenerated), twelve `man/2/ath-*` pages with `vx man --check`
  requiring one per `ATH_CALL_*`, the baseline and below-baseline boots, and the `conformance` program (67 checks per arch), which found and fixed
  an amd64 hang after `domain_kill`. Still owed from the slice: the per-call status table (`call-statuses.txt`), the lean, reboot, panic and
  release boots (panic's cross-boot record, a stuck report and the debug/release split are kernel work or owner decisions: whether D209's split applies,
  whether OOM is "limit refused, nothing leaked" instead of Croi's watermark).
- Slice 3 done but 3g (branch `athanor` at f70858fa): 3a rc writes files (`>`, `>>`), FDIO writes, removes and reads services without fids, the launcher ends on
  every `until` service; 3b `ls cat cp mv rm mkdir touch sleep` as one program (`man`, a script command, is not ported); 3c the launcher's tree is the
  process list (`ps`, `kill`, `reboot`, `poweroff`; `ctl reboot|off` ends every service, then a Trap; ctest `athanor-uefi-boot-reboot` with the
  harness's `ATHANOR_EXPECT_EXIT`); 3d the plumber (14 checks; it starts no programs yet); 3e the console's `kprint` and `log` (4 checks);
  3f `bootfsd` serves the image as files and rc starts `/data/bin/NAME` from the volume. 3g is moved into slice 6: the `grant` directive is
  designed there, with the apps that need more than one client of Radharc (the checks of clipboard, windows-list and factotum come with them).
- Slice 4 done but 4f, 4g and 4h (branch `athanor` at 85dcd9ed): 4a-c `vx cpu --socket PATH -c CMD` runs rc on the node over the virtio console in
  the clear: the host serves its tree in 9P2000 (`Link.unix`, `CpuTerminal.runClear`, `dev/exit` ends the session), `linkd` (now a launcher
  service) is the node's 9P client, a `NodeHandler` over the terminal's tree, and starts rc with `/mnt/term`; rc's output reaches `dev/cons`
  (`FS.writeConsole`); 4d an interactive rc (prompt, lines from `dev/cons`) and one session after another; 4e the launcher records faults no
  thread handled (`/svc/launcher/crash`, in memory, the last 32, read over the link by the boot test). Owed, plainly: 4f `vx trace` (Athanor has
  no sampling trace to collect: the trace writer is kernel work still to come), 4g warm boot and `vx remote boot` (the new kernel op: Trap
  `boot(Memory)`), 4h D103's ring option, notes (^C) over the link, crash records on `/data` and with registers and mappings.
- Slice 6a done (branch `athanor` at 70166fca): Kit lost `@MainActor`, async handlers, the key-path `Binding` and the generic `Keyed`, and
  compiles for Embedded; `KitPlatform` (`kernel-athanor/user/kitplatform`) is one Kit session in one Radharc window (input ring to UICore
  frame input, two images, presents on credits, `deliver` to hand work to the loop's thread; no resize, popups or menus yet, 10 ms input
  poll); About, Inspector (the launcher's services as its list), Preferences (the Keyboard area, over `/data/Settings`) and Guide (the pages the
  image carries) run in windows, checked by `athanor-uefi-boot-apps` on both arches (each says in the log that its window drew). Owed in 6a:
  checks of what is on screen (Radharc's `pixel`), input checks, popups and menus, resize. The launch waits for linkd's two host sessions.
- Slice 6b, under way (branch `athanor` at d7fd93fc): `Session` now opens any number of windows (`KitWindow`: close, move, focus, redraw,
  a panel's clock). Tracker shows one folder window on `/data` (the feed polls its channel every 100 ms; no query window, plumber routing or
  chooser yet). The launcher starts apps on demand: a manifest's `app LABEL` keeps it from starting with the others, the tree's `apps` lists
  them and `ctl start NAME` (`start(1)`) starts one. Deskbar is a panel with the apps, Radharc's windows grouped by app and the clock; its
  test starts About through the link. Fixed on the way: linkd cleared its buffer after a session and raced the next command (the intermittent
  `athanor-uefi-boot` failure). `vt` is begun (rc in a window over a `dev/cons` node with a line discipline; not yet built into a boot).
  Owed in 6b: deskbar's gauges, Recent lists, Find, drawer and capture lamp; notices; terminal's pty and keyboard path; the `grant` directive;
  popups, menus and resize in `Session`; checks of what is on screen and of input.
- Notices and `grant` (branch at the notices commit): notices runs (slips, drawer, clipboard into `/data/Clips`), serving one tree whose `post` line
  names its app. Fable (2026-12-19) advised that per-client grants are not needed for the exit: Athanor's Radharc gives every client all nine grants, a
  known regression from Croi (least privilege), to land after the boot. The design: a `grant SERVICE a,b,c` directive; the launcher mints a badge with a
  reserved high half for each client and passes Radharc a `client=` arg per manifest; `IPCService` resolves such a badge's root through a hook; Radharc
  populates one view per client. A test: a client granted `shell` is refused `clipboard`. Notices' per-client attribution waits for it.
- Slice 5a done (branch at d638915e): `blkd` serves each virtio disk as `sdN/data` (ranged file, 32 KiB a call) and `sdN/ctl`, starting a disk when
  first asked; taisced holds no hardware and takes the last disk with a Taisce volume or a blank one; userboot's taisced step is gone. A stall seen on the way (about 40% of amd64 boots, with two disks started) was a data race in the
  launcher: its start loop appended to `running` and wrote its fields while the fault thread read them. `start()` now runs under the launcher's lock
  (the supervise loop already held it); 8 of 8 amd64 boots with both disks started then passed. (A lock taken inside `start()` itself deadlocked a
  restart, since supervise holds it: the callers take it.)
- Slice 5 done (branch at 89a497f8; arm64 and amd64 pass `vx test`):
  - 5b: blkd reads each disk's GUID table and serves sd(3)'s `ctl` words and a file for each partition; `disk` (the Croi DiskTool, moved to
    `user/disktool`) edits it. `athanor-uefi-boot-disk`: a disk the host made (`vx disk`, three partitions of other systems' types) is the guest's
    third (sd2, harness `ATHANOR_DISK2`); over the link `disk` lists it, makes `taisce` in the rest, names and deletes it.
  - 5c: `fatfs` (FatService rewritten over Athanor's Node server, Fat32 unchanged) serves a partition at `/mnt/esp`; `athanor-uefi-boot-fat` on a
    variant bootfs (`variant.cmake`): files read and copied over the link, then the host reads the ESP byte for byte and runs `fsck_msdos`.
  - 5d: taisced keeps its volume in a partition of a disk that has a table; `athanor-uefi-boot-power`: files written, `reboot`, read back,
    `poweroff`, `vx fsck` clean. Harness `ATHANOR_LINK_ENDS` for a command that ends the guest.
  - 5e: no `timed`, no service: the loader reads UEFI `GetTime` before ExitBootServices into handoff words 42 and 43, the kernel puts them in
    the support page (words 4 and 5), `Clock.realtime` adds the counter's time since; `date(1)`; `athanor-uefi-boot-time` (the guest's date is the
    host's). Nothing sets the clock. The decision was the plan's proposal, taken without the owner (it adds two handoff words and two support-page
    words; nothing else changes), for review.
  - 5f, the waivers recorded: devmgr (drivers bind by PCI id in their own programs with `authority 5`; a lease-narrowing op is owed), NVMe, xhci and
    usb-storage, sdhci, virtio-gpu 2D, an rtc driver (and so a set clock), per-client `grant`, the launcher's data race fixed but its stalls not
    root-caused beyond it. `terminal` (Croi's pty/kbdfs multiplexer) is superseded by `vt` (rc in a window) and not ported.
- Slice 2 and 4g, later (branch at d7f3cd5f; arm64 and amd64 pass `vx test`):
  - Panic: every kernel stop says `athanor: PANIC: ...`; `athanor.panic=fatal|fault` on the command line makes the kernel stop on purpose
    (`athanor-uefi-boot-panic`, man 7 panic). An out-of-memory conformance check (memory refused with a status, frames back after close). Still owed: a
    record that survives a reset, a stuck-core report, and the debug/release split.
  - 4g warm boot: Trap function 3 (`WARM_BOOT`, request = a header in the caller's memory) stages the kernel ELF and bootfs in frames of their own,
    checks the ELF, rewrites the handoff (bootfs words, range table, command line, clock, a count of warm boots in word 44) and calls the machine's
    step (`kernel/src/WarmStop.swift`, `src-amd64/WarmStop.swift`, `arch/*/warm.S`): other cores off (PSCI `CPU_OFF` / `hlt`), wired interrupts masked,
    a trampoline in RAM's first 64 KiB copies the segments over the kernel (arm64 with the MMU off, amd64 on its own identity tables) and enters. The
    kernel is ET_EXEC, so nothing is relocated. The launcher ends the services, clears PCI bus mastering and asks; `warmboot [KERNEL BOOTFS [option ...]]`
    uploads the files through the launcher's `warm/kernel` and `warm/bootfs` nodes. `athanor-uefi-boot-warm` (own images, then images over the link,
    about 150 s on either arch under TCG). The boot now makes the frame table before it reads bootfs (bootfs may be anywhere); a stray LAPIC tick from
    the old kernel is ignored by the new. Not done: `vx remote boot` is untried against it, and a cpu session does not survive a warm boot (nothing
    reconnects).
- Slice 4f done (branch at d2283099; arm64 and amd64 pass `vx test`), from a Fable design: Trap function 4 `TRACE(memory, hz)` turns on `core/Sample.swift`, which
  writes each core's tick sample (kind 64, the interrupted thread's counter, its tid = domain index + 1 shifted 12 | thread) into that core's one-shot
  ring of a trace(6) region the launcher made, so `kernel.trace` is the Memory's bytes as they are; `cap_info` on a Domain answers its index + 1 in r3. The
  launcher serves `trace/ctl`, `trace/kernel.trace` and `trace/procs` (the programs it started and their executable segments in the boot image), and the
  `trace` command (a `commands` name, as rc runs no scripts) drives it. `athanor-uefi-boot-trace` runs `trace 1 DIR pages 1` over the link and has
  `vx trace print` and `vx trace profile` read it. Found on the way, and fixed: linkd sent a 9P message in one console write, which takes 4096 bytes, so
  any write of the terminal's files over about 4000 bytes failed (`cp` of a 4 KiB file to `/mnt/term`). Only user threads are sampled (idle and kernel
  time are not); the start's and stop's own sample keeps a recording of an idle machine from being empty.
- The owner's three kernel items done (branch at 2f66979a; arm64 and amd64 pass `vx test`, and both `-release` trees pass `boot-release`):
  - The stuck report: `athanor.watchdog=SECONDS` sets core 0's timer once; it lists every core and every live thread with its state, what it
    waits on and its counter (`core/Watchdog.swift`, `src/WatchdogReport.swift`, man/7/watchdog; `athanor-uefi-boot-stuck`).
  - The panic record: a panic keeps the system log's tail in the page at RAM_BASE + 112 MiB, which nothing clears; the next boot says `THE PREVIOUS
    BOOT PANICKED` and prints it (checksummed, cleared once told). `athanor.panic.reset=1` makes a panic reset the machine (firmware SYSTEM_RESET)
    so it comes back by itself; a record found also stops the `athanor.panic=` test, so that test is one reset, not a loop. QEMU and edk2 keep the
    page across the reset on both arches (`athanor-uefi-boot-panic-record`, which drops `-no-reboot` through `ATHANOR_REBOOTS`). Not done: the
    cache clean a board needs, registers beyond the message, a backtrace.
  - The release build (D209): `CROI_DEBUG` off builds the kernel with `-DATHANOR_RELEASE`, which leaves the self-tests, the benchmarks and the
    panic test out of `Main`; `boot-release` (the `-release` presets, `esp-release`) checks the image names none of them and boots the system to its
    services' answers. `vx ci`'s release step is back. Not done: gating the frame table's start-up exercise, and the image is not smaller.
- Slice 8 begun (branch at the commit after d7f3cd5f): `vx ci` on the Mac passes everything but `host-test`: arm64 and amd64 builds and suites,
  `man`, `loc`, `risk`, `hardware` (the support list now names Athanor's tests; IOMMU, EL2, usb-storage, audio, soft video, KVM and rv64 rows are
  `planned`), and `vx` no longer builds a release tree (nothing to check until the debug/release split exists). `host-test` (`swift test`) fails: Kit and
  the apps lost `@MainActor` for Embedded, so the apps' host tests (tracker Feed, windows) no longer build; the owner's call (2026-12-19): tests not directly about getting Athanor
  running as the kernel under the current userland are not cared about, so `host-test` is not an exit condition.
- Owner, 2026-12-19: D209's debug/release split applies to Athanor's kernel, and the panic's cross-boot record and a stuck-core report are wanted. Done
  (see below), after 4f; 4h is left for last, if time.
- Slice 7 done (branch at 4041bb61; arm64 and amd64 pass `vx test`), as §12.10 designed it:
  - 7a: the Athanor loader profile runs `BootEntryRequest` and `Slots.choose`; harness `ATHANOR_BOOT_IMAGE`, `ATHANOR_VARS`, fixed PCI slots;
    `athanor-uefi-boot-entry`.
  - 7b: `install` over blkd, DiskTool and Fat32 in process (`user/programs/install`, shared `Fat32Disk` and `InstallPlan`); `athanor-uefi-boot-install`
    runs three boots of one firmware store (install over the link beside another system, the stick's loader makes the entry, the target boots and
    its taisced formats the new partition). Found on the way, and fixed: **FrameTable never cleared its lock word**, so a table that landed in low RAM
    the firmware left dirty hung the boot (amd64 with a bootfs over 27 MiB: the install image's); blkd's disks now share a line and one request is
    on them at a time. A line has one owner, so a device of another program on the same pin can't start (the install image has no desktop for that
    reason); sharing a line in the kernel is not designed.
  - 7c: `update` over Node (`/mnt/esp` by `fatfs --boot`, which finds the partition holding `croi/bootfs.img`; fatfs gains a `status` leaf);
    `autocommit` is a manifest that runs `update --commit --if-trial` once the services before it are up (no kernel or launcher change; `update.commit=manual`
    is "leave the manifest out"); `vx update --socket`. `athanor-uefi-boot-install-slots`: five boots of one installed disk (update into slot b on
    trial and the record; slot b starts and commits; a trial staged and rolled back, then staged with one try and a bootfs that can't come up; that
    trial fails; the good slot starts and the record says `failed`).
  - Defaults taken without the owner: `vx install` (Croi's app installer) waived; ESP names stay `\croi\...` and `\EFI\vectra`; update over a clear link
    is insecure (QEMU only); the ESP is found by its file, so two installed systems on one machine aren't told apart.

- 2026-12-20, late: the known open items and Cortland's requests, agents in parallel, merged on `athanor` (not pushed; at 1aceec7e plus
  the MSI merge 1c89584f). Link: ring writes (`FS.writeFile`), FDIO descriptors moved to a ring after two full in-order reads, the router
  test waits on linkd's state line, ringtest's race fixed. Kernel: `call-statuses.txt` checked by host test and boot, release gates the
  frame-table exercise, the panic record cleaned to memory, crash records with registers on `/data/crash`. Plumb: Tracker routes documents
  to vt. Kit: popups at the UI scale and beside the panel, deskbar status, menu/drawer/lamp checks, frames judged whole (Radharc's `pixel`
  area answers a frame number and, per area, since which frame it is unchanged). Bugs found by the design review (Athanor-workspace design
  draft 4, 285613d) fixed: budgets refill (lazy, a throttled thread waits on a deadline), a shrink is refused while a Stream holds pages, the
  load words' seqlock has its fences, a taken call drops its deadline. The owner's decisions D16-D18 (2026-12-20, design 09): call 36
  `sched(op)` (CONFIGURE, INFO, BIND, YIELD; the launcher's `priority N`, radharc at 8), the deadline queue unbounded (a sorted list
  through thread records), MSI/MSI-X lines (lease op 14, GICv3 ITS on arm64, per-core IDT vectors on amd64, a 252-entry line table, each
  line steered to a core in turn), DESTROY of one Window/Line/Stream (op 15), answers to Cortland. Failures found and fixed at their cause:
  the 150% popup check clicked before Radharc routed an earlier release; the vt echo check could not join an area's bands under load; the
  arm64 warm stop slept in a `wfe` nothing woke (cores now count themselves and `sev`); amd64's warm stop guessed 3 s and 1 ms (cores now
  park in a stub the copy never writes and mark themselves halted); 0b150b54's hwprobe asked for eager resizable memory, which broke every
  boot until merged with its fix. Full `vx test arm64 amd64`: green, 120 s and 123 s. Open: userland on core 0 only, no IORT, design
  draft 4 not yet updated for D16-D17 as built, no board run.

- 2026-12-20, evening: userland on all cores (owner: steal now, `athanor.cores=N` kept as a switch, priorities per core), merged on
  `athanor` at f95939dd (not pushed). Fable surveyed the pin (the harness booted the scheduler with one core); three agents built it:
  cross-core safety in the core (a CapTable lock, a per-thread wake claim, seqCst kill and state, thread_create against domain_kill,
  pinned sweeps, the pending call set before the wait, the `kick` cause, work stealing), the machine side (atomic arm64 ASIDs, amd64
  shootdown and spin waits honour warm stop, kicks into user mode, a frame per core, cores(7)), and the checks (smpstress(8), the boot
  line `threads ran on N of N cores` with an `athanor.cores=1` control, conformance spinners on every core). Failures found under load
  and fixed at their cause: an object destroyed twice when a domain's sweep raced its last close (part 2 on the poisoned slot, `far
  0xdead`; host test), work queued behind a running thread now kicks an idle core, Kit lost a changed frame built without a credit (any
  app's last change could stay off screen; vt's echo showed it), the focus check clicked under the deskbar, the load words read with plain
  loads (a reader spun at EL0 on a hoisted odd sequence), the watchdog never ticked on an idle core 0, a timed wait's expiry could end the
  thread's next wait. A timed-out boot now keeps every CPU's registers, symbolized. Full `vx test arm64 amd64`: green, 130 s and 133 s.
  Open: a hang in the kernel bench before userboot (recursive EL1 aborts printing the S3 line; twice, not since), no IORT, a line never
  moves core (built since: STEER), no board run.

- 2026-12-20, night: arm64 ITS DeviceIDs from the IORT (`lib/acpi/AcpiRoot/Iort.swift`, heap-free, bounded; the loader passes a
  table in handoff words 46-47; root complex to ITS directly or through an SMMU, which is not programmed; no IORT keeps the requester id).
  MESSAGE's requester argument carries the PCI segment in bits 16-31. A second IORT parser beside `drivers/bus/acpi/lib/Remapping.swift`
  (devmgr's, for SMMU stream ids): to be folded into one when devmgr moves to Athanor. Full `vx test arm64 amd64` at df3088f3: green,
  127 s and 134 s. Design 06 updated for what is built (Athanor-workspace aa018b1).

- 2026-12-20, late night: interrupt wake preemption and line migration (owner: explicit STEER needing DESTROY, the driver reprograms
  amd64 MSI, the call path fixed too). An interrupt or a call that wakes a higher-priority thread onto its own core switches at once (the
  kick path; `outranked` on every call return); a thread binding itself to a lower context yields at once to an outranking queued one.
  Lease op 16 STEER(line, bit, core): ITS MOVI and SYNC, IROUTER, IOAPIC with the Remote IRR check (`busy`), amd64 MSI address and data
  returned for the driver with the old vector kept as an alias until the next steer or close; `PCIBus.steer` rewrites MSI-X or MSI (not
  yet called by a boot). A wired line's controller is now configured under the Lines lock. Full `vx test arm64 amd64`: green, 125 s and
  134 s. Open: the kernel does not move lines by itself (following the consumer, balance, reserved cores deferred).

- 2026-12-20, later: design questions Q38 and Q43 fixed (owner). Q38: ending a Window (DESTROY, lease end, its maker's domain ending)
  unmaps it from every domain that mapped it before the call returns, through the one sever path (`Domain.severDevice`); a map racing
  DESTROY is severed and answers `revoked`; a lease now ends with the domain that made it. Q43: a capability table is a root frame and up
  to 8 chunk frames taken one at a time (1022 handles still); `domain_create` takes one frame, no contiguous run; `find` costs one load
  more, under the lock it already took. Full `vx test arm64 amd64` at 18f64f93: green, 126 s and 121 s.

- 2026-12-20, later still: design questions Q39 and Q40 fixed. Q39 (owner): a driver masks its own message vectors in the device
  (`PCIBus.maskVector`: the MSI-X entry or MSI's per-vector mask, else MSI enable as a whole, losing messages meanwhile); the kernel has
  no mask operation for message lines. hwprobe masks edu's vector, raises it, unmasks and checks the line counted exactly one. Q40: lease
  op 17 DERIVE(lease, vectors) makes a child lease over the parent's pages with a vector count carved from the parent's (default none);
  a wired line costs one vector, a message line one per vector, `limit` past the budget; vectors come back on DESTROY or the lease's end,
  and a severed child returns its budget and severs what was derived from it. Open: every root lease holds all 252 vectors. Full
  `vx test arm64 amd64` at 5a14ce7f: green, 126 s and 120 s.

- 2026-12-21: first board runs of Athanor on the Orange Pi 6 Plus (reboot image). At 5a14ce7f the loader, kernel, 12 cores, the ITS
  with IORT DeviceIDs, every kernel self-check and all of userboot passed, then hwprobe stalled the board reading ECAM bus 0: the Sky1's
  MCFG has four allocations at 0x20000000 (buses 48-79, 96-127, 144-175, 192-255) and a config read outside them never completes. Fixed
  (4274c83b): one MCFG reader (`user/pci/Ecam.swift`) walks every allocation within its bus range and follows bridges (device 0 only below
  a root or downstream port); a requester id carries its bus; QEMU-only probes print `skipped, no <device>` when the walk finds none, and
  a QEMU boot printing one fails; taisced and linkd end cleanly without their devices, and the launcher answers `stale` on a service that
  ended before answering. New test `athanor-uefi-boot-novirtio` (NVMe ESP, no virtio, no edu). Board run at 71b68243: passed (conformance
  118/118, smpstress 67/67, GOP framebuffer 1920x1080, launcher reboots to FreeBSD). Full `vx test arm64 amd64` at 4274c83b: green, 126 s
  and 121 s. Open: no board drivers (NVMe, RTL8126); a root lease can window an undecoded hole whose access stalls the machine.

- 2026-12-21, later: board drivers (6d17b980). The PCIe SMMUv3 reads off (CR0 0, GBPA 0: bypass) at kernel entry under Athanor's boot,
  so DMA needs no change and D12 holds. NVMe (`user/nvme/`): one admin and one I/O queue pair, MSI-X through lease op 14, read only on any
  controller but QEMU's scratch disk (writes and changing admin commands refused in the library and by blkd); blkd serves NVMe as `sdN`
  with the device's sector size. The ITS device table now covers every requester id below 65536 (the board's are above 8192). RTL8126
  (`user/rge/`, Croi's chip code compiled in place): MAC, link state, a frame through the MAC's loopback; no network stack. Board run at
  73032f0e: passed; both disks identified, GPT read over MSI-X; both NICs looped a frame, one link up at 1000 Mb/s. Full `vx test arm64
  amd64` at 6d17b980: arm64 green 128 s; amd64 failed once on apps-test's "Inspector: raised to the top" (98 of 99), which passed alone on
  rerun and has no earlier failure on record. Open: no network stack, first namespace only, rge polled.

- 2026-12-21, later still: Q44 (owner, from Fable's options) and the bus manager. Board probe: empty slots inside decoded buses read
  all-ones, none stall, so the ECAM guard suffices. The loader hands the MCFG allocations over (handoff words 48-49); WINDOW answers
  `noRights` for an ECAM bus no allocation decodes, guarded up to the last decoded bus at each base (all 256 at the Sky1's). DERIVE takes
  a reserved range (0, 0 = the parent's). arm64: an SError from EL0 is a fault of the running thread (esb and DISR at entry where RAS is
  present), and a core that stops taking ticks is reported by another, with its thread, domain and device windows, into the panic record
  before the SBSA watchdog resets (seen on the board with a deliberate stall). Drivers no longer call ROOT: userboot for its probes, then
  the launcher, hand each driver its functions' config and BAR Windows, Stream and Line from a lease derived for it, severed when it ends
  (`user/pci/BusManager.swift`, man/3/pci); a manifest names devices with `device`/`framebuffer`, and no manifest grants HARDWARE. Only
  the launcher, userboot and hwprobe hold the root. Board runs passed (reboot image). Full `vx test arm64 amd64` at 2567232f: green, 129 s
  and 119 s. Open: nothing refreshes the board's SBSA watchdog outside the bench path, so a board boot resets about 30 s after the loader
  arms it; a driver can still move its own BARs (Q32).

- 2026-12-21, evening: the board's SBSA watchdog is refreshed (a44abe07). Core 0 rewrites WOR once a second from the first program's
  start, only while every other core takes its ticks, so a stopped core is reported and then resets the machine; a machine with no SBSA
  watchdog sets no timer for it. Board: a scratch image sleeping 70 s stayed up and rebooted on cue. QEMU boot checks pass on both
  arches but for amd64 `athanor-uefi-boot-warm`, which timed out once more (the second since the bus manager merge; passes alone). The
  first such failure stopped with CPU 0 in user code at 0x20000000c6 with sp 0 after the warm kernel's EL0 checks.

- 2026-12-21, night: the amd64 warm-boot hang fixed (4954201e). Core 0 took another core's warm-boot kick inside a trap and entered the
  new kernel before the EOI; the new kernel's LAPIC kept vector 48 in service, which held back the timer (32), so the warm kernel's thread
  test waited forever for a preemption (QEMU: ISR 48, IRR 32, PPR 0x30). `startLapic` now ends every interrupt it finds in service, on
  every core; a debug self-test holds a kick in service, restarts the LAPIC and requires it cleared, judged in uefi-boot and in both
  kernels of the warm check. The boot checks' waits are wall-clock deadlines now (a 300 s limit had run far longer than ctest's timeout,
  so a hung boot lost its console). 15 warm boots in a row clean. Full `vx test arm64 amd64` at 4954201e: green, 125 s and 113 s.

- 2026-12-21, owner: **adapt the seam, don't rebuild userland.** The branch had drifted into a parallel userland under
  `kernel-athanor/user` (~30k lines: its own sys, ipc, node, radharc copy, pci, nvme, rge, blkd...), against principle 1 and §4.2. The plan
  (Fable's inventory): fold `kernel-athanor/user/sys` into `system/sys` (Athanor's objects replace Channel, Port, VMO, Resource,
  Interrupt, DMA, Job, Debuglog; names whose meaning survives keep their spelling; handles 64 bits); then in parallel IPC (one wire, one
  generator, the session runtime), the floor and libc over Athanor keeping `td_*` with Croi's program model (PIE, floor, libc, D124
  loader), and DriverHost reading the bus manager's grants; then Node and FDIO; then the launcher on Domains, the block drivers, the
  network (virtio-net and rge, then `services/net`), and devmgr holding the root lease; then the program swaps and the deletion. Each
  slice's exit is the existing ctests; each retires its duplicates under `kernel-athanor/user`. Owner's decisions: Croi's program model;
  kernel fixes for the badge limit, Q24 (before the launcher and driver slices), an I/O port lease op and a random source, a Signal on a
  lease's end and Q22; devmgr holds the root lease; main stays frozen on Croi and `kernel/` stays as reference until the deletion slice;
  the athanor ctests keep their names, conformance, smpstress and hwprobe become kernel suites, and a probe's check moves to the real
  component with its control; SysHost on AthanorCore later.

- 2026-12-21, later: **the kernel fixes the seam needs, and slice 1, are merged; full `vx test` green at 094680cb** (arm64 128 s, amd64
  113 s, 24 tests; the two arches in separate runs of the same commit). Q24 and Q22 (96af17c6): Memory, Signal, Wait_Set and Doorbell
  die at their last handle; Domain, Thread, Sched_Context and Lease with their maker; an Endpoint at its last REPLY handle, its callers
  getting `Revoked` (the owner's decision); the Doorbell (call 38) with its gone notice. A server must close a Memory a client gave it when
  the client's badge goes. Kernel gaps (32650c86): 4096 live badges an endpoint, lease ops PORTS (amd64) and NOTIFY, `random` (call 37).
  Slice 1 (094680cb): one Sys in `system/sys` over Athanor's objects; `kernel-athanor/user/sys` and `user/lib` are deleted, and Croi's
  API is kept in `system/sys/host` for the host build until SysHost runs on AthanorCore. No board run since these merges.
  Open: one amd64 kernel panic (#UD, reported in `Domain.unmapPages`) in `athanor-uefi-boot-router`, seen once on the slice 1 branch with
  Q24 merged and not since; being chased on `athanor-unmap`. Slices 2a to 2c wait for it.

- 2026-12-21, evening: **the copies are gone and slice 2a is merged (athanor 4aad98b7).** 1b6ec7df: the Athanor programs compile the
  original Radharc library, fs, install, update, boot slot and disk sources (6,145 lines of copies deleted), the shared trees are build
  dependencies (`kernel-athanor/user-sources.cmake`; an edit in `ui/` or `services/` did not rebuild them before), and install and disk
  draw GUIDs from `CPRNG.draw`. 4aad98b7: one IPC in `system/ipc`, one wire and one macro generator; Croi's channel transport stays in
  `system/ipc/host` for the host build. Settings and the fs client are the originals.
  Not green: at 1b6ec7df arm64 passed 26 of 26 and amd64 failed 2 of 24 (a console line cut by another core's, fixed on `athanor-unmap`;
  a power-off past its 60 s on a loaded Mac); no full suite has run at 4aad98b7.
  Kernel faults, on `athanor-unmap`: the `unmapPages` panic is a domain's record freed during its reap (fixed there, f8034c70, with a host
  test); a core spinning in `Domain.lockWatchers` from `WaitSets.close`, seen with and without that fix; a silent stop after a domain
  kill, seen once with it. That branch is not merged until these are explained; slice 2b waits for it.
  The owner's decisions for slice 3 (Fable's advice): `Client(channel:)` stays as it is and attaches on first use, a failure coming from the
  first call; `takeChannel()` hands an attached session on inside its process, and in another process its first call fails; a native
  `Channel.create` is an endpoint and a badge on it, one endpoint a pair; a one-way send may wait until its receiver takes it, so code
  that relied on queueing is found and fixed. Slices 2c and 3 are in progress.

- 2026-12-21, night: **the kernel fixes (1823d1fe) and slice 2c are merged; the board run passed.** Kernel: a domain's, a thread's and a
  scheduling context's record last until nothing uses them; a core leaves a program's address space before the thread can be seen as gone (the
  silent arm64 stop: a core was left on a freed root, which also maps the kernel); a Wait_Set never ends under the lock of the source that
  posts to it (the `lockWatchers` hang); ranges near 2^64 are `Invalid` and no longer trap the kernel; a panic inside a panic says so.
  All three faults were in 094680cb's kernel; each has a host test that fails without its fix (AthanorCoreTests: 211).
  Slice 2c: `drivers/host` runs on Athanor and keeps its API; blkd, radharc, linkd and the probes use the shared virtio, NVMe and RTL8126
  libraries; the PCI walk and bus manager are `drivers/devmgr/pci`; an NVMe disk is read-only unless its program's rule says otherwise.
  Board (4ab095cf): both RTL8126 chips with loopback and a 1000 Mb/s link, both NVMe disks read only, conformance 118, smpstress 67.
  Tests at 4ab095cf: the eight boots that use it pass on both arches. No full suite in one run yet: this Mac was loaded (up to 72), and
  boots ran past their 60 s; one is owed when it is quiet.
  Open: the amd64 warm boot stalls rarely (3 seen, before and after the fixes); after a thread blocks, the kernel still reads its record
  unpinned; the cost of the added address-space switch and counts is not measured. On arm64 a program's own trap (`brk`) turns the machine
  off: being fixed.
  Decided by the owner: `mem_create` gets a Contiguous flag, with the Stream it is for and an alignment, served from a pool reserved at
  boot (design 04), before slice 4b. Slices 2b and 3 are in progress.

- 2026-12-21, late: **slice 2b is merged (b1cb1cb2): programs in their existing form run on Athanor.** A PIE on the floor and its libc is loaded
  by `Program.load` (`user/lib/loader`), with the libraries it needs from bootfs's `lib/` (D124), bound before it runs; the `td_*` names stay.
  `kernel-athanor/programs.cmake` adds such programs with `croi_user_program`, not `build-user.sh`. New ctest `athanor-uefi-boot-floor`:
  floor-hello, linked-test, and the Floor, FloorReview, Futex, Time and Libc suites; it, boot, persist, apps, router and install pass on
  both arches at 7d7288ec. Not tried yet: such a program using Sys, IPC or FDIO, and tier 1's C++ and Swift programs.
  Refused with an error for now: thread affinity, `getrusage`, `PROT_NONE`.
  Open: each process gets its own copy of a library's text; AVX is off on amd64, below D52's baseline; tier 1 Swift's executor needs a
  replacement for the ports it used; the floor's stdio still speaks Croi's rings and is out of the build.

- 2026-12-21, later: **contiguous Memory is merged, and an arm64 program's trap no longer turns the machine off.** `mem_create` flag bit 4, with
  the Stream it is for and an alignment, from a buddy pool set aside at boot (1/32 of RAM, at most 32 MiB); `PinnedMemory` uses it and its
  search for a run is gone. On arm64 any exception of a program that isn't a call or an abort is its thread's fault, as on amd64.
  At cb2b463e: 11 boots an arch, AthanorCoreTests 222, and the board (pool of 8192 frames, both NICs, both disks read only,
  conformance 131, smpstress 67).
  Open: on arm64 the RAM below 4 GiB isn't in the frame table (the board: 26,608 of 30,470 MiB), so the pool lies above 4 GiB, out of reach
  of a device with 32-bit addresses; a new amd64 thread's x87 control word is 0, not 0x37f (by reading, not yet reproduced). Both being fixed.
  Decided by the owner: the loader makes one executable Memory a library and shares it among the processes it starts (no execute right on
  the bootfs image: that would be a second way to mint one, and wouldn't serve a volume); the amd64 kernel saves AVX state (xsaveopt or xsave,
  XCR0 = 7), so programs go back to D52's baseline. Both in progress.

- 2026-12-21, 21:00: **shared library code is merged (4443bd90).** The launcher keeps one sealed executable Memory an object
  (`user/lib/loader/SharedCode.swift`) and maps it into each PIE it starts, read-only data straight from the boot image; the floor boot
  checks it with two processes over the same libraries. An extra process of the test program saves 57 frames. Only PIEs gain, so the desktop does
  as its programs move to `programs.cmake`. A domain holds 248 mappings and an object takes about four: a 54-object Kit app fits with
  little to spare.

- 2026-12-21, 21:30: **all RAM below 512 GiB is used, and amd64 threads start with the ABI's x87 state (efe6e340).** The direct map is one walk for
  both arches (`kernel/core/DirectMap.swift`), mapping each range exactly, down to 4 KiB, and a boot prints `RAM LEFT OUT` for any free
  range it doesn't hold. arm64 QEMU: 1,046,397 frames, from 259,412; the board: 7,284,670, from 6,811,520, its pool at 0x86000000.
  New amd64 threads had x87 control word 0 (reproduced: a long double sum lost its low bits); `fptest` in the floor boot checks it.
  The board found two faults QEMU can't show, both fixed: the start-up tests' window at 128 GiB was a global mapping, so a core ran the last
  test's code in a program's domain (it is nG now); and the loader's fixed place for bootfs is sometimes the firmware's (any free pages now).
  Tests at efe6e340: seven boots an arch, and the board (conformance 131, smpstress 67, both NICs, both disks read only).
  Open: 2 GiB of the board's RAM is at 512 GiB, past the direct map's reach; arm64's address space ids weren't used again (fixed 2026-12-22,
  below); audio DMA from the low pool isn't tried (the notebook has HDA failing at 0x95xxxxxx).

- 2026-12-21, 22:00: **slice 3 is merged (722f3c6a), and the full suite is green on it: arm64 27 of 27, amd64 25 of 25; the board passes.**
  `system/node` and `system/fdio` run on Athanor's IPC in place, and `kernel-athanor/user/{node,fdio}` are gone (118 files, +2692 -4650).
  A client attaches at its first call; a dispatcher's connections are badges on one endpoint; mounts keep a copy of their capability and
  reconnect after a restart; Node's bulk rings are one Memory with two bells. Eight one-way methods were read for reliance on queueing: one
  needed a change (Radharc tells the chooser from a thread of its own).
  Slice 4 is started: 4a, the launcher, and 4c, the network; 4b, block drivers, and 4d, devmgr, follow 4a.
  Stdio (Fable): D46's rings, a Signal a process and a Doorbell a descriptor, passed at startup, with no kernel change; asked of the
  owner: whether writing to a pipe whose reader has gone ends the program.

- 2026-12-22, 00:10: **slice 4a, the launcher, is merged with the kernel branch (4343a4df); 4c, the network, is done on its branch.**
  - **A lost shared page, fixed (a97f3612).** A Memory's page index had no lock. Two domains that first touched one page at once each filled
    it, and one kept a frame the object no longer named, so its writes never reached the other side. It showed as a watch that heard nothing
    (nodeget, exit 64) in 1 boot in 8 or so on a loaded machine. Any shared memory could meet it, on both arches.
  - **Clock rates on amd64, fixed (219e31b2).** The loader's and the kernel's calibrations counted a pause of the host as time: rates up to 6.5
    times too high, and a panic in `armTimer`.
  - **Memory a program gives is checked before it is mapped (039ba518)**: `Memory.map(shared:)` refuses a resizable, paged or short one.
  - **arm64's address space ids are used again**, and an ended domain's or thread's slot goes with its last handle: 1100 domains one after
    another on each arch, with the arenas as before. At most 511 domains at once.
  - **AVX on amd64**: its state is kept over a switch (xsaveopt or xsave, XCR0 = 7). Not yet run on hardware.
  - **4a**: `system/launch` starts each service as a domain, from one manifest format; `kernel-athanor/user/programs/launcher` is deleted. Not on
    Athanor yet: apps on the volume, `install`, `hot`, push, `memory`. It supervises 62 services at most.
  - Two RESIZEs of one Memory at once could free a page a fault had just mapped (read, not reproduced; fixed in c80bfbaa).

- 2026-12-22, 00:45: **4343a4df is accepted.** The full suite passes (27 of 27 on arm64, 25 of 25 on amd64), and so does the Orange Pi run:
  conformance 131 of 131, smpstress 80 of 80 with 1100 domains and threads one after another and the arenas as before, both NVMe controllers read
  only, both RTL8126 chips, and a reboot by `system/launch`'s launcher. Slices 4b (disk drivers) and 4d (devmgr) started from it.
  - Open: on the board `taisced` picks a volume or an empty `taisce` partition on a real disk and tries to write its boot count. The read-only
    rule in blkd and the NVMe driver refuses it, and it exits with 0xf000. It must pass over a read-only disk; 4b has it.

- 2026-12-22, 01:20: **slice 4c, the network, is merged and accepted (8d32eca0).** virtio-net, rge and services/net run on Athanor as PIEs on
  the floor, with Sys, IPC and Node there too (`croi_user_program(... PIE SYS IPC ...)`). Both suites pass: 28 of 28 on arm64, 26 of 26 on amd64,
  with a new boot, `athanor-uefi-boot-net`: DHCP, and TCP both ways, 20,000 lines each way compared byte for byte.
  - **On the Orange Pi** rge brought up the RTL8126 at 61:0.0 (1000 Mb/s, MSI-X) and `net` got its address, router and name servers by DHCP.
    TCP over the real card and its speed are not tested yet.
  - Manifests have one spelling, `etc/manifests/NAME.manifest`.
  - Open: a connection from `accept` can't be half-closed through its `ctl`, which is the listener's (the owner's to decide). rge takes its
    chip's bus place as an argument until 4d starts one driver a device.

- 2026-12-22, 02:00: **a round of kernel races, fixed and accepted (c80bfbaa)**: both suites (28 of 28, 26 of 26) and the Orange Pi pass.
  - Resizes of one Memory run one at a time (`ATH_BUSY` for a second), and a page is compared with the size under the lock it is used under.
  - The kernel copies to and from a domain's memory under that domain's lock. Before, an unmap on another core could free the frame in the
    middle of a copy, on arm64. Found by reading; a host test fails without the fix.
  - A domain is told from a later one with the same index when the kernel asks whether it is its own pager.

- 2026-12-22, 02:20: **the rest of the kernel audit, fixed and accepted (5220205e)**: both suites (28 of 28, 26 of 26) and the Orange Pi pass.
  - Whoever takes a blocked thread out of its wait owes it the wake, and a kill leaves such a thread alone, so a domain's record outlives a
    message still being copied into it. A second reply with one token is `ATH_REVOKED`. Cost: two uncontended lock takes a call, not timed yet.
  - An unmap, a protect, a shrink and a reap look at the pages that are there and give the lock back every 64 pages or 2048 looks.
  - A reap takes down any depth of domains without recursion (it stopped at 8). The sampler's start and stop take a lock. Attaching a hole of
    a paged memory to a stream is refused.
  - For the owner: `domain_info` says dead at the reap's first step, so a service can be restarted before the old one's memory and handles
    are back. Recommended (Fable agrees): dying until the reap is done, as design 01 section 6 promises.
  - Open: an eager vm_map fills all its pages in one hold of the lock.

- 2026-12-22, 02:35: **stale instructions on arm64, fixed and accepted (51a38625)**: both suites and the Orange Pi pass.
  - `vm_protect` to execute, and a page first touched through an executable mapping, did not sync the instruction cache, so a program that wrote
    code could run what was there before. The kernel now syncs just before a page becomes executable. User mode can't do it itself.
  - Open: no test shows the old fault on hardware yet (QEMU can't); the sync drops the whole instruction cache on every core for each page.

- 2026-12-22, 03:10: **slice 4d, the device manager, is merged and accepted (897c5209).** devmgr runs in place on Athanor. It holds the root
  lease, which userboot gives the launcher and the launcher gives it, and starts one driver process a device by `driver.manifest`: virtio-input,
  virtio-console (new), virtio-blk, nvme, virtio-net, rge. kbdfs and mouse are ported and Radharc reads its keys and pointer from them. The
  launcher keeps four Traps (reset, power off, warm boot, sampler) and no lease. `rgeprobe` and rge's place argument are gone.
  - amd64 passes 27 of 27. arm64 passed 28 of 29: `athanor-uefi-boot-apps` failed one check once ("About VectraOS: raised to the top"), then
    passed 12 of 12 beside 12 of 12 on 51a38625. Noted as rare, not chased.
  - **On the Orange Pi**: four devices bound, `net/ether0` the cabled port (61:0.0) with its address by DHCP, the 1 TB NVMe disk `sdN1`, both
    disks read only, a quiesce and a reboot.
  - Found in review: PCI functions were sorted by bus, which swapped both pairs' names on the board. They now come in the MCFG's order, as under
    Croi.
  - `system/node`: a request at a mount's own root reached an empty node, and each forwarded batch leaked a thread handle. Both fixed.
  - Gaps: an ACPI device a driver claims is refused (no lease on platform DMA); no IOMMU object, so if devmgr dies its devices can still write
    memory; a reboot with devmgr dead is by design possible but untested. `taisced` still ends with 0xf000 on the board until 4b.
  - 4b is done as separate drivers on its branch (7486e194) and is next: one process a disk, merged over 4d. No image but a QEMU test's has an
    NVMe driver that writes, so a system on an NVMe disk has no `/data` on Athanor yet.

- 2026-12-22, 04:00: **slice 4b, the disk drivers, is merged and accepted (859cb020); slice 4 is complete.** `virtio-blk` and `nvme` are the
  system's own drivers, one process a disk under devmgr, in place of blkd, blkprobe and nvmeprobe. 31 of 31 on arm64, 29 of 29 on amd64, and
  the Orange Pi: both NVMe disks read only, `sdN0` and `sdN1` as under Croi, and `taisced` passes over both and ends with 0.
  - No image's nvme driver writes a disk. The build that may write QEMU's scratch disk is in the `scratch` test image alone, and configure fails
    if it is in another. So an NVMe disk can't hold `/data` or be installed to on Athanor until that is lifted (the owner's to decide).
  - A disk's client (`SdFile`) opens its file again on the driver that takes a dead one's place, and asks again. A virtio disk's driver killed
    with requests in flight, and every virtio driver killed under fatfs and `/data`, are tested; nvme's only with files held open.
  - New in public: sd(3)'s `ctl` says `readonly 0|1` (missing: read only); `Endpoint.call` takes a `deadline`, `IPCClientConnection` a `timeout`.
  - Not done: sdhci, which needs a lease on a platform device.
  - Next: the stale-instruction check and call timings on the board (images held until they can't hang it), then stdio, which waits for the
    owner on writes to a pipe with no reader.

- 2026-12-22, 04:20: **the stale-instruction fix is proven on the Orange Pi, and the first call timings are in** (merged and
  accepted as 6bfbd5dc: 31 of 31, 29 of 29, and the Orange Pi with smpstress 88 of 88).
  - smpstress writes code again 600 times while 12 cores run it. The kernel passes 88 of 88. A control kernel without the sync fails all three
    checks, with more than 100,000 old answers in each. The Sky1's CTR_EL0 has no DIC: its cores need the invalidation.
  - callbench times the kernel's calls, 51a38625 against 722f3c6a (before the lock and wake rounds), two runs each. On an A720: an empty call
    177 to 185 ns; a call and reply between two domains on one core 2.81 to 2.94 us (+5%); a signal round trip there 3.74 to 3.78 us.
  - The figures after its cross-core step can't be compared yet: the measuring thread probably woke on an A520 in three of the four runs. In the
    runs that look alike, the instruction cache sync is what costs: `vm_protect` of 16 executable pages went from about 6.8 to 25.7 us, and
    mapping and first running 16 pages from about 35 to 90 us. It drops the whole cache on every core once a page. Being fixed.

- 2026-12-22, 05:40: **the owner decided the three open points**, and `accept` is merged (ddf9d231: 31 of 31, 29 of 29, the Orange Pi).
  - `accept` (dial(2)) returns the connection's own `ctl`, so a server can end what it sends and read on.
  - `domain_info` says dying until a domain's reap is done (the kernel agent, next).
  - A write to a pipe whose reader has gone does what Plan 9 does: the note `sys: write on closed pipe`, which ends a program that has no note
    handler, with that text as its status. A handler that takes the note is the only opt-out, and the write then fails. Part of stdio, which is
    started on branch `athanor-stdio`: the floor and Sys steps are committed (1b61d450), FDIO and rc are next.

- 2026-12-22, 06:30: **the cheaper instruction cache sync, judged on the Orange Pi** (0c50b971 on `athanor-contig`; it merges after a clean run
  of both suites). A hold of `vm_protect` cleans its pages, invalidates once and only then makes the first executable; one page is invalidated by
  address where every core's cache is PIPT. The board: smpstress 88 of 88; the control kernel, with no sync, fails its three `code` checks.
  - Timings, two runs each, 722f3c6a (which did not sync, so ran stale code) against 0c50b971, all on an A720: first run of an executable page
    0.36 to 1.92 us; `vm_protect` of 16 executable pages 5.7 to 6.4 and 6.6 us (it was 25.7 with a sync a page); mapping 16 executable pages
    7.0 to 1.4 us.
  - **A call and reply on one core costs more than at 722f3c6a: 2.80 to 3.04 and 3.08 us** (9%); a thread switch 0.98 to 1.01 us. That covers
    everything merged since, and isn't explained yet.
  - callbench's figures now each come from one kind of core, and its runs agree.
  - The arm64 timer is set by absolute count: by CNTV_TVAL (32 bits signed) any time more than 2.1 s away was already past on the board's 1 GHz
    counter, and the core took the interrupt over and over.
- 2026-12-22, 06:15: Homebrew's QEMU 11.2 ships no `edk2-i386-vars.fd`, so no amd64 boot started; configuring makes an empty store (4bf001c1 on
  `athanor`, d287ac1c on main).

- 2026-12-22, 06:45: **stdio is merged** (04026059: 32 of 32, 30 of 30, the Orange Pi). A program has inherited descriptors, D46's rings on Signals
  and Doorbells, with no kernel change. The system's own rc runs scripts with redirections, pipelines, here documents and backquotes
  (`athanor-uefi-boot-stdio`), and FDIO's C names work over them.
  - A write to a pipe whose reader has gone raises `sys: write on closed pipe` in the program that writes, C or Swift: it ends with that status
    unless its handler takes the note, and then the write fails.
  - Against the design: a write asks the kernel once whether the reader has gone; rc's own pipes are a queue inside rc.
  - Accepted by the owner, on `athanor-stdio`: a child whose 1 and 2 are one stream gets no 2, so `>[2=1]` keeps the order as Plan 9 does; and a
    pipeline's builtin stages run beside their reader, their output bounded. `vx rc-oracle` is owed on Linux, since the interpreter changed.
  - For slice 5: linkd and the images still use the stand-in rc; the real rc's terminal path is untested; rc starts programs from the boot image
    only; `posix_spawn` and `waitpid` still call Croi; notes between processes (`rfork s`, an interrupt) don't exist.

- 2026-12-22, 07:35: **the two rc changes are merged** (c494f558: 32 of 32, 30 of 30). A child whose 1 and 2 are one stream gets one ring, so
  `>[2=1]` keeps its order; a pipeline's builtin stages run beside their readers, their output bounded. `vx rc-oracle` on Linux: 150 of 155 cases
  agree with 9front's rc, and the other 5 are known artefacts of Linux.
  - To fix before slice 5: a program learns its directory from the shared `/env/PWD` after it starts, so two started close together from different
    directories can take each other's.
  - "Dying until reaped" (6842938b on `athanor-contig`) isn't merged: its new check that a dead domain's memory is back failed in two arm64 boots.

- 2026-12-22, 08:25: **"dying until reaped" passes both suites and hung the Orange Pi** (7a8d6251: silent after hwprobe, no report), so neither it nor
  the cache and timer fixes on the same branch are merged. The failing smpstress check of 07:35 was the check's own race, fixed.
  - A program's directory is a path in its startup block, its parent's by default, and `/env/PWD` is gone (D81; ad3c8f6c on `athanor-stdio`: 32 of
    32, 30 of 30; passed on the Orange Pi at 08:37 and merged).
  - A same-core call's 265 ns since 722f3c6a: about 65 are the timer's (two arms a trip, each converting the time twice); the rest is in the call
    path, which gained six lock takes. Four bench images wait to split it.

- 2026-12-22, 08:37: the Orange Pi hung a second time, but in FreeBSD's restart: the console has no byte after it, not even the firmware's first
  line, so no kernel of ours ran. The call-cost images wait for a power cycle.

- 2026-12-22, 10:00: the Orange Pi ran 7a8d6251 six times and 0c50b971 three times to smpstress's end, with a kernel that reports a hang and resets: none
  hung. The hang of 08:11 is unexplained and noted as rare. Lockup detection doesn't see a core that is reaping a domain; to be fixed.
  - The same-core call's loss is explained: 2799 ns at 722f3c6a, 3082 now, 2783 with three additions taken out. The timer's arm costs about 140, the
    call lock about 124 (one run), the domain lock around each copy 16 to 64. The timer's part is waste and will go; both locks close races and stay.
  - After 17 runs the board went back to FreeBSD at 09:40 and was off the network until a new boot at about 10:05.

- 2026-12-22, 10:31: **the kernel branch is merged** (`athanor` = b65d3dd4): "dying until reaped", the instruction cache sync a hold at a time, arm64's timers
  over 2.1 s, a timer set straight to its deadline's count (never early; amd64 rounded down), and lockup detection that sees a reap with no new step for
  5 s. 32 of 32, 30 of 30, and the normal run on the Orange Pi (conformance 131 of 131, smpstress 90 of 90).
  - A same-core call is 2883 ns on the board (one run; 3082 before, 2799 at 722f3c6a).
  - LSE atomics: Croi's kernel had none either. It was built for plain Armv8.0 (LL/SC), its programs for D53's baseline, and its loader refuses a CPU
    without LSE. Athanor's kernel is the same today. A pair of images will say what LSE gains.
  - Not covered: core 0 refreshes no watchdog while it reaps, so a reap of about 30 s there resets the board, without a report.

- 2026-12-22, 10:37: **the hang of 08:11 came back**, at the same place (after hwprobe, before conformance's line), on b65d3dd4 built with LSE; the board reset
  itself at the 120 s limit. The new lockup detection reported nothing, so a stuck reap on cores 1 to 11 is unlikely. It is being chased. `athanor` must
  be taken to have it: the first hang was on 7a8d6251, which is merged.

- 2026-12-22, 10:47: **LSE measured on the Orange Pi, and left off for now** (b65d3dd4, ns, means; LL/SC four runs, the others two each).

  | Build | call, one core | call, two cores | signal, one core | signal, two cores | thread switch |
  |---|---|---|---|---|---|
  | LL/SC, as today and as Croi's kernel | 2842 | 5349 | 3706 | 5308 | 937 |
  | LSE | 2761 | 5400 | 3586 | 5808 | 900 |
  | LSE and LDAPR (D53's whole baseline) | 2792 | 5880 | 3553 | 5822 | 900 |

  - LSE gains 3% to 4% on one core and loses 9% on a signal between two. LDAPR adds 9% to a call between cores and gains nothing clear.
  - Not measured: many cores on one lock, where the workspace's Q16 found the slowest core 4 to 5 times better off with LSE. To be measured before
    deciding. No planned arm64 board lacks LSE; the owner has no Raspberry Pi and plans none.

- 2026-12-22, 11:03: **the hang after hwprobe is explained: it is conformance's own.** `everyCore()` started a spinner for each core that had run a
  thread, its own core among them; once its main thread slept, that core could be left with nothing to run, and the spinners waited for it for ever. The
  board showed it in one run of four ("it waits for cores 0x800 of the judged 0x8ff": core 11, of 9 judged). Fixed by a spinner for every core.
  - Found beside it: Athanor lacked barriers Croi has after an interrupt's acknowledge and before `wfi`. Added.
- 2026-12-22: **the owner's order for the rest: make it work, then fast, then maintainable.** No timing budgets, benches or speed work until the
  migration closes; ideas for speed are noted here: LSE, the kick at each slice's end that wakes an idle core for nothing, the call path's locks.

- 2026-12-22, 11:20: `athanor` = 5f18708e (conformance's fix, the barriers; amd64 30 of 30; arm64 31 of 32, `athanor-uefi-boot-notes` failing once
  and passing 3 of 3 alone, a race in the test; passed on the Orange Pi). **Slice 5, the program swaps, has started** in four streams:
  - shell: rc, the commands, notes between processes, `posix_spawn`, console, vt, plumber, then terminal
  - desktop: Radharc composing in software, `ui/kit`'s own platform layer, the shell apps
  - files: `services/fs`, fatfs, bootfs, install and update. The disks' `writable:` rule stays, and the board's NVMe disks are not written
  - kernel, then link: three GIC faults found against Croi (erratum 2941627's workaround, the wait after masking a line, a level line that could count
    twice), then `services/cpu`, 9gate, swarm, crashd, proc, ndb and trace

- 2026-12-22, 12:15: `athanor` = e6784274, three faults in arm64's interrupts against Croi's: masking a wired line waits until the distributor has taken it;
  a wired interrupt is masked before it is ended, so a level can't be counted twice; and GIC-700 erratum 2941627's workaround. arm64 32 of 32; amd64 26
  of 30 with the Mac overloaded, the other four (warm, install, install-slots, import) passing alone; passed on the Orange Pi. Nothing provokes the
  erratum itself, in QEMU or in this run.

- 2026-12-22, 13:35: **decided (the owner, taking Fable's and the porting agent's recommendation): the launcher keeps crash records, serves `/proc` and
  does the tracing**, with crashd's and proc's own libraries inside it and the same files, since it holds the handles these need already; crashd and
  proc go as programs.
  - A program another program starts gives the launcher its faults and a handle to its domain. Until now only services had crash records.
  - Not there for now: a crashed program held for a debugger, repeated crashes merged, notices of crashes, CPU and memory a program, the kernel's
    trace categories. Each can come back later.
  - Slice 5 so far, on its branches and not merged: services/cpu in linkd's place, with cs, dns, factotum, 9gate and swarm; the real rc and commands;
    services/fs in taisced's place.

- 2026-12-22, 14:25: **decided (the owner): `posix_spawn` works only in a program whose manifest says `programs`**; any other gets EPERM. The right to make
  code runnable stays with few programs. The launcher may start programs on request for everyone later. `spawn-test` is started by the launcher, and
  through rc it checks the refusal.
  - The shell stream's first set (the real rc, the commands, notes that end what rc runs): 32 of 32, 30 of 30 on its branch; `vx rc-oracle` as before,
    150 of 155 with 5 of Linux's. Being tested with the interrupt fixes.
  - The files stream's first set (`services/fs`, fatfs, bootfs): amd64 32 of 32, arm64 33 of 34. The key-repeat check failed once and passed four times
    alone; not explained. A volume Croi made is still to be mounted, and install and update are still the stand-ins.

- 2026-12-22, 14:35: **decided (the owner): a view's token is a page of its own.** As ported, the token was the view's input memory, so a program that
  embedded a view could read its keys and pointer. `viewToken()` gives a read-only page that only names the view (D107 amended; the interface's
  baseline recorded again, once, at version 18, since `openView` changes in the port in any case).
  - The desktop stream's first set: the real Radharc on its CPU composer, the SDK, Kit, about, preferences, inspector, guide, notices, deskbar and
    tracker; amd64 30 of 30, arm64 31 of 32 (ringtest's own race, fixed since). Not run on the board yet.
  - The link stream's first set (services/cpu for linkd, cs, dns, factotum, 9gate, swarm): 33 of 33, 31 of 31.

- 2026-12-22, 15:42: **slice 5's first two streams are on `athanor` (8c78ac04)**, one after the other, each with both suites and a normal board run.
  - The shell (cd98a0b5): the real rc and commands; 32 of 32, 30 of 30, `vx rc-oracle` 150 of 155 with Linux's 5.
  - The link (8c78ac04): `services/cpu` for linkd, cs, dns, factotum, 9gate and swarm; 33 of 33, 31 of 31. On the board `cpu -L` only finds no serial
    device; `cpu -R` over the real network card is still to be tried there.
  - Files and desktop come next, in that order.

- 2026-12-22, 16:35: **decided (the owner): audio's lease clock carries a counter's page and its Signal**, the page read-only, and the lease interface is
  recorded again. **Audio is ported in QEMU first.** The Sky1's HDA isn't coherent: it needs uncached contiguous memory (design 04 section 5, not built)
  and a window with a bus offset for a platform device (new). So do the GPU, VPU, NPU, SD and some USB drivers there (the uncached memory). That kernel change
  comes before the first board driver that needs it, and its interface goes to the owner first.
  - The mixer's deadline (`profile`) has no equivalent on Athanor yet: for the speed pass.
  - The desktop stream (cc242fb8) has the view token and the desktop's own suites; its full suites are running.

- 2026-12-22, 17:40: **the desktop is on `athanor` (3c5440ea)**: the real Radharc, SDK, Kit, seven apps, the view token, and the desktop's own suites;
  40 of 40, 38 of 38, and a normal board run, Radharc at 1920x1080 on the boot framebuffer.
  - Its first full run froze once, "devmgr is starting: still waiting for it to answer": a timer already due ended a service's dispatcher. Fixed.
  - The files stream (6660df49) passed 35 of 35 and 33 of 33 with the real install and update, and a volume Croi made opens on both. It is merged with
    the desktop in `athanor-desktop` and goes in next. Tracker's suite waits for that.

- 2026-12-22, 18:25: **files are on `athanor` (2267782b)**, with the desktop on top of them: services/fs, fatfs, bootfs, the real install and update, and
  Tracker whole (Find, live queries, the file chooser). 43 of 43, 41 of 41, and a normal board run: both NVMe disks read-only, the Taisce partition on the
  Samsung passed over for that, no volume served. All four streams' first sets are in.
  - Still going: the shell's second set (console, vt, plumber, `posix_spawn`, then terminal), the launcher's crash records and `/proc`, apps from the volume
    and a locked volume at launch, then audio.

- 2026-12-22, 19:30: **audio is ported** (virtio-snd, hda, the service; 600d0b82): its boots pass on both arches, full suites running. **What is left before
  the exit test is listed in §12.11.**

- 2026-12-22, 19:55: **decided (the owner): memory types.** A type is the object's, fixed at creation, never a mapping's. `lease` WINDOW takes a type (Device,
  WriteCombine, Cached) and may divide a Window, whose maker can destroy the part; `mem_create` gets Uncached, for a Stream's holder; `lease` op 20 REACH gives a
  Stream the range its device can address, and the offset. The GPU's `addSync` carries a counter's page and Signal, two baselines recorded again. Design 04's
  invariant 3 allows a dormant cached alias in the direct map; 05 and D182 change with it. About 300 lines of kernel, 350 of tests, 250 of userland.
- 2026-12-22, 19:55: **decided (the owner): Athanor goes to main only once GPU graphics and the board's sound work on it.** The exit test alone isn't enough.
  - Audio is on `athanor` (d8728bb3): 47 of 47, 45 of 45. The board has only shown that Radharc starts: its image reboots before the desktop's checks run, and
    the first one it reached (a window's first configure) failed. Being looked into; the image is to wait for them.

- 2026-12-22, 20:20: **decided (the owner): platform devices.** No ABI change. devmgr gives one a Stream only if its record says its reach (`dma-window`,
  `dma-bits` or `own-mmu`). A crashed driver's memory is held by the Stream's own lease, which devmgr severs only after it has reset the device; one with no
  reset (linlon, perhaps zhouyi) is released by its next instance's ready answer. devmgr's own death still frees everything with devices live: accepted
  until the kernel has quarantine (design 05 section 5).
- 2026-12-22, 20:20: **decided (the owner): rc may let the boot image's `bin/vt` start programs**, as it does `bin/rc`; nothing else.
  - The shell stream's second set (plumber, `posix_spawn`, console, terminal; 1b6e24c7) passes its boots on both arches and is being merged. The launcher keeps
    the crash records of every program (4217767b), full suites running.

- 2026-12-22, 21:51: **`athanor` is at 7595c6ba**: the launcher keeps every program's crash records and serves `/proc`, trace sessions are back, apps start from
  the volume (only files marked `Program:Executable`), and a locked encrypted volume holds up no launch: what mounts it starts, and waits at its first use.
  52 of 52, 49 of 50 (`-apps` failed two checks once, a lost click, and passed three times alone), and a normal board run.
  - Found on the way: every `while` in rc looped for ever, because its `==` on two commands compared their text, and Embedded Swift prints every value without a
    `description` as the same placeholder. (Not a miscompile, as first thought: synthesized `==` is sound.) No other `==` did so; messages that lost their
    text are mended, and the build is to refuse a tier 0 program that holds the placeholder. virtio-input lost keys when its queue of 64 filled: fixed on the shell's branch.
  - The board's desktop check that failed assumed a scale of 100%; Radharc uses 150% at 1920x1080. The board's image is to run the desktop's checks to their end.
  - Next: the shell's second set, the desktop's exit gaps, then the four kernel commits for memory types.

- 2026-12-22, 22:35: **the kernel's memory types boot on both arches** (athanor-contig 37de29bf): WINDOW with a type and a Window parent, Uncached memory, REACH, and
  a window's page refused as a call's buffer; 274 host tests. Design 04 and 05 are written, to be committed when the code is on `athanor`. The board's RAM starts
  at 0x80000000, so the NPU's driver sets its base there (`dma-window 0x80000000 0x80000000 0x0` in place of `dma-bits 31`).
  - The shell's second set, with `/proc` in terminal windows and vt, is in its full suites (502e29eb).

- 2026-12-23, 00:15: `athanor` is a1fae484 (the shell's second set, passed on the board). **`athanor-next` (b746b3c7) passes 54 of 54 and 51 of 51** with the
  kernel's memory types, platform devices, the desktop's checks run to their end on a board, and the entry, install and disk suites' gaps closed. Its board
  run waits: the board hung between boots after 22:16 and needs a power cycle. An image that plays a tone through the Sky1's HDA is ready too.
  - All host tests pass at a1fae484: 4316 tests. The waiver of 2026-12-19 isn't needed any more.
  - virtio-gpu draws in 2D on both arches (`-display`); 3D compiles. No Sky1 device needs a power domain through TF-A, so no Trap for it.
  - `vx boot ARCH` starts the Athanor desktop. Two cpu sessions at once fail about 3 times in 10: being measured.
  - Open for the owner: whether bootfs may make the image's libraries runnable, for `dlopen` (recommended, as on Croi).

- 2026-12-23, 01:15: the next round (ec395813: `vx boot`, the cpu suite, the kernel's and the files stream's exit gaps) is in its full suites. Two cpu sessions at
  once failed because a session's idle 9P threads outlived it by 2 s and used up the server's 248 mappings: they end with it now, and the limit stays.
  **The plan for deleting Croi's kernel is in §12.12**; it is not started, and its questions are the owner's.

- 2026-12-23, 01:25: **Athanor draws in 3D.** loinnir-test through Venus on brimstone's AMD iGPU (RADV RAPHAEL_MENDOCINO), amd64 and arm64 alike (athanor-desktop
  0712fb5a): the triangles, the texture, the timeline, depth, stencil, multisampling and integer targets are right to the pixel, 44 checks; then "packed formats"
  loses the device, on both. Being looked into.
  - `athanor-next` ec395813 passes 56 of 56 and 53 of 53; its board run waits for the power cycle.
  - Open for the owner: bootfs making the image's libraries runnable (`dlopen`); whether "refused, nothing leaked" is enough when memory runs out, with a kernel
    log line and a crash record that name it; and Radharc asking for an encrypted volume's passphrase on a desktop.
  - Deferred to the speed pass: trace events recorded by the kernel (Trap function 4 would take a set of categories).

- 2026-12-23, 02:50: `athanor-next` 4f38c11c passes 58 of 58 and 54 of 54, in 7 to 8 minutes an arch on a busy Mac (13 before: no firmware wait, no kernel probes in
  every image); its board image is staged. The next one (ca009052: ramdisk, edu, drive, sdhci) has one failure, edu on arm64.
  - **Venus: 85 checks right on amd64 and 87 on arm64, no device lost.** The loss was a client's 248 mappings, reported wrongly. compose-test is next.
  - **A race in the reap, found by a model and never seen in a boot:** whoever watched a killed domain could be told of its end before its exit code was stored.
    Mended. Four models now run as host tests over the kernel's own files or its steps.
  - Every device is told to stop before a reset, a power-off or a warm boot, and drivers get their firmware files: what Mali needs before it boots its own.
  - Open for the owner, all recommended: GPU buffers in chunks and a domain's mappings sorted with a limit near 2000 (Radharc on the GPU holds some 16 to 22
    windows at 248); bootfs making the image's libraries runnable; a kernel line and a crash record that name a frame that couldn't be found; Radharc asking for
    a volume's passphrase; Trap function 5 to set UTC, for the time service.

- 2026-12-23, 03:50: **the GPU stack works on Athanor through Venus, on both arches** (athanor-desktop 6c91986e, brimstone's AMD iGPU): loinnir-test passes its 87
  checks and compose-test its 21, "radharc: composing on AMD Ryzen 7 9700X ... (vulkan)": Radharc composes a desk with a Loinnir window on it, and the
  pixels read back are right. The desktop's image composes on a GPU where one renders, else on the CPU, with one line that says so.
  - `athanor-next` e27db6c3 has USB (xhci: sticks, keyboards, mice) and passes 56 of 56 and 59 of 60; `-platform` failed once under load (a crashed driver's
    next host never answered) and passes alone: being looked into.
  - Measured, not read: a CPU-drawn window costs Radharc about 5 mappings, so the 248 holds about 40 of them, 20 with the GPU renderer, 15 to 19 GPU-drawn.
  - Four board images wait for the power cycle: the desktop's checks, the tone, USB, and the GPU's identification.

- 2026-12-23, 04:52: **the board: sound, USB and the desktop.** Three runs on the Orange Pi 6 Plus after its power cycle.
  - **The owner heard the tone** (97e394c8): Athanor powers the Sky1's audio block up, gives its HDA uncached memory through the carve-out, and plays.
  - **USB** (5005db92): ten xHCI controllers, ready, no transfer errors; the keyboard and the mouse plugged in are recognised. No key was pressed.
  - **The desktop's checks to their end** (4f38c11c): 158 of the 159 that can run there; the one that failed asks the launcher's status once, just after a service
    restarted. The NVMe disks were read only and left alone.
  - Of what the switch to main waits for, the board's sound works; its GPU is next.

- 2026-12-23, 05:00: **decided (the owner), five things.**
  1. **A domain's mappings go from 248 to about 2000**, sorted in chunks, and GPU buffers are placed in shared chunks (Venus's `map` answers chunk and offset,
     recorded again; Mali pools in its client library; what is presented keeps a Memory of its own).
  2. **bootfs may make the image's `lib/` files runnable**, and nothing else, for `dlopen`; hot reload the same way from the launcher.
  3. **When memory runs out, refusing is enough for the exit test**, with a kernel line and a fault kind of its own that name it.
  4. **Radharc asks for an encrypted volume's passphrase** on a desktop; the screen counts as locked until then.
  5. **Trap function 5, SET_UTC**, for a service whose manifest says `clock`.

- 2026-12-23, 05:04: **the board's GPU computes under Athanor.** On the Orange Pi 6 Plus, with the owner there (athanor-desktop 0c4b3f25): the Mali-G720 powered up, its firmware
  booted (interface 3.13.0, 28 ms, ping answered), an empty job and a stream done, and a compute job whose 64 words read back right; then the MCU halted, disabled
  and the GPU reset before the machine rebooted. The run before it had only read what the GPU is (10 cores, GPU_ID 0xc8700008).
  - gl-test passes its 10 checks through Venus (EGL and GLES on full Swift, arm64). compose-test's GPU frame differs from the CPU's in 2 pixels of 2073600.
  - Next on the board: Loinnir's drawing tests, then Radharc composing on the Mali.

- 2026-12-23, 05:20: **`athanor` is cbcf7278: 62 of 62, 58 of 58, every check clean, and a board run with nothing failed**: 159 desktop checks passed, 75 skipped for
  want of keys, a pointer and a volume. In it: USB, the GPU stack through Venus, tier 1 up to gl-test, devices stopped before a reset, the wait set's, the
  lease end's and the reap's races mended, and suites of 10 to 12 minutes an arch under load. Design 04 and 05 are committed.

- 2026-12-23, 05:40: **decided (the owner): on the board Athanor takes over Croi's volume**, the 64 GiB Taisce partition on the Samsung, and nothing else on either
  NVMe disk is ever written. **Croi and Athanor aren't run side by side there: speed is judged against the benches already collected**
  (`bench/history/sky1.tsv`, 2026-12-06 and 12-08).
  - The driver will allow writes to that partition alone, by its unique GUID; QEMU first, the board only after the owner's word.

- 2026-12-23, 05:45: **the board's GPU draws under Athanor.** loinnir-test on the Mali-G720 (athanor-desktop f22b6f60): 149 checks right, no device lost, the caches and the
  uncached memory exact 32 times over, imports and presents exact; halted before the reboot. Five cases ran out of buffers: a Stream holds at most 160
  attachments, and all of the GPU's contexts share one.
  - **Decided (the owner): a Stream's attachments go from 160 to 2048**, as a domain's mappings went from 248 to 2048 (c76fc1d0, both arches boot).
  - The next pair of board images, with both limits: the five cases, then Radharc composing on the Mali.

- 2026-12-23, 06:25: **the exit test passed whole for the first time**: `vx ci -j 2` on a shared Mac at b226a372, 1 h 52 min: 4348 host tests, rc-oracle 150 of 155 with its
  5 known differences, 56 of 56 and 60 of 60 boots, both release builds and their boots, loc, theme, man, hardware and risk. Each arch's boots took 7 to 8 minutes
  there, over the 5 the rule allows; a quiet Mac is still to be timed.
  - `athanor` is 136ba029, clean on the board (159 desktop checks); `athanor-next` a46e3d26 passes 65 of 65 and 58 of 58 with 2048 attachments a stream, `dlopen`
    through bootfs, and hot reload.
  - Through Venus the GPU's 1080p frame equals the CPU's in every pixel, and nothing Radharc maps grows.
  - What the switch to main still waits for: drawing on the board's Mali (149 checks right, five cases to rerun with the higher limit, then Radharc on it), the
    deletion, and the exit run after it.

- 2026-12-23, 07:00: **on the board**: `loinnir-test` passes whole on the Mali (d33bfed7, 192 checks, 114 buffers held at once, no device lost), and the USB keyboard and
  mouse work (90 key messages, none refused; the owner dragged windows on Radharc's desk).
  - Radharc did not compose on the Mali: on the boot framebuffer it never asks for a GPU. The firmware was halted cleanly all the same. Being fixed.
  - A dragged window shears in blocks: devmgr makes the boot framebuffer's window as device memory where Croi had it write-combining, and nothing waits for the
    display's latch. The first is being fixed; the second needs linlon.
  - **The owner approved, for linlon**: display class version 6 has `makeImage`, by which the driver makes the images Radharc draws into (contiguous and uncached on
    the Sky1, whose display SMMU is off), in place of `attach`, at most 6 a connection; and the kernel's contiguous pool grows from 32 to at most 128 MiB, still at
    most 1/32 of free RAM. Radharc is to reopen its display when the driver restarts.
  - `athanor-next` c7197549 passes 65 of 65 and 58 of 58: out-of-memory lines and their fault kind, and Venus's blobs in 16 MiB chunks.

- 2026-12-23, 07:58: `athanor` is c7197549. On the board, power's line reads 1.31 to 1.37 times firmware's clock, each core timed against itself.
  - **The Mali was lost once** in `loinnir-test` (1b502d1a): by the evidence the tiler shades vertices in fours and reads past the end of a vertex buffer, older than the
    buffer pool that uncovered it. Every mapped range is now followed by 12 KiB of read-only zeros (847b4d3d); the board has still to confirm it.
  - **The kernel's fixed layout takes 4 to 6 GiB** on every machine, so none with less than about 6 GiB boots. The user block (1 GiB) is being removed; the rest is being
    measured, and loading anywhere comes to the owner as options.
  - The NVMe driver can write one partition its record names (43b484f1, 113e4eec), judged per command as it is queued; one image has such a record. Not run on the board:
    a dry run first, then the owner's word.
  - For the pass that makes it maintainable: `ath_dma_barrier` and `croi_dma_barrier` do one job; IPC's ring needs a fence between CPUs under its own name.

- 2026-12-23, 08:32: **Radharc composes on the board's Mali under Athanor** (847b4d3d): both themes' 1080p frames equal the CPU's in every pixel, 4K frames and UIGPU pass, and
  the firmware halts cleanly with Radharc holding a context. One check fails: Radharc uploads a window's GPU frames where it should sample them where they lie.
  - `loinnir-test` passes whole there (193 checks). The lost Mali's cause is observed: a draw of vertices 0 to 5 shades 0 to 7, one of indices 9 to 14 shades 8 to 15.
  - `athanor-next` 1c150d19 passes 66 of 66 and 59 of 59. Its board run failed one check of 159 (the events queued for a window that reads nothing), so `athanor`
    stays at c7197549 until that is explained.

- 2026-12-23, 08:45: **the kernel's fixed layout is 8 MiB, from 2 GiB** (f7c88887, 24a06fa5, 826d5fb3): the user block, the spike harness and S6 are gone, and `athanor-addresses`
  refuses a fixed device address in the kernel's sources. Free RAM of an 8 GiB machine goes from 6081 to 8121 MiB (arm64). It still needs 8 MiB of RAM at 4 GiB, so a machine
  with 1 or 2 GiB doesn't boot. Not on the board yet; cold boots only across this change, as the panic record moved.
  - Being closed before any write to the board's disk: on PCI, devmgr turns bus mastering off and doesn't wait for transactions under way before pages go back.
  - Radharc is given the write right on a client's GPU images, as ATTACH needs it; the Mali driver maps what is only sampled read only. A read-only ATTACH, where an IOMMU can
    hold it, is for later.
  - The Mali driver's host suite runs in 25 s, from 685, with nothing cut.

- 2026-12-23: **the owner approved a kernel that loads anywhere**, as the first job after the switch to main: Croi's mechanism (a static PIE, placed by the loader's
  `allocatePages` and relocated by `ElfImage.load`), still identity-mapped, with the handoff's address in a register. To design: where a panic record lies so that the
  next boot finds it. The owner's remark: boards with less than 4 GB are hard to find now, so small machines are the lesser reason; it also ends the need for free RAM at one
  address on every board, and is the first half of a higher-half kernel with KASLR (slice 2b), which stays undecided.

- 2026-12-23, 09:15: **after the migration**, noted so that they aren't lost:
  - devmgr serves each driver a `ctl` of /dev/scmi and of its reset controller that passes on only the clocks in the device's CLKT and the lines in its RSTL. Today, as on
    Croi, a driver that has either can switch every clock, power domain or reset line it serves. `power` asks for the CPUs' levels, which are no device's.
  - A read-only ATTACH where an IOMMU can hold it; `ath_dma_barrier` and `croi_dma_barrier` made one; Loinnir's `texture(scanout:)` and `exportVMO(_ texture:)`, which nothing
    calls now.
  - Going back from Athanor to Croi on one volume is proved in QEMU (685404ae, `check-goback.sh`), so the board's volume can be given to Athanor and taken back.
  - The board runs the 8 MiB kernel (d9dfd615): 32491 MiB free, from 30451.

- 2026-12-23: **the owner approved deleting Croi from branch `athanor`**, on the plan's six points (§12.12): rv64 keeps its devicetree code, `firmware/dts` and board notes and
  loses its presets and Croi's loader path; `docs/kernel` goes except rules.md, rewritten; `vx bench --zircon` is retired; the syscall ceiling becomes abi.h's count on that day
  and only goes down; programs not ported keep their sources, listed; `kernel-athanor` becomes `kernel/` last. Main keeps Croi until the switch.
- 2026-12-23, 09:18: **three minutes of desktop on the board's Mali** (e3bb3d1c), the owner dragging windows: a GPU window's frames are sampled where they lie (8960 of 8962, none
  copied), and the GPU halts cleanly at the end. Open:
  - Deskbar's menu is sometimes empty when clicked (seen by the owner; cause not known).
  - compose-test failed five counts of windows and mappings; the terminal opened its window just after the first count, which would explain them. To be confirmed.
  - The window tears when dragged, on firmware's framebuffer; linlon's flips are to end that, and haven't run on the board.

- 2026-12-23, 09:24: **linlon flips on the board, and the tearing is gone** (e3bb3d1c, the owner dragging windows). Radharc composes on the Mali straight into linlon's images on
  display4; compose-test passes 42 checks; a GPU window presented 10608 frames, none dropped or copied; the GPU halts cleanly. With the tone heard earlier, the board has shown
  both things the owner asked for before Athanor goes to main: GPU graphics and sound. Left there: mode setting and EDID (the panel is timed 1680x1050 under a 1920x1080 layer).

- 2026-12-23: **the owner approved a stamp of the kernel's interface in every program**: an ELF note (type 0x101, owner `athanor`) with a hash of `abi-golden.txt`. An app on a
  volume without it, or with another, is refused as `.stale` before it runs; the boot image's programs aren't checked. An app built for Croi starts and crashes until then.
- 2026-12-23, 09:55: nx26 (9a80a523) passes 68 of 68 on arm64 and 60 of 60 on amd64: Radharc's and Settings' event fixes, Radharc drawing into the display driver's images,
  linlon's flips, and the launcher's own fault logged. Deskbar's empty menu, seen by the owner most of the time on the board, never came in QEMU on the CPU's renderer; a test
  that opens it by itself goes to the board and to Venus.

- 2026-12-23, 10:03: **branch `athanor` is at 9a80a523**, clean in the suites and on the board (the window-event check too).
  - **Deskbar's empty menu, found on the board** by a test that opens it 30 times: at 150% scale a popup's first configure is turned into points with a scale of 1 when its
    scaling event hasn't come yet, so Kit refuses to draw it, and nothing asks again (24 of 30). Not the GPU. Being fixed; the deskbar boots get a run at 150%.
  - **A PCI device's memory goes back only when the device has been reset** (c73b3887), or else when its next driver is ready. With the old order a test put another program's
    bytes on the disk. In round nx27; to be seen on the board before any write to its disk.

- 2026-12-23, 10:35: **branch `athanor` is at 3f32c794**: a PCI device's memory goes back only after its reset, clean in the suites (68 and 60) and in the board's ordinary run.
  Not yet seen on the board: a driver killed there.
  - **Deletion, commit 1** (8e587ef6, on athanor-next, round nx28 running): 239 files, about 65,400 lines; the hardware facts that only they told are in the board's notebook.
  - A release kernel's link now fails over self-tests or its size (312,136 bytes on arm64, 259,224 on amd64, of 819,200). The check against reference counting isn't on yet:
    four stored closures (three of the watchdog's, one of the shortage line's) bring in `swift_release`.
  - The design documents say the pool, attachments, quarantine and the kernel's layout as built (Athanor-workspace 66ce0e7, approved by the owner).

**2026-12-23, the dry run, the backup, and two rounds.** On the board, Athanor
named only the partition `taisce` as the one it would write (blocks 707790848
to 842008575, FreeBSD's numbers) and nothing on the other disk. The volume's
sha256 and the disk's write counters were the same afterwards. The volume is
backed up on the Mac: partition, stream and image have the same sha256, and
`vx fsck` finds a copy clean. The first real write waits for one change: when
devmgr itself ends, the launcher resets the machine, since a command rung but
not yet fetched would otherwise be read from a freed page. No kernel change.

Deskbar's menu fix passes in QEMU and on Venus on both arches (32 checks each).
The kernel holds no Swift closure, its link checks so, and a release leaves
the assembly test programs out. Suites 73 of 73 (arm64) and 64 of 64 (amd64),
the board's ordinary run clean: `athanor` is at e51b87a0. The real display
driver's mode setting (a15277e3) has not run on hardware yet.

**2026-12-23, the menu fix on the board, and the display driver's mode setting.**
On the board all 32 menus came up with their rows at 100% and 150%, and the
owner found nothing wrong: 10513 frames, none dropped or copied. The mode set
failed there: linlon wrote a second input on a scaler, which has one, and the
access was refused after the stream was stopped, so the screen stayed black
until the reboot. The write is gone, and a restarted linlon brings the output
back (not yet run on the board). Firmware's timing is already the monitor's own
(1680x1050); only its layer is 1920x1080, so a matching timing will be kept.

For the switch to main: add `tools/toolchain/patches/swift/0015-*` to the shared
Swift sources (`.cache/toolchain/work/swift`) by hand with `git am`, once nothing
builds Croi's tier 1 from them, and rebuild the standard library. Until then
Athanor builds tier 1 with `VECTRAOS_TOOLCHAIN_WORK` set to sources that have it.
amd64's tier 1 waits until after the switch: nothing before it needs it.

After the migration: streams made by the launcher and lent to devmgr, so that it
can die and be restarted; a privileged way to the GPU for Radharc's queue
priority (the owner decides, it widens authority).

**2026-12-23, `athanor` at b6e78199: a machine that goes down before its memory is
reused, and three deletions.** devmgr's end resets the machine, a kill of its note
group is refused whole, a program or library of a volume carries the kernel
interface's stamp, and Croi's half of the build and the loader is gone. The round
ran on brimstone for the first time: 75 of 76 and 65 of 66, the one being the names
test, whose `nc` is another program there (it passes on the Mac at this commit).
The board's ordinary run is clean.

On the board the desktop runs at the monitor's own 1680x1050 with firmware's timing
kept, and a linlon that ended itself halfway through a full mode set was replaced by
one that brought the output back in 0.45 s.

A rehearsal on a copy of the owner's volume: the dry run left it as it was, but
opening it wrote. fs trims its change journal (333,837 records there, 65,536 kept)
at every commit, even one with nothing else to write. It will trim only with
something else to write, and a sync waits for its commit. The board's first write
waits for a clean rehearsal.

What a daily user would miss (by reading; S under a day, M one to three, L more):

- Before the switch: 1 everyday board desktop image (M, being built); 2 nothing kept across a reboot until the first real write (S after it); 4 Restart/Shut down ask nothing, unsaved work ends (S, owner).
- After, first: 3 an installed system can't be updated: no esp service, no autocommit, no desktop in `installed` (M); 5 no volume/mute/gauge (M), HDMI sound (L); 7 clock UTC only, not from the network, no driver for the board's clock chip (S,S,M); 8 USB sticks untried on the board, nothing mounts one in the desktop image (M).
- Then: 6 Tracker opens no document, no editor/viewer/player (M); 9 no display settings, hotplug needs a Radharc restart, only HDMI (M); 10 screen never sleeps, CPUs at full speed (M); 11 mouse speed setting read by nothing (S); 12 keyboards: 3 layouts, no dead keys (M); 13 no screenshots with the Mali on one output (S-M); 14 vt: no interactive rc, no resize; `start` fails in a window (M).
- Later: 15 video (L); 16 NPU (L); 17 tier 1 beyond swift-hello/async/gl-test (M); 18 notices' history, Do not disturb, Inspector ends a program (S each); 19 IOMMU (L).

**2026-12-23, `athanor` at 994fecfd: an everyday desktop for the board, and a
kernel hole closed.** 82 of 82 on arm64 (the Mac), 69 of 69 on amd64 (brimstone, one
arch at a time from now on), and the board's ordinary run is clean.

- **The hole:** any program could map over the support page and, by vm_protect, write
  what every program reads its clock and load from. Found by the Cortland session,
  proven on both arches, fixed in one place (`Domain.place`).
- **A device that may still be writing** has one rule: a reboot goes on where the reset
  stops the device, and is refused for a GPU whose firmware can be neither halted nor
  cut off. The board showed answers lost where hosts ended quickly; fixed, and confirmed
  there.
- **The GPU's MCU** is stopped before every soft reset, and mali's memory is kept until
  its next host has done so (chinese-wall f351f87).
- **The owner's volume:** opening it writes nothing now; the whole rehearsal passed on a
  copy at 02701083, Croi reading everything after it.

**2026-12-23, night: 00015fcf is ready but for the board's ordinary run** (the board is
held by the owner; `athanor` stays at 994fecfd until that run is clean). The full rounds
were at 1661717d: arm64 82 of 82 on the Mac, amd64 69 of 69 on brimstone, 934 host tests.
After it only the Inspector changed, retested on both arches.

- **The everyday desktop on the board** (3161831f, on the Mali): 981 cpu sessions and
  about 39,000 programs in eight minutes, no arena full, and Restart from Deskbar in
  order, the GPU's MCU halted before devmgr's quiesce. The first session had stopped after
  five minutes with 511 Signals in use; the arenas are now sized by RAM.
- **`kernel-athanor/` is `kernel/`**, and Croi is deleted there.
- **TLB shootdowns on amd64:** one for each hold of a domain's lock, none for a reap,
  where each page had its own (30,576 to 2,201 in smpstress).
- **arm64 user mode runs `wfe`** with the event stream on.
- **The everyday image has what Croi's board desktop had**, glmark2 and vkmark with it
  (they need `-DATHANOR_TIER1=ON`). Both draw, end and close on Venus; on the board not yet.
- **Fixed from the owner's use:** a window's frame follows the drag of its border (Croi
  has the same fault); the launcher starts nothing once the machine goes down; the
  Inspector no longer shows an ended process under Other.
- **Not brought over** (`docs/unported.md`): the VPU's and the NPU's drivers, the small
  buses, `send`, crashd.

**2026-12-24, `athanor` at 00015fcf: official.** The ordinary run on the Orange Pi 6 Plus
is clean: conformance 156 of 156, smpstress 97 of 97 (with the arenas filled: 4087 domains,
8175 threads, 15,456 handles in one domain), desktop-test 159 checks with 77 skipped (no keys
or pointer, no volume), then the launcher's reboot. The
everyday desktop then ran on the Mali for about nine minutes with the owner using it: the
frame follows a resize, Spinning Square and the other windows drew, vkmark ran whole (score
3137 in a window; not a bench), and Restart ended in order, the GPU's MCU halted before
devmgr's quiesce. After that halt Radharc still tries one frame, which fails and does no
harm. The owner did not run glmark2, so on the board it is still not shown. The volume
images at this version passed the rehearsal on a copy of the volume (dry run and open change
nothing; files written and removed leave only the root's times and version, and a shorter
change journal; Croi reads all 354 files after), and **the dry run on the board is clean**:
Athanor names the one partition it would write, both disks stay read-only, and the partition's
hash is the same after.

**2026-12-24: Athanor has written the owner's volume on the board** (their yes; 00015fcf).
Three boots, the partition compared with the backup after each: `open` changed not a byte;
`files` wrote five files and its markers, which the next boot read back from the disk, the
write after the last sync with them, and removed. After it, all 378 nodes are the backup's but
for the root's mtime, ctime and version, `vx fsck` is clean (txg 1410), 13 of the partition's
16,384 pieces of 4 MiB differ, and the rest of the disk and the backup are as they were. The
Samsung's write counters (nvmecontrol, log page 2) did not move for these writes either, so
they are no evidence that nothing was written: judge by the bytes.

**2026-12-24: the everyday desktop runs on the owner's volume** (`everydayvolume`, 9887d537;
their yes). Its driver list was the volume image's, without network, sound and SD: found by
the rehearsal on a copy, which then passed whole: use and restart, a power cut while files
were being copied, and Croi reading all 355 files after. On the board, two sessions on the
Mali: the theme set in the first was there in the second, and a folder made in the second is
on the disk. After each, `vx fsck` is clean (txg 1421, 1425), and beside that folder and the
boot count only three Settings entries differ from the backup. glmark2 ran whole on the Mali
(2988; 15 of Croi's budgets missed, for the speed pass). The second session's restart is not
in the console's record: board-run.sh listened for 15 minutes whatever the deadline (fixed),
so its order is shown by the first session only. Not tried on the board: a power cut. Next:
the exit run.

**2026-12-24: the exit run passed whole at a018108b**: `vx ci -j 4` on this Mac in about 35
minutes: host tests, rc-oracle 150 of 155 with its 5 known differences, amd64 69 of 69 and
arm64 82 of 82 boots, both release builds and their boots, loc, theme, man, hardware and risk.
The boots took 344 s and 403 s, over the 5 minutes the rule allows. The switch to main waits
for the owner's word.

**2026-12-24: main is Athanor** (the owner's yes). `croi-final` is the tag of the last main on
Croi. The `athanor` branches merged as they were at the exit run; rv64 waits for the kernel's
own, and `docs/unported.md` lists the programs not moved yet. Next, in the owner's order: the
kernel that loads anywhere (§13), then speed against `bench/history/sky1.tsv`, then
maintainability.

**2026-12-24: the kernel loads anywhere.** It is a static PIE linked at 4 GiB; the loader puts its
8 MiB in the lowest free RAM from there up, or the highest below (`lib/kernelplace`), and relocates
it; a warm boot relocates the next one for the same place; a panic, the start and the boot check's
CPU report say how far it moved. The panic record moves with it (the owner was told, not asked: no
handoff change). `athanor-uefi-boot-moved` boots, warm boots and panics with 2 GiB of RAM on both
architectures, and found three faults of the way there: arm64's layout blocks at the start of their
GiB, a warm boot that looked for frames only past the kernel, and two unaligned pointers in amd64's
descriptors. `vx ci -j 4` passes (70 and 83 boots), and the board's ordinary run, at 4 GiB as before.
Left: ET_EXEC goes from the loader and the warm boot a release later, since the two slots share one
loader. Next: the speed pass.

**2026-12-24: the speed pass, small GPU jobs.** The owner's rule: GPU work runs on real-time threads, and
those go to the fast cores. A core says whether it is slow (the Sky1's four A520s); a context of kind 0 runs
on fast cores alone, others prefer them. From the owner's XNU notes: a thread goes where it runs at once, a
core keeps its only thread, and a slow core looks past a queue of real-time threads. On the board (medians
of 20): a small frame 70 us (112 before, Croi 74), clear and draw 85 (128, Croi 90), a GL frame 96 (139,
Croi 101), and the worst within a few us of them. The GPU still starts 40 us after a submit returns (76
before). It uncovered a fault of mali's: a client of short jobs kept its place ahead of another's for ever
(loinnir-test's copy beside another context failed 20 of 20; now passes 20 of 20): a slice was measured from
the last pass of any kind, and the firmware's idle event was judged by rings the client had filled again.
`vx ci` passes (host 436 s, amd64 335 s, arm64 391 s), and the board's ordinary run. Next: interrupts on
fast cores only, a short wait for a fast core, the call path's locks, and suites under 5 minutes.

**2026-12-24: the boot's log is on the screen again** (the owner saw a blank screen and took it for meant).
Croi's console drew the log on the boot framebuffer until Radharc took it; Athanor's port of it drew in a window
alone, so the screen was blank from the loader to the desktop, and for good in an image without one. It starts
early again and has devmgr's framebuffer, not all of MMIO as on Croi; Radharc takes the screen before it draws
anything, a locked volume's question included (the locked boot found that), and again from a console that starts
later. Two boots judge it, one by the screen's pixels. A boot that stops before devmgr serves, and a panic, are on the serial
port alone. `vx ci` passes at 58bc2f0f (host 531 s, amd64 338 s, arm64 395 s), and the board's ordinary run.
Interrupts on fast cores only (branch `core-irq`, a9a22f9c) made no clear difference to the GPU in 20 runs each
way: not merged; the disk and the network are to be measured first.

**2026-12-24, night: interrupts kept off the slow cores, measured on the disk and the network, and not taken.** peer-bench runs on Athanor (`athanor-peerbench-esp`): its file rows
on a volume in memory, two rows that read an NVMe disk, five passes a boot, unpinned. Two boots of each kernel on the Orange Pi 6 Plus, alternating; medians, main then the change (a9a22f9c):
a 4 KiB disk read p50 117.2 and 117.5 against 117.1 and 119.2 us; 1 MiB reads 3.08 and 3.05 against 2.97 and 3.02 GB/s; a ping from the LAN p50 349 and 334 against 328 and 326 us, too close
to the difference between two boots of one kernel. With the GPU's (above) that is no gain anywhere, so branch `core-irq` stays unmerged. What the rows do show: `small_read` (open, read and
close a 64-byte file) is 87 us, against Croi's best of 50 to 57 and 2 to 5 on FreeBSD and Linux; `tree_walk` is 1.9 us an entry and `read_4k` 0.29 us.

**2026-12-24, late: a small file opened, read and closed in 15 us, from 87.** peer-bench now times the three calls apart: open 52.7 us, read 29, close 9.7, where the open should bring
the bytes and the other two cost nothing. On Athanor a namespace's member holds a capability to the service's tree, which outlives an instance of the service, and fs's volume is mounted in
fs's own tree: each open went to the tree, to the thread that passes batches on, back to fs's dispatcher and out again, and the tree keeps no fids and gives no first bytes, so each read
mapped the file and each close unmapped it. The member now asks once for a channel to the service mounted there and sends it the fids and what only looks (`Namespace.Member.direct`,
8cf1690f); changes still go by the capability, whose service says whether a call ran. On the Orange Pi 6 Plus, the median of five passes, before and after: `small_read` 87 and 15.5 us (open 15.1, read
0.17, close 0.40; Croi's best was 49 to 57, on NVMe), `tree_walk` 1.92 and 1.29 us an entry. Beside eight busy threads: `small_read` 467 and 117 us, `tree_walk` 6.8 and 4.9, `read_4k` 0.98 and 0.97 (0.29 idle),
which is what a short wait for a fast core has to improve on. The images for a board with no desktop have the log on the screen: before, only the ordinary one had it, for 0.18 s until Radharc came.

**2026-12-24, night: fs at a priority of its own measured, and not taken.** The recommendations' short wait for a fast core was dropped on paper: a busy thread keeps its core for
milliseconds and fs wants one for 15 us, so the rule never waits. `priority 6` in fs's manifest (real-time, below Radharc's 8 and Mali's 9) was tried in its place, on the Orange Pi 6 Plus with the
volume in memory, two boots each way, without it and with it. Beside eight busy threads a small file's open, read and close took 119 and 61 us. But with a busy thread on every core (peer-bench's
`save_wait`), the longest any of them was kept off its core during a save was 6.5 to 8.7 and 37 to 43 ms, while 256 MiB took 7.7 and 6.9 s and 100 small files 4.4 and 4.2 s: the wait is what the owner's
yes was conditional on, so fs stays an ordinary program. A window drawing each frame and a tone (the `smooth` image, one boot each way) lost no sound either way, and their longest wait for a frame was the
same, 25 ms with idle cores and 53 to 55 ms beside the busy threads. **Open:** a small save takes 0.66 ms with idle cores and 44 ms beside a busy thread on each, priority or not; not yet explained.

**2026-12-25, a small save's calls.** `peer-bench` times each call of a small save (a file made, 4 KiB written, closed), with idle cores and with a
busy thread a core. Making the file was nearly all of it. It went through the tree fs is mounted in; it goes to fs's own channel now, with the stat in
the same batch. One boot of each on the Orange Pi 6 Plus, three passes, medians:

| | idle, before | idle, after | busy, before | busy, after |
|---|---|---|---|---|
| create | 595 us | 490 us | 40.5 ms | 26.4 ms |
| write | 62 us | 81 us | 2.1 ms | 4.2 ms |
| open again | 68 us | 20 us | 6.3 ms | 3.0 ms |
| a whole save | 0.81 ms | 0.76 ms | 43.9 ms | 33.4 ms |

The write is slower, for a cause not yet known. A create still costs 26 ms where every core is busy: the way through the tree was a third of it.

**2026-12-25, a path that isn't there, and stat.** More than half of a busy create was the open that misses first: FDIO opened every directory above the
path to tell ENOENT from ENOTDIR. It asks the nearest now, in one request. A path's stat opened a channel for its one call; it comes with the open now.
Orange Pi 6 Plus, one boot of each, three passes, medians:

| | idle, before | idle, after | busy, before | busy, after |
|---|---|---|---|---|
| an open that misses | 98 us | 34 us | 15.5 ms | 4.0 to 4.5 ms |
| create | 440 us | 419 us | 26.4 ms | 15.9 to 17.6 ms |
| stat | 59 us | 29 us | 7.5 ms | 2.6 ms |
| a whole save | 0.76 ms | 0.69 ms | 33.4 ms | 22.7 to 23.2 ms |

**2026-12-25, Taisce's copies.** Every record inserted copied each node above its leaf, 16 KiB, to store a child pointer that hadn't changed. Not now.
Orange Pi 6 Plus, one boot of each, medians: a create 418 to 284 us and a whole small save 0.69 to 0.48 ms with idle cores; a 256 MiB save where every
core is busy 7.05 to 6.44 s. The small save there stays at 22.5 ms: what is left is waiting for a slice at each call, not work.

**2026-12-25, a call that hands over its slice: a trial, merged the same day.** Branch `handover` (the owner approved the trial): where no core is idle, the
thread that a call, its answer or a badge's notice wakes runs next on the waker's core, for the rest of the slice there. The limits were set before it
was measured. Orange Pi 6 Plus, one boot of each kernel with the same programs, medians of three passes:

| | main | calls and answers | and notices | limit |
|---|---|---|---|---|
| busy, an open | 3.3 ms | 0.032 ms | 0.024 ms | under 0.2 ms: met |
| busy, a small save | 23.0 ms | 8.8 ms | 7.0 ms | under 5 ms: **missed** |
| busy, the longest wait of a computing thread | 7.2 ms | 7.2 ms | 7.4 ms | main's and 3 ms: met |
| idle, a call and its answer | 6.04 us | 6.16 us | 6.12 us | within 5 %: met |

By its limits it was dropped as it stood, and the owner had what it still waited for traced. A recorder in the kernel (branch `handover2-trace`) showed:
- main asked the launcher for a new channel at every file made, and a file the program had open could not be read on: fixed on main
  (`create-keeps`), which alone took a busy small save from 23.0 to 13.2 ms;
- the file system and the disk's program wake each other by signals, which the trial didn't cover;
- the file system's own helper took the front that its answer needed.

Branch `handover2` has a signal that a program raises count as a notice, and lets a call or an answer take the front from a notice. Two boots of each
kernel, in both orders, with the same programs; medians of six passes:

| | main with the fix | `handover2` | limit |
|---|---|---|---|
| busy, an open | 2.0 ms | 0.031 ms | under 0.2 ms: met |
| busy, a missing file's open | 5.8 ms | 0.097 ms | |
| busy, a small save | 13.2 ms | 0.96 ms | under 5 ms: met |
| busy, 256 MiB saved | 6.1 s | 2.1 s | |
| busy, the longest wait of a computing thread | 6.3 ms | 7.7 ms | main's and 3 ms: met |
| busy, what a save takes of the computing threads' time | 1.2 % | 4.6 % (of a third of the time) | |
| idle, a call and its answer | 6.03 us | 6.35 us | within 5 %: **missed** (5.3 %) |

The slow idle steps are main's too: one of 7 to 17 ms a pass, about when the file system commits, a second after a change. The small GPU frames weren't
measured. Not merged.

With no check at all where a core has room, two boots of each again, medians of six passes: an idle call and its answer 6.085 us on main and 6.080 on the
trial (-0.1 %: met); busy, an open 2.0 ms and 0.057, a small save 13.2 and 0.91 ms, 256 MiB 6.1 and 2.1 s, the longest wait of a computing thread 7.0
and 7.5 ms. The small GPU frames, one boot of
each, medians of 20 passes: 70.5 and 70.0 us, 86.0 and 85.5, 96.0 and 96.0 (within 5 %: met). Every limit is met, and the owner had it merged. The complete suites pass on both architectures (86 and 73), and so does the
ordinary board run.

**2026-12-25, a scheduler fault of main's, found by the trial's tests.** A host test crashed once (`aReconfigureMeetsThreadsThatMove`), and 200 times
longer it lost threads on main as well. `enqueue` said a thread was ready before it said on which core: one whose priority or context was changed in
between was taken off a queue it wasn't in. Fixed (`enqueue-order`), with a model of the steps (`RelevelModel`). The lock given to the host's pages
that morning was not the cause's cure. `docs/risk.tsv` had only host tests for the kernel's core; it names the boots now.

**2026-12-25, the hand-over made a call dearer, and the count of idle cores more than makes it good.** callbench(8), whose every core is busy, wasn't run
before the hand-over was merged. It showed what a wake spent on looking for an idle core: `place` reads all twelve cores' records, and a hand-over
looked at them again, with an atomic access to each. One word now counts the idle cores (`idle-count`), and at 1 GHz the clock needs no division.
Orange Pi 6 Plus, ns; callbench with two boots each but where one figure is given, peer-bench medians of six passes:

| | before core-speed | before the hand-over | with it | with the count | limit |
|---|---|---|---|---|---|
| busy, a call and its answer on one core | 2927 | 3163 | 3509 | 2648 | 2450 |
| busy, a signal there and back on one core | 3761 | 4086 | 4270 | 3465 | |
| busy, a thread switch | 920 | 943 | 945 | 802 | |
| a call to the only idle core | 5324 | 5296 | 5457 | 5388 | |
| idle machine, a call and its answer | | | 6110 | 6220 | within 5 %: met |

What the rest of a call on one core costs, each found by doing it twice: the vector registers about 195 ns, the address space's two changes 180,
the copies of the registers 145. A change to the switch path is timed with callbench as well as peer-bench from here on.

**2026-12-25, where a function lies is part of what a call costs.** The count of a domain's CPU time (D232) adds some fifteen instructions to a switch, and a
call on one core with every core busy went from 2677 to 2914 ns. With the functions of both kernels aligned alike it was 2708 and 2771, and one clock reading
that wasn't needed made up the rest. So the kernel's functions are aligned (`tools/build-kernel*.sh`), or any change may move a call by several per cent.
Orange Pi 6 Plus, two boots of each; "with" is the CPU time change with one reading fewer:

| alignment | busy call, main / with (ns) | busy raise and take, main / with | small file, other cores busy, main (us) | release kernel, arm64 (bytes) |
|---|---|---|---|---|
| none | 2677 / not timed | 968 / not timed | 117 | 271,584 |
| 16 | 2610 / 2571 | 966 / 1039 | 120 | |
| 32 | 2729 / 2642 | 966 / 964 | 120 | 292,064 |
| 64 | 2737 / 2699 | 980 / 980 | 122 | 316,640 |

It is 32: the busy figures hold still, and what a small file pays for it, about 2.5 %, is half of what it pays at 64 (which was on main for an afternoon). Why a small
file pays at all isn't known. The idle machine's call and wake are the same with all four.

### 12.6 Slice 3 in sub-slices (Fable's design, 2026-12-19)

Verdicts: **proc** retires (the launcher's tree is the process list: `/svc/launcher/<service>/{status,args,ctl}`, threads from `debug` THREADS);
**time** moves to slice 5 with rtc (the launcher owns a Memory the time service writes); **kbdfs** and **mouse** retire (Radharc's input does both);
**power** is the launcher's `ctl reboot|off` with an ordered stop, then Trap reset or off; **ramdisk** retires (a second virtio-blk is the fixture);
**trace** moves to slice 4; **settings** is already a library on Athanor; **log** is a console text file; the man/1 commands are one multi-name binary over
`shell/commands/lib`; **plumber**, **bootfs**, volume apps and the desktop-test ports are ported. All checks run in one program, `base-test`
(`athanor: base-test: N of N checks passed`, in `athanor-uefi-boot`, with a control expecting N-1).

- 3a bootfs service and a writable namespace (FDIO write/create/remove; `Spawn.load` from a Node file's memory; `/bin` through the mount).
- 3b the commands (ls cat cp mv rm mkdir touch sleep man; `man/` in bootfs), checked by rc scripts.
- 3c launcher tree: ps, kill, power (`ctl reboot|off`); ctest `athanor-uefi-boot-reboot` (two boot banners, `/data` boot count +1) with a control.
- 3d plumber. 3e log. 3f volume apps (`Program:Executable` required, bytes copied into Exec memory, MINT_EXEC held by the launcher and rc).
- 3g desktop-test ports: a `grant` directive in manifests replacing Radharc's hardcoded client; clipboard and windows-list checks; factotum without Noise.

No kernel work is required except the positive Trap reset and off path (hwprobe only proves refusal). Defaults taken, no owner decision blocking: the
launcher's tree is the process list (programs rc starts are visible only to that rc); MINT_EXEC is held by the launcher and rc, never taisced; time and
trace leave slice 3.

### 12.7 Slice 4 in sub-slices (Fable's design, 2026-12-19)

The node side bridges 9P to Node with a small `NineHandler` (a `NodeIPC.NodeHandler`, as taisced's server is), not a port of Gate's Import; rc's output
reaches the terminal's `dev/cons` through FDIO's console write (so `ls` and `cat` inherit it); a virtio-console has no end of file, so the node writes
rc's status to a terminal file `dev/exit` and the host stops serving on that write. Dropped for now: Noise, keys, `onLink`, TCP, concurrent sessions,
threads and read-ahead, fs(4) emulation, wstat, mapped files (no exec from `/mnt/term`: copy first), msize negotiation, Tflush until 4d.

- 4a host clear link: `Link.unix`, a clear `Terminal.run`, `dev/exit`, `vx cpu --socket PATH`; linkd parses the command record. 4b NineHandler and a
  small 9P client (`kernel-athanor/user/ninep/`): linkd reads a fixture from the terminal tree. 4c `vx cpu -c`: rc with `/mnt/term` and `/dev/cons`.
- 4d interactive rc, cons reads and notes (held reads by 9P tag; the console's interrupt). 4e crashd (`/data/crash/N`). 4f `vx trace`.
- 4g warm boot: a Trap `boot(Memory)` behind a right only the launcher holds, `ctl boot PATH`; `vx remote boot` is `vx cpu -c 'echo boot ... > /svc/launcher/ctl'`
  (a new kernel op: an owner call, taken as proposed unless the owner says otherwise). 4h the D103 ring option last, if time.

### 12.8 Slice 6 (Fable's recommendation, 2026-12-19)

Kit is edited in place (Croi need not keep building, §12.5): `@MainActor` dropped, `ActionHandler.run` and `intercept` synchronous (no handler in any app
suspends; the async is annotation), `Mutex`/`Atomic` replaced by `Lock`/`Locked`; a new Athanor KitPlatform (Session and window over the Athanor Radharc
client, about 1,400 lines) replaces `ui/kit/platform` and `sdk/native`. Order: measure (compile Kit and about/app), about, preferences, inspector, guide
(6a); notices and deskbar (more than one Radharc client: the `grant` directive), vt, terminal, tracker (6b). Defaults taken: the gauges (`/proc/cpu`,
`/proc/memory`, the GPU `load`) read empty until slice 5; the terminal's pty and keyboard path is in 6b; one `apps-test` program prints
`athanor: <app>-test: N of N checks passed` for each app, with a control, on both arches. About 4,500 lines new or changed.

### 12.9 Slice 5 (Fable's plan, 2026-12-19)

Today there is no devmgr: each program with `authority 5` walks PCI itself through `Lease.root()`; taisced links virtio-blk in-process and takes
the last block function; Radharc draws on the boot framebuffer through lease op PLATFORM; `Clock` is the counter only. The exit list names only
disk, fat, persist and power from this slice. Needed: a block service, disk, fatfs, power-off, time. Deferred and waived (to §12.2's list):
devmgr, NVMe, xhci and usb-storage, sdhci, virtio-gpu 2D, the rtc driver. Reason for devmgr: binding by PCI id with a lease per driver needs a
lease-narrowing op (an abi-golden change, conformance checks, a driver-host protocol) that nothing in QEMU's fixed device set tests; owed after
the boot, beside the per-client `grant`.

- 5a `blkd`: owns every virtio-blk function, serves `/dev/sdN/{ctl,data,PARTITION}` (`user/block/` client library, `manifests/blkd`); taisced
  drops `authority 5`, mounts `/dev`, and picks its disk by volume label, not position. Tests `athanor-uefi-boot` and `-persist` unchanged plus
  base-test checks. Man `man/3/sd`, `man/4/blkd`, `man/4/taisce`. Check first: INTx sharing (arm64 maps INTx to `slot % 4`; a line is
  exclusive) and bulk I/O through a shared Memory per request.
- 5b `disk` and `disk-test` (`athanor-uefi-boot-disk`). 5c `fatfs` (`athanor-uefi-boot-fat`, between `vx fat`'s make and check fixtures).
  5d power (`tools/check-power.sh`: write over the link, `reboot`, read back, `poweroff`, host checks the volume is clean;
  `athanor-uefi-boot-power`). 5e time: a launcher-owned UTC Memory and `timed`, `date`; amd64's CMOS needs I/O ports the lease has no op for and
  arm64's PL031 sits in the DSDT, so the proposal is that the loader reads UEFI `GetTime` before ExitBootServices and hands it over as PLATFORM
  `what 1` (owner's call; setting the clock deferred). 5f the waiver list.

### 12.10 Slice 7 (Fable's design, 2026-12-19)

Keep Croi's D192/D204 design: the guest writes files only; the loader does every firmware-variable write before ExitBootServices. No kernel op,
no ABI change. The "stick" and the target are virtio-blk disks (the stick a raw GPT image built by `tools/install-stick.sh`, the harness's boot
drive in place of `fat:rw:`; the target a second disk with another system's ESP, a foreign partition and free space). Ports as is: `lib/bootslot`,
`lib/bootentry`, `system/install/lib/Plan.swift`, `system/update/lib/UpdatePlan.swift`, `boot/Loader/BootEntryRequest.swift`, `Slots.swift`.
Rewritten: `system/install/Installer.swift` (over blkd, disktool and Fat32 in process) and `system/update/Main.swift` (over FDIO), the launcher's
auto-commit and `update.commit=manual`, `vx update` over `--socket`. The loader's Athanor profile hardcodes slot A and never runs
`BootEntryRequest`: it gains `Slots.choose` and the request-then-reset block.

- 7a loader and harness: `ATHANOR_BOOT_IMAGE`, `ATHANOR_VARS` (a vars file reused across runs), fixed `addr=` on the virtio-blk devices (the entry
  stores the PCI slot); `athanor-uefi-boot-entry` (run 1 adds the entry, run 2 prints `reused`, control: a fresh vars file shows none).
- 7b installer: `athanor-uefi-boot-install`, three runs on one vars file (install over the link with `--yes` and the host checks the other
  system's bytes; boot again, the loader adds the entry and resets; boot the installed disk, a payload line shows taisced on the new partition).
- 7c slots: `athanor-uefi-boot-install-slots` on a host-made installed disk: `vx update` puts build 2 in slot b on trial, reboot and commit,
  `--rollback`, and one trial that never comes up with `--tries 1` falls back. 7d: man pages, risk rows.
- Waived: install into an existing ESP (`--taisce keep`), update without a slot, the terminal commit, encrypted volumes and unlock, the console
  prompt path (untested), MBR disks. `vx install` is Croi's app installer (D188), not this one: waived with the launcher's app install.
  Update over a clear link lets anyone holding the socket replace the system: fine for QEMU, noted. ESP names (`\croi\...`, `\EFI\vectra`)
  stay. Defaults taken without the owner, for review.

- 2026-12-19, late: four agents in parallel (owner: tokens fine this week), integrated centrally on `athanor` (not pushed). Done: the owner's three
  kernel items (release split, panic record, stuck report), trace (4f), slice 4h as the owner's Option A: a tag-routed `linkd` (waiting reads of
  `dev/cons` and `dev/cpunote` are held calls; `peak N reads in flight`), `^C` over the link (rc's note thread kills the foreground job only; a `&`
  job is not killed; a `^C` at an idle prompt abandons the next line), Node's bulk ring rebuilt on `lib/ring` (design 02: two regions split by
  writer, `Counter` bells; `NodeBulkServer`, `NodeFile`, `ringtest`; 4 MiB data-area cap) and file data over the link on that ring (`linkd/Ring.swift`,
  `FS.readFile`, `cksum`; FDIO descriptors stay on plain messages because a ring needs a channel per file; ring writes are untested: both done
  later the same day, below).
  Also: the support page carries the load (words 8-10 frames, from 16 four words per core; `user/sys/Load.swift`) and the deskbar shows
  Processor and Memory gauges, lamp, Recent, Find, drawer, 24-hour clock; the warm test split in two (`-warm`, `-warm-link`) after the amd64
  flake was traced to hwprobe's DMA wait (a level interrupt delivered once more); controls replayed from one log; a Namespace mount's calls
  are serialized (radharc's two threads trapped on the empty session); vt's short-String miscompile on arm64 avoided. Man pages audited against
  Athanor (`docs/athanor-man-audit.md`); waivers in `docs/athanor-exit-note.md`. Full `vx test arm64 amd64`: green, 112 s and 113 s.
  Open: Session popups/menus/resize, tracker extras, brimstone `vx ci` (branch not pushed), `call-statuses.txt`, the panic record's cache clean for boards.
- 2026-12-20: slice 6b leftovers, three agents in parallel, merged on `athanor`: Kit `Session` popups and menus (a Radharc popup per open
  level, Escape and focus loss close it) and resize (new images at the new size), 20 desktop-test checks; Tracker's plumber route (adds its
  `folder` and `find` rules), Find as a name-glob query window (taisced answers `unsupported` to queries, so it walks the tree, not live),
  folder windows and Recent folders; an apps-test mode of desktop-test: each app window's composed pixels read until two samples match and
  judged for content, apps log what their finished frame shows, a click moves focus, keys typed reach vt, Ctrl-W and Ctrl-Q close windows.
  Full `vx test arm64 amd64`: green (121 s, 123 s). Open: opening a document goes nowhere (the plumber's `edit` rules need `isfile`, never
  true), deskbar does not start Tracker, popups at scale 1 and inside their window (`overlayRoom` unset), no checks on the deskbar menu,
  notices drawer or capture lamp, vt's echo judged by its log not its pixels.

### 12.11 What is left before the exit test (2026-12-22, at d8728bb3)

Read, not run, by the desktop stream's agent. Of 39 suites, 16 are done, 3 wait to be merged, 19 are partial and 1 is missing. The streams close
their own gaps; the GPU's kernel and interface changes (K1, K2, I1) go to the owner as one design. The exit is `vx ci`.

#### 1. The exit test

##### 1a. The suites in §12.2
Test names drop `athanor-uefi-boot`; "base" is that test itself.

| Suite | Athanor ctest | In Croi's, not in ours | State | Size | Stream |
|---|---|---|---|---|---|
| boot-smoke | base, floor (conformance 131, smpstress 90) | Croi's kernel suites; `call-statuses.txt` stands in for `syscall-statuses` | done | – | kernel |
| lean | none; boot-release has no self-tests | a debug kernel with self-tests off | missing | S | kernel |
| baseline, below-baseline | same names | – | done | – | – |
| panic | panic, panic-record | a panic while another CPU holds a lock masked | partial | S | kernel |
| stuck | stuck | the report naming what a given thread waits on (ours checks its shape) | partial | S | kernel |
| oom | a conformance check | the OOM report and reboot | partial; owner's choice whether "refused, nothing leaked" is enough | S | kernel |
| reboot | reboot, power | – | done | – | – |
| entry | entry (2 boots) | Croi's has 6: list, last/first, malformed request, others' entries kept | partial | S | files |
| release | boot-release | log level INFO checked | partial | S | kernel |
| log | base (logprobe) | the levels: default, `debug`, per component (host-tested only) | partial | S | kernel |
| trace, trace-collect | trace | IPC zones, flows and counters; recorded events. Ours is the sampler | partial | M | kernel |
| launch | launch in flight (b3c416aa); base, driver, block, net cover parts | manual against trees, kbd/mouse messages, RTC, `/proc` notes, each service's memory | partial | M | files, kernel |
| node | base (nodeget), ring, floor | `/srv`'s board, unions, batch limits | partial | S | desktop |
| ipc | base (echocall, dispatchtest), floor | the C client (`idl_c_tests.c`) | partial | S | desktop |
| sys | floor | – | done | – | – |
| pci | base (hwprobe), driver | capability walk and BARs left as found, function by function | partial | S | desktop |
| irq | base (hwprobe: wired, MSI, steering) | – | done | – | – |
| acpi | base: devmgr's enumeration only | the AML interpreter's own checks | partial | S | desktop |
| desktop | base (desktop-test 233) | a pass session asking the prompt through factotum | nearly done | S | desktop |
| terminal | in flight (acf63a39) | budgets | in flight | – | shell |
| vt | in flight (78894b0e) | – | in flight | – | shell |
| deskbar | deskbar | budgets | done | – | – |
| tracker | tracker | the 100k listing budget | done | – | – |
| notices, guide, workspaces, lock | same names | – | done | – | – |
| kit | kit | the GPU ask | done but for the GPU | – | – |
| settings | settings | Inspector's groups (needs `/proc`) | partial | S | desktop, after kernel |
| disk | disk | `disk-test`'s refusals (a rename while a partition is open) | partial | S | files |
| fat | fat | – | done | – | – |
| persist | persist | an app on the volume, found by the second boot | partial; the in-flight launch test boots one disk twice | S | files |
| power | power | a critical thermal zone powering off (needs services/power) | partial | M | kernel |
| cpu | base, router, import, notes, trace, warm-link | a pushed build restarted, `vx remote boot`, dial-out through the terminal, `net` restarted under a session | partial | M | kernel/link |
| crash | in flight (1589aaaf: `-crash`, `-programs`) | held processes; a panic published to `/data/crash` | in flight | S left | kernel |
| warmboot | warm, warm-link | – | done | – | – |
| install | install, install-slots | Croi's D–I: the other system's own ESP, a bad target, the entry moved, an update after install | partial | M | files |

##### 1b. What still goes through Croi
**UNPORTED modules**

| Module | What it is | Size |
|---|---|---|
| Proc | `/proc`; goes into the launcher (kernel stream) | M |
| TraceSession | trace sessions; needs the kernel's trace categories | M |
| Ld | the loader's `dlopen` | M |
| Hot | hot reload | M |
| GPUClient, VulkanDriversNative, GPUCoreMali, Loinnir, RadharcGPU, UIGPU | list 2 | – |

**Stand-ins on athanor-next**

| Program | Stands in for | State |
|---|---|---|
| plumber | services/plumber | real one in flight (f5279aca) |
| console | services/console | real one in flight (583d96c7) |
| vt and `user/kitplatform` | shell/terminal, shell/vt | both removed in flight (acf63a39) |
| `user/trace` | the trace writer, switched off | stays until the kernel has categories |

The other programs there are tests and probes, plus userboot. They replace nothing.

**Programs no Athanor image builds**
- **QEMU can run them:** xhci, ehci, sdhci, virtio-gpu, edu; services power, proc, ramdisk and time; shell/drive; the tests of tls, sdk, reload and devloop.
- **Board only:** the K1 and Sky1 buses, clocks, GPIO, I2C, SPI, dptx, linlon, mali, vpu, zhouyi, scmi, rts5453 and rx8900.

##### 1c. What `vx ci` itself needs

| Step | State | Size |
|---|---|---|
| host-test (`swift test`) | fails: `TerminalWindowsTests` calls `settle`, which is gone, and still does on the shell's branch. Waived 2026-12-19 | S |
| rc-oracle | 150 of 155 per the scope doc. Whether the other 5 fail the step on Linux needs a run there | S |
| builds, suites, release | already Athanor's | – |
| `vx man --check` | looks for `build/ARCH/bootfs.img`; ours is `athanor-bootfs.img`, so programs aren't checked against pages | S |
| loc, risk | passed on my branch; theme and hardware I haven't run there | – |
| time | 41–43 boots an arch against the 5-minute rule: measure on a quiet machine | S |
| outside `ci` | `vx boot` uses the `run` targets, which Athanor's build returns before. bench, icount and remote test name Croi's images | M |

##### 1d. Deferrals this relies on
- **Waived in §12.2:** rv64 ("decision pending"); `syscall-statuses`; the Channel, Port, PortRing, PortRace, Counter, Vmo and Bind suites.
- **§12.9 to §12.10:** xhci and usb-storage, sdhci, virtio-gpu 2D, rtc and setting the clock; `--taisce keep`, update without a slot, the terminal commit, encrypted volumes and unlock, the console prompt, MBR disks, `vx install`.
- **Exit note:** GPU and Venus, TLS, SDK and hot reload, IOMMU, Noise on the link, NUMA, `Submit_Ring`, page loaning, the board, host-test.
- **Decided 2026-12-22:** crashed programs held, crash notices, CPU and memory per program, trace categories, `profile`, uncached memory for board devices.
- **The exit note is out of date.** `docs/athanor-exit-note.md` isn't on `athanor` or in my tree; I read an older version from git history. It still waives devmgr, NVMe, the network, 9gate, swarm, audio, per-client grants, terminal, live queries and the chooser, all since done or in flight.

#### 2. The GPU stack

##### 2a. Kernel and interface changes

| # | Change | Why | Whose |
|---|---|---|---|
| K1 | A **sub-window**: a Window over part of a Window, mapped cached or write-combining, which its maker can destroy | `Context.map` gives a client one blob's part of the GPU's BAR. A driver's window can't be divided today, and windows map only as Device memory. On arm64 that can fault on unaligned access; on amd64 it is uncached, so perhaps only slow | kernel; ABI, so the owner |
| I1 | `addSync` carries a counter's page and Signal, in `gpu.device.Context` and `gpu.csf.Context` | same as audio's Clock, but both sides write, so the page stays writable | owner; two baselines recorded again |
| I2 | Exported handles go from 32 to 64 bits: `zx_handle_t` in our `td_vulkan.h`, `exportHandle` in GPUCore, `exportVMO` in the Venus transport | an Athanor handle has 24 bits of slot and 40 of generation, so a cut one is wrong | inside our tree, no baseline |
| K2 | Uncached memory with cache maintenance | Mali only | waits, as agreed |

K1 can improve on Croi: destroying the sub-window unmaps the client, so the driver needn't wait for it to let go.

##### 2b. The parts

| Part | Calls it makes | On Athanor | Interface | Size | Tested where |
|---|---|---|---|---|---|
| virtio-gpu, 2D | port-bound interrupt, Counter bell, `DMA.pin` of Radharc's images | InterruptThread, Counter, `Stream.attach` with its page list | none | M | this Mac: plain virtio-gpu-pci, Croi's display-test |
| virtio-gpu, 3D | `VMO.physical`, `child`, `setCachePolicy`, zero-children; client counters | K1; Counter from two handles | K1, I1 | M | brimstone |
| GPUClient, Venus side | `VMO.map`, Counter, a Port for wait-any | Mapping, Counter, WaitSet (63 at most) | I1 | S | brimstone |
| GPUClient, CSF side | the same, and cache clean/invalidate | K2 | I1 | S | compiles only |
| VulkanLoader | none; drivers are linked in, no `dlopen` | already ported | none | – | with Loinnir |
| VulkanDriversNative | through GPUClient only | drop the mark | I2 | S | brimstone |
| GPUCoreMali | CSF transport, MMIO | through GPUClient | I2 | M | compiles only |
| Loinnir | `VMO.size`, exports | `Memory.info` | I2 | S | brimstone |
| RadharcGPU | `VMO.cacheClean`, exports, a GPU priority right | cache clean is Mali's; no priority right, so medium | I2 | M | brimstone |
| UIGPU | none | drop the mark | none | S | brimstone |
| Mali driver | non-coherent DMA, write-combining memory, Counter, priority resource | K2, Counter | I1, K2 | L | compiles only |

Loinnir's `native/Present.swift` imports GPUCoreMali. So the first frame needs that module to compile, or that import split off. I'd split it off.

##### 2c. Venus on brimstone
- **Croi's boot-venus** adds to QEMU: `virtio-gpu-gl-pci` with `blob=on,venus=on,hostmem=1G`, `-display egl-headless`, and a shared `memory-backend-memfd` as the machine's memory.
- **`VK_DRIVER_FILES`** must name the AMD iGPU's `radeon_icd`. On the NVIDIA card, which drives the desktop, QEMU has stalled before the firmware printed anything.
- **Ours needs** an `ATHANOR_GPU=venus` case in `check-boot-uefi.sh`. The memfd must match our `-m 6G`, not Croi's 512M.
- **Running there** goes through `brimstone-run.sh`, which pushes the branch and takes a lock. My rules say no push and no brimstone, so that needs your word or the owner's.

##### 2d. The order that draws soonest
1. **virtio-gpu 2D** with display-test, on this Mac. No approval needed, and the 3D side builds on it.
2. **K1 and I1** to the owner now, together.
3. **I2, GPUClient's Venus side, VulkanDriversNative**, and Loinnir without the Mali import.
4. **virtio-gpu 3D**, then `loinnir-test` on brimstone: a triangle, a texture and the timeline, each read back. **That is the first frame through Venus.**
5. RadharcGPU with compose-test, then UIGPU.
6. GPUCoreMali and the Mali driver, compiled only.

**A possible shortcut, untested:** on amd64 a sub-window without a cache type may be enough for step 4, because uncached memory there doesn't fault on unaligned access. arm64 needs the cache type.

**For the owner:** K1; I1; and whether rv64 and OOM stay as §12.2 has them. I recommend yes to K1 and I1. I'm stopping here.

### 12.12 Deleting Croi from the branch: the plan (2026-12-23, read at 18ff9c91)

Not started. Sizes are counted, "builds and passes" is expected and not seen.

#### Slice 8: deleting Croi from the branch (plan, nothing built)

- **Read at:** athanor-next `18ff9c91`. athanor-stdio `c579556f` isn't in it; where that matters, the text says so.
- **How:** `git grep` and `git ls-tree` at that commit; Package.swift's target paths read from its text; what Athanor compiles from
  athanor-stdio's `build.ninja` and dependency files, both arches, then checked against 18ff9c91's CMake text.
- **Not run:** no build, no test. "Builds and passes" below is what I expect, not what I saw.
- **Every file that goes:** `deletion-files.txt`, beside this file.
- **§12.8 of the scope doc isn't the deletion** (it is the Kit port). §7 only says "Then Croi is deleted".

##### 0. Summary

| | Files | Lines |
|---|---:|---:|
| Goes, whole files | 341 | 86,007 |
| Goes, parts of files that stay: `CMakeLists.txt` (about 800), `boot/Loader/Main.swift` (about 370), `enter.S` on amd64 and arm64 (about 210) | 4 edited | about 1,380 |
| **Total out** | **341** | **about 87,400** |
| The owner's: `docs/kernel` except rules.md | 12 | 7,018 |
| The owner's: `vx bench --zircon` | 5 | 761 |
| Waits for the speed pass: icount (9 files, 1,785) and `tools/qemu.sh` (443) | 10 | 2,228 |
| Moves: the ABI headers the hosted Sys needs | 20 | 2,541 |

172 rows leave IMPORTS.tsv; 47 rows leave risk.tsv.

**Two findings to settle first**
1. **`kernel/CMakeLists.txt` (1,592 lines) is also the userland's recipe.** 72 of its and the tier 1 files' program names appear in no
   Athanor CMake file. Some are tests that go or names done another way; the rest are the K1 and Sky1 drivers, mali, vpu, zhouyi,
   virtio-gpu, xhci, ehci, sdhci, the GPU tests and the ports. Their sources stay; how they are built would be gone from the branch.
2. **`-DCROI_KERNEL=croi` can't build here any more.** Its CMake names `user/lib/loader/Bootfs.swift` and
   `drivers/devmgr/devmgr.manifest`, which are gone. So deleting it loses no working build, only the recipe.

##### 1. What goes

Referrers leave out the group itself, `docs/` history, IMPORTS and risk.

| # | Group | Files | Lines | Imports rows | Who still refers to it |
|---|---|---:|---:|---:|---|
| 1 | `kernel/`: Kernel, arch, CMakeLists | 194 | 54,875 | 143 | the root CMake's Croi half; Risk.swift's `buildFiles`; comments in `tools/bench`, `system/sys/tests/ReviewTests.swift`; `.claude/agents/clean-room-implementer.md`; RiskTests' sample rows (text only) |
| 2 | `kernel/include`'s private headers (module CKernel) | 13 | 758 | 12 | only `kernel/` |
| 3 | `user/userboot`, `user/m2`, `user/vdso`, `user/lib/image` | 10 | 1,977 | 8 | `kernel/CMakeLists.txt`; m2 by name in `tools/hardware/lib/Native.swift`, `RemoteTestCommand.swift`, `ZirconCommand.swift`, `vx-remote(1)` |
| 4 | `usertest.c`, `user.ld`, the swift-test program and 23 files of Croi suites | 26 | 9,810 | 3 | `kernel/CMakeLists.txt`, `CheckNoSelfTests.cmake`, CLAUDE.md |
| 5 | `tests/syscall-statuses`, `CheckSyscallStatuses.cmake` | 4 | 369 | 0 | root CMake; Athanor has `call-statuses.txt` |
| 6 | `cmake/`: CheckAtomicsAreAmos, CheckKernelSize, CheckNoArc, CheckNoOptionSet, CheckNoSelfTests, WriteRelease | 6 | 143 | 2 | `kernel/CMakeLists.txt`; performance.md, rules.md |
| 7 | `boot/tests/*.sh`, `services/cpu/tests/boot-*.sh` | 10 | 1,412 | 0 | root CMake; `install-check(8)` |
| 8 | `lib/`: cbs, channellife, chunked, clock, dmalife, handletable, mutexlife, portlife, quiesce, supplylife, tasklife, tlblife | 30 | 6,100 | 0 | `kernel/`; Package.swift (12 libraries and their tests) |
| 9 | `man/2`: Croi's calls | 31 | 2,928 | 0 | SEE ALSO in hda(3), k1-pcie(3), manifest(6), linkmap(6), logging(2), gpucore(2), spawn(2), auxv(2), vx-remote(1) |
| 10 | Native tests with an Athanor suite: sys-test, warmboot-test, ipc-test, node-test, pci-test, acpi-test | 6 | 1,559 | 0 | `kernel/CMakeLists.txt`; SwiftPM excludes in Package.swift |
| 11 | Athanor's own dead files: nodeprobe, `lib/supply/src/Supply.swift`, `lib/ring/src/Ring.swift` | 3 | 461 | 2 | `build-user.sh`'s program lists |
| 12 | The loader's Croi path: `BootPageTables.swift` | 1 | 47 | 1 | `boot/CMakeLists.txt`, `Main.swift`'s `bootKernel` |
| 13 | `kernel/tests` (AbiTests, and three files of ABI facts), `kernel/include/module.modulemap` | 7 | 5,568 | 1 | Package.swift; risk rows of `user/include/`, `system/sys/host/` |

Parts of files:
- **`CMakeLists.txt`:** everything after Athanor's `return()`, with `CROI_KERNEL`, `CROI_TESTS`, `CROI_USERBOOT_*` and `CROI_QEMU`.
- **`boot/Loader/Main.swift`:** `bootKernel`, `kaslrEntropy`, `mapping`, `commandLine`, `claimCrashLog`. `findFramebuffer` stays. See the rv64 question.
- **`boot/arch/{amd64,arm64}/enter.S`:** `croi_arch_enter_kernel` and `croi_arch_entropy`. The files stay: Athanor's path calls their other helpers.
- **`cmake/CroiUser.cmake`:** `croi_user_binary`, called only by `kernel/CMakeLists.txt`.

**system/sys has no other Croi half left.** `api`, `backend`, `floor` and `abi` are Athanor's; `host/` stays by decision. What goes there is
the two native tests in group 10. `floor/entry/rv64.S` goes with the rv64 answer.

**Stand-ins:** none left but `kernel-athanor/user/trace` (18 lines, still compiled by `build-user.sh`). Every probe except nodeprobe is started by
userboot, a manifest or a ctest. callbench has no ctest on purpose: it is read on a board.

**Held back from group 4: port, don't delete.** CryptoSuite, GateSuite and PixelsSuite (454 lines) make no Croi call: they run our crypto,
Noise and pixel kernels on the target. They need Athanor's harness (`Check.swift`) in place of `Suite.swift`.

**Not judged:** `system/launch/tests/native/Main.swift` (1,626 lines) and irq-test (294) use Croi's calls. The launch suite and hwprobe
cover parts of them; compare check by check first. They aren't in the count.

##### 2. What stays though it looks like Croi's

| What | Why |
|---|---|
| `kernel/include`: the 20 headers of module CroiAbi (2,541 lines) | The hosted Sys (`system/sys/host/abi`) imports them, and every host test imports that |
| ... of which `shared.h`, `processargs.h` | Also on the device: `crypto/accel/aes.c` (CROI_FEATURE_AES), the floor's `td_native.h` and `user/lib/loader/Linked.swift` (linkmap(6)'s record) |
| `user/include/croi/mmio.h`, `runtime.h` | Drivers' registers (CroiMMIO), programs' C interface (CroiRuntime) |
| `user/include/croi/syscall.h` | `runtime.h` includes it, and so does `td_wire.h`, the C IPC client, which IDLTests compiles. It can go once that client speaks Athanor's calls |
| `system/ipc/host`, `drivers/host/croi`, `drivers/devmgr/host` | The hosts' transport and devices |
| `boot/` otherwise | Athanor's loader; it also uses `croi_mem_range_t` from `lib/handoff` |
| `lib/`: rt, handoff, fmt, pagetables, acpi, fdt, dtacpi, bootentry, bootslot, elf | Linked into the loader; pagetables is also mali's |
| `lib/ring`, `lib/crashlog`, `lib/check` | Node's ring; crashd's record; the model checker of RingCheckTests and MaliCheckTests |
| `ld/image.ld`, `cmake/CroiImage.cmake`, `CroiUser.cmake`, `Edk2.cmake`, `cmake/arch/` | The loader's link and every Athanor program |
| `cmake/Tier1`, `sysroot`, `cxx`, `Glmark2`, `Vkmark`, `VkCts` | No Athanor file includes them yet, but they are the only recipe for tier 1 and the GPU ports. `sysroot.cmake` reads the ABI headers, so it changes when they move |
| The root CMake's devicetree block | Only the rv64 board uses it; goes or stays with rv64 |
| `services/fatfs/tests/make-disk.sh`, `check-disk.sh`, `tools/install-stick.sh` | Athanor's fat, install and slots checks |
| `boot-tls.sh`, `boot-reload.sh`, `boot-devloop.sh` | Croi's scripts, but the only description of three suites still to port |
| `tools/qemu.sh` | `vx icount` and `ports/vk-cts/shards.sh` run it; `vx boot` and `vx bench` don't on athanor-stdio |
| Decisions | Ten cite `kernel/` or `docs/kernel` (D45, 57, 68, 126, 136, 154, 166, 182, 209, 221). Decisions are history: leave the text, say once in provenance.md at which commit the paths can be read |
| `docs/kernel/rules.md` | CLAUDE.md includes it. Must be rewritten for Athanor in the same commit, or every session reads rules for a kernel that isn't there |

##### 3. What moves

**ABI headers** (needed): `kernel/include`'s 20 to `system/sys/host/abi/include`, with their module map. Touches Package.swift (CroiAbi's path,
`abiHeaders`), CroiUser.cmake (8 lines), `build-user.sh` (3), `sysroot.cmake`, 2 risk rows.

**kernel-athanor** (recommended: becomes `kernel/`, last, in a commit of renames only):

| Touches | How many |
|---|---|
| Mentions outside it in code and CMake | 38 lines (CroiUser.cmake 8, Package.swift 6, rest one or two each) |
| Man pages' `src` lines | 35 |
| risk.tsv / IMPORTS.tsv | 60 / 32 lines |
| Inside it | almost none: its scripts find themselves by `$here`, and the depth stays the same |

- `kernel-athanor/kernel/*` would become `kernel/kernel/*`. Flattening it clashes on `tests/` only, but changes `$here`'s depth. I would leave it nested.
- It conflicts with every open branch, so all agents' branches go in first.
- The names `CROI_*`, `croi_user_*` and the ESP's `\croi\` stay. The last is on installed disks.

##### 4. The order

Each commit takes its own IMPORTS and risk rows and its Package.swift targets: `vx loc --check` fails on a row whose file is gone, `vx test --check` on a
risk row or test name that is.

| # | Commit | What it could break |
|---|---|---|
| 0 | **Before anything:** a table of the programs no Athanor image builds, each with its sources and flags from `kernel/CMakeLists.txt` | nothing |
| 1 | Port CryptoSuite, GateSuite, PixelsSuite into an existing boot | that boot's time |
| 2 | Build: root CMake's Croi half, `kernel/CMakeLists.txt`, groups 5, 6, 7, `croi_user_binary` | `boot/CMakeLists.txt` and Risk.swift's `buildFiles` still name what went; release presets (`boot-release` must remain); `install-check(8)` |
| 3 | Loader: group 12 and `Main.swift`'s Croi path; `-D ATHANOR` goes | every boot, on both arches. rv64's loader stops linking |
| 4 | Userland: groups 3, 4, 10, 11 | `Native.swift` and NativeTests judge m2's lines: `vx remote test` must already judge Athanor's image |
| 5 | Move the ABI headers; group 13. Keep AbiTests' trace-ring check, the only one that isn't about the kernel | every host test (CroiAbi's path); every program (include paths); `sysroot.cmake` |
| 6 | `kernel/` and the 12 libraries (groups 1, 2, 8) | Package.swift only, if 2 to 5 are right; ten model-check suites end |
| 7 | Manual: group 9; `Requirements.swift` stops asking for `CROI_SYS_*` pages; `vx loc` counts `ATH_CALL_*` | `vx man --check` unless pages and requirement go together; ManualTests; dangling SEE ALSO; the syscall ceiling (owner) |
| 8 | Docs: rules.md rewritten, CLAUDE.md, architecture §2, syscall-audit, provenance, README, the clean-room agent's brief; `docs/kernel` as the owner says | CLAUDE.md's include of rules.md |
| 9 | Rename `kernel-athanor` | open branches; paths in the agents' own scripts |

- **After each:** both arches build, the host tests pass, `vx man`, `test` and `loc --check`, the base boot. After 3 and 5: all boots.
- **Commit 6 is the big one but the safest**, since nothing builds it by then.
- **Not before:** the exit run. The coordinator's round on c579556f and the branches still open go in first.
- **At the switch:** a change main made to `kernel/` since the branch opened will conflict as "modified here, deleted there": take the deletion.

**For the kernel agent before commit 6:** ten model-check suites cover Croi's own algorithms (handles, tasks, ports, channels, DMA, supplies, TLB
shootdown, mutex). Is each property that Athanor also needs covered by AthanorCoreTests? I didn't compare them.

##### 5. The owner's questions

| # | Question | Recommendation |
|---|---|---|
| 1 | **rv64.** Athanor has none. Keep its loader entry, CMake arch file, presets, devicetree code and board notes, or delete them too? | Keep the devicetree code, `firmware/dts` and notes, which are tested on the host or cost nothing. Drop the presets and the Croi loader path: nothing can boot them |
| 2 | **`docs/kernel`** (12 files, 7,018 lines): delete, or keep as history? | Delete all but rules.md; main's history keeps them. zircon-divergences.md is replaced by §10's short ledger |
| 3 | **`vx bench --zircon`** (761 lines): retire? Zircon is no longer the reference (§10) | Retire |
| 4 | **The syscall ceiling** (D2: 94, "only goes down") counts Croi's calls. What replaces it? | Set it to abi.h's count on that day (38 now), in a decision entry |
| 5 | **Programs with no Athanor build** (drivers, GPU, ports): keep their sources unbuilt until each is ported? | Keep, with commit 0's table. Nothing checks them meanwhile |
| 6 | **`kernel-athanor` becomes `kernel/`?** | Yes, as the last commit |

## 13. Deleting Croi (from 2026-12-23)

Croi goes from this branch in commits of their own; what a later job needs of it is named here by commit and path, not kept in the tree.

### For the kernel that loads anywhere (the owner, 2026-12-23: the first job after the switch)

**Done, 2026-12-24** (§12.5), in Athanor's own way; what follows is where Croi's was.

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
- Today's warm boot copies segments to their link addresses (`kernel/kernel/core/WarmBoot.swift`) and needs the same relocation.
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
19777736; Athanor's own is `kernel/tests/abi-golden.txt`.

### The rest of `kernel/` and its libraries (the sixth commit)

Nothing built them. Eleven libraries held the protocols of Croi's kernel, which its model checks explored: `lib/{cbs,channellife,chunked,clock,
dmalife,handletable,mutexlife,portlife,supplylife,tasklife,tlblife}`, last at cad61867. Athanor's kernel has its own models of the like
(`kernel/kernel/tests/Model`: leases, pins, a domain's end, the shootdown, sleeping, stopping), on the same checker (`lib/check`).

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
