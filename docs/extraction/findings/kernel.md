# Findings: kernel

Paths are in `/Users/jkane/Projects/OS/VectraOS`; `K/` is `kernel/kernel/`. "verified" means both sides were read; "suspected" means one side, or an inference. The clean design is in `docs/design/kernel.md`.

## Authority and lifetimes

### F-kernel-01: design mistake: a lease cannot be narrowed to one device
- What: `DERIVE` divides only the vector budget; a child lease covers all of its parent's pages; `PORTS` ranges are not part of a lease; `STREAM` and `MESSAGE` accept any requester id. Evidence: man/2/ath-lease:119-130; abi.h:130 (op 17, "any other `invalid`"); docs/athanor-exit-note.md:49-61 (devmgr, NVMe and rtc all blocked on a narrower lease).
- Consequence: any holder of a derived lease can program DMA or MSI as any function and map any device. "Hardware is leased" confines nothing between drivers.
- Fix: a lease is an explicit set of resources (MMIO ranges, port ranges, wired interrupt numbers, requester ids, a vector budget, message rights). DERIVE takes a subset. WINDOW, LINE, MESSAGE, STREAM and PORTS check membership. One mechanism for root and child.
- Owner decision: no. Confidence: verified.

### F-kernel-02: design mistake: no DMA confinement, no interrupt remapping
- What: a Stream is a requester id and a pin list; no IOMMU is programmed (abi.h:130 op 6 returns physical addresses less a REACH offset); any MSI-capable device may write any vector (man/2/ath-lease:119). docs/athanor-exit-note.md:92 "no IOMMU (D12)" (an Athanor design decision, not VectraOS's docs/decisions/D012; not read).
- Consequence: every DMA driver is trusted with all memory; the isolation story of a microkernel does not hold.
- Fix: design Stream from day one as an address space (attach returns a device address chosen by the kernel; unattached addresses fault), so SMMUv3, VT-d/AMD-Vi and the RISC-V IOMMU slot in without an interface change. Identity/physical mode is the fallback and `vx hardware`-style tooling lists it as trusted.
- Owner decision: yes (whether an IOMMU is in the first release). Confidence: verified.
- Owner (decision 11, 2026-12-27): an IOMMU is required in v1, SMMUv3 on the Orange Pi 6 Plus; identity mode is not an accepted fallback there.

### F-kernel-03: design mistake: objects end with their maker, not their holders
- What: Sched_Context and Lease end with the maker's domain; a lease granted onward ends when the maker does (man/2/ath-lease:128). Window, Line, Stream, Trap die with the lease. Others (Memory, Signal, Wait_Set, Doorbell) end at last handle.
- Consequence: two lifetime rules to learn and test; a holder's thread can lose its scheduling context while running; a broker cannot exit after handing a lease on.
- Fix: one rule: an object ends at its last handle, or earlier by explicit DESTROY/END by a holder of that right. A supervisor revokes by keeping the parent lease and ending it. Charge (not lifetime) follows the maker's domain budget (F-kernel-17).
- Owner decision: yes. Confidence: verified (behaviour); the recommendation is mine.

### F-kernel-04: design mistake: a domain with no threads lives for ever
- What: man/2/ath-domain:43: all threads ended and nobody killed it: still live; closing the last handle does not end it.
- Consequence: a dropped handle leaks a domain, its memory and its address-space id, unrecoverably.
- Fix: a domain ends when its last MANAGE handle held outside it is closed, or its last thread ends; it reports the exit like a kill.
- Owner decision: no. Confidence: verified (man); code not traced.

### F-kernel-05: bug: a debugger that dies leaves its targets stopped
- What: K/core/Debug.swift:4 lists "the `Stop` capability that a dying debugger releases (stops are released by `resume` only)" as not built. The kind `stop` is declared (K/core/Abi.swift:11) and never made.
- Consequence: a crashed debugger wedges threads; only killing the domain recovers.
- Fix: STOP returns a Stop handle; closing it (including by domain end) resumes. No bare RESUME.
- Owner decision: no. Confidence: verified.

## Waiting and IPC

### F-kernel-06: design mistake: a call cannot be timed out or cancelled once taken
- What: the ipc_call deadline bounds only the time queued; after a server takes it the client waits until reply, token close or its own death (K/core/Ipc.swift, ThreadKill.swift `callState`).
- Consequence: every client of a hung server hangs; userland grows helper threads and kill-the-domain recovery.
- Fix: the deadline bounds the whole call. On expiry the call ends TimedOut, the token goes dead and the server's reply gets Revoked (the machinery exists for kill: `endCall`). Add the same for a cancel from another thread of the caller.
- Owner decision: no. Confidence: verified.

### F-kernel-07: design mistake: thread exit is not waitable
- What: Wait_Set sources are Signal, Line, Endpoint, Domain only (K/core/WaitSet.swift:150-154); `thread_info` is a poll (man/2/ath-thread).
- Consequence: join is polling or a userland convention that a faulting or killed thread never performs.
- Fix: Thread is a Wait_Set source (bit 0 = exited), like Domain.
- Owner decision: no. Confidence: verified in the kernel; how userland joins today not checked.

### F-kernel-08: two mechanisms: several ways to sleep
- What: `addr_wait`, `signal_wait`, `waitset_wait`, `ipc_recv`, plus `thread_info` polling; `addr_wait` keys are private to a domain (Wait.swift), so shared-memory rings cannot use it and must add a Signal or Doorbell; addr waits cannot be watched by a Wait_Set.
- Consequence: each service chooses; a thread cannot wait on a futex and a device at once.
- Fix: keep two: `wait` on an address key (private: domain+address; shared: memory object+offset, needed by any mapped ring) and Wait_Set over objects. Drop `signal_wait` as a call if the Wait_Set path costs no more (measure); otherwise keep it as the one fast path.
- Owner decision: yes (shared-address wait vs Signals-only for rings). Confidence: verified (facts); fix is a judgement.

### F-kernel-09: dead or unfinished: endpoint queue limit and `Busy`
- What: the limit is set to the thread arena capacity (K/core/Ipc.swift:49); `setLimit` (:61) is called by tests only. `Busy` for a full queue (:151) is unreachable.
- Consequence: untested path, an error code in the interface nobody can get.
- Fix: delete the limit. Callers are bounded by thread count.
- Owner decision: no. Confidence: verified.

### F-kernel-10: design mistake: badge table has its own limits and the wrong error
- What: man/2/ath-ipc BUGS: 32 hash pages of 255; skewed values stop at 255 of 4096; a full table answers NoMemory, not Limit.
- Consequence: a server can hit a limit by its choice of badge values.
- Fix: the kernel allocates badge slots and returns the index; the server supplies a 64-bit cookie stored in the slot and delivered with each call. No hash, no skew; full is Limit.
- Owner decision: no. Confidence: verified.

## Scheduling and resources

### F-kernel-11: design mistake: any program may take any priority; no donation
- What: man/2/ath-thread BUGS: no priority ceiling. `addr_wait`'s owner argument (for inheritance) must be 0 (man/2/ath-addr). Deadline kind 2 answers Unsupported (man/2/ath-thread:79). Handover lends the slice only to a same-priority timeshare partner.
- Consequence: any program can starve the services; priority inversion on userland locks; audio has no deadline class.
- Fix: a domain carries a maximum priority, set at creation, never above the parent's. Calls donate the caller's priority to the server thread for the call. Lock waits name the owner and inherit. Deadline class: specify it or leave it out of the ABI.
- Owner decision: yes (deadline class). Confidence: verified.

### F-kernel-12: design mistake: work with interrupts masked that grows with the system
- What: ending a window, and shrinking memory, walk every domain's mappings (K/core/Domain.swift:642 `sever`, :669 `severDevice`; man/2/ath-lease:127). Relevel, CPU-time reads and thread ends walk all threads (K/core/ArenaSizes.swift, comment on Thread).
- Consequence: latency bounds depend on the number of domains and threads; the arena cap (8175 threads) is chosen to hide it.
- Fix: a reverse map per Memory/Window (list of mappings), intrusive per-domain lists for threads. Every masked section has a constant bound, and a test fills the arenas and measures.
- Owner decision: no. Confidence: verified (sever paths); suspected (the other walks, taken from the comment).

### F-kernel-13: design mistake: the call ceiling is met by multiplexing
- What: 38 calls with a ceiling that "only goes down" (docs/kernel/rules.md:17, D227), but `lease` has 21 operations, and `sched`, `mem`, `debug`, `doorbell` take operation numbers (D227:19 says so). K/core/Hardware.swift:3: "the ceiling of 64 calls decided the merge".
- Consequence: the number counts nothing; arguments are untyped per op, rights checks are per branch, and interface checks cannot be generated.
- Fix: one operation = one entry in a single interface description (number, argument types, rights needed, statuses) from which stubs, docs and tests are generated. If a budget is kept, it counts operations.
- Owner decision: yes (keep a ceiling at all; D227 was the owner's). Confidence: verified.

### F-kernel-14: two mechanisms: the panic record and the crash-record format
- What: D191 and `lib/crashlog` define the kernel panic record ("CROICRSH", CRC-32C, sections, registers, backtrace, published by crashd). Athanor's kernel writes its own (K/src/PanicRecord.swift: another magic, FNV-1a, log tail only) and the next boot only prints and clears it. Nothing on the device writes the D191 format (`CrashLog` is imported by crashd and tests only).
- Consequence: kernel panics never reach `/data/crash`; no backtrace (docs/athanor-exit-note.md); the man page and decision describe a system that is not there.
- Fix: one record format, defined once, written by the kernel with registers, backtrace and log tail, left in place for userland to collect and clear through a read-only Memory handle.
- Owner decision: no. Confidence: verified for the two formats; suspected that crashd has no other reader of Athanor's record.

### F-kernel-15: two mechanisms: the ring format is written three times
- What: `lib/ring/ring.h` (C), `lib/ring/Ring/Ring.swift`, and a hand-written producer and header in K/src/Log.swift (own magic and format constants; publishes the slot mark with an acq_rel exchange where the library uses another sequence).
- Consequence: three places to change and only one of them model-checked in each case.
- Fix: one Vestra ring module, compiled into the kernel and userland, generic over its memory world so the model checker runs it; the log is an ordinary OVERWRITE producer. C consumers get a generated header.
- Owner decision: no. Confidence: verified (three writers); suspected (ordering differences are benign).

### F-kernel-16: dead or unfinished: remnants of Croi's kernel
- What: `lib/quiesce` (panic register-write list, D196) is imported only by its own tests; the kernel side is only in git history (docs/athanor-rework-scope.md, "The panic's list of register writes (kept until the owner decides)"). Object kinds `supply`, `part`, `stop` (K/core/Abi.swift:10-11) are never made. Statuses Stale, Poisoned, BudgetExceeded are never returned by K/core. `croi_` names remain in ring.h and boot paths. `lib/pagetables` is used only by the Mali driver.
- Consequence: a rewrite that follows the tree would rebuild these.
- Fix: carry none over. If the GPU firmware must be stopped on panic, design it then. Page tables belong to the kernel's MMU layer; the GPU's to its driver.
- Owner decision: yes (panic quiesce list). Confidence: verified (statuses by grep of K/core only).

### F-kernel-17: design mistake: no memory accounting, no pressure
- What: man/2/ath-mem:65: the kernel tells no program memory is short, takes no page back, and no domain has a limit. Kernel objects come from the same pool.
- Consequence: any program exhausts the machine; services fail in arbitrary places with NoMemory.
- Fix: a domain has a frame budget, carved from its parent's, charged for pages, page tables and kernel objects; BudgetExceeded is that status. A pressure Signal at thresholds. Eviction stays with pagers.
- Owner decision: yes (scope said account-to-domain budget). Confidence: verified.

### F-kernel-18: language workaround: one 4 KiB frame per kernel object, records as word offsets
- What: Signal, Doorbell, Sched_Context, Wait_Set, Thread records are each a whole frame (K/core/Signal.swift:24, Doorbell.swift:33, SchedContext.swift:31, WaitSet.swift:36) and Endpoint two (Ipc.swift:46-47); fields are numbered words (`Signals` record also holds a Line's words 5-9); arenas are fixed at boot because the slot, not the record, is what is pooled.
- Consequence: a doorbell costs 4 KiB for 4 words; field collisions between subsystems are invisible to the compiler; arena floors cap leases, windows, lines at 510.
- Fix: typed structs in per-type slab pools that grow from the owner's budget (F-kernel-17); generation and pin word in the slab slot. Vestra's layout attributes and `RawCell` cover this.
- Owner decision: no. Confidence: verified.

### F-kernel-19: design mistake: weak and never reseeded randomness
- What: man/2/ath-random BUGS: key held for the whole boot; without an RNG instruction or EFI_RNG the seed is the counter.
- Consequence: predictable keys on a weak machine; no forward secrecy.
- Fix: rekey from the output after each draw (fast key erasure); a HARDWARE-authority op adds entropy (virtio-rng, TPM driver); reads block or fail until seeded from a real source.
- Owner decision: no. Confidence: verified.

## Memory protection and arch

### F-kernel-22: bug: the kernel image is writable and executable, and on arm64 executable from user mode
- What: the image is mapped by 2 MiB blocks with no permission split: amd64 `0x83`, no NX (K/arch/amd64/start.S:58); rv64 `0xcf`, RWX (K/arch/rv64/start.S:35); arm64 RAM blocks with PXN=0 and UXN=0, AP=00 (K/arch/arm64/start.S:161, 244), and each domain root copies them (K/crucible/arm64/Crucible.swift:59-61).
- Consequence: a kernel memory-safety bug is directly code injection; on arm64 user code can branch into kernel text (execute-only, at EL0 privilege, but a layout oracle and unintended surface).
- Fix: link script with page-aligned text (RX), rodata (R), data (RW); kernel mappings UXN on arm64, U=0 everywhere; WXN/CR0.WP set; a boot test walks the tables and fails on any W+X or user-executable kernel page. Guard pages under kernel stacks in the same work.
- Owner decision: no. Confidence: verified (table bits read).
- Verification (second reading, 2026-12-27): confirmed.

### F-kernel-23: design mistake: SMEP, SMAP, UMIP and PAN are never enabled
- What: no code sets them (grep of K/arch, K/crucible, K/src*); amd64 FMASK does not clear AC.
- Consequence: a stray kernel pointer into user space is used or executed. The portable core already reaches user memory only through physical addresses, so enabling them costs nothing.
- Fix: enable all on every core, the same CR4/SCTLR value on boot and secondary cores; test each by provoking it once.
- Owner decision: no. Confidence: verified (absence by grep); firmware may leave some set on the boot core.
- Verification (second reading, 2026-12-27): confirmed for amd64 and arm64. rv64 never sets SUM, so it already behaves as with SMAP.

### F-kernel-24: bug: thread_create does not check `tls`
- What: entry and sp are checked against the user limit, tls is not (K/core/Syscall.swift:361-363); it is written to FS_BASE with `wrmsr` at switch-in (K/core/Kernel.swift:77, K/crucible/amd64/Crucible.swift:220).
- Consequence: a non-canonical value raises #GP in ring 0: any program can panic an amd64 machine. Also, arm64 restores TPIDR_EL0 from the creation value and never saves it, so a user write is lost.
- Fix: refuse a tls outside user space; save and restore the thread pointer as part of the frame.
- Owner decision: no. Confidence: verified (code path); not reproduced.
- Verification (second reading, 2026-12-27): confirmed. Severity high: any program can panic an amd64 machine.

### F-kernel-25: design mistake: no speculative-execution mitigations
- What: no IBRS/IBPB/SSBD, KPTI, CSV2 checks or index masking anywhere in the kernel.
- Consequence: cross-domain reads on affected cores.
- Fix: decide the threat model; at least array-index masking after handle lookup, IBPB or its equivalent on domain switch, and report per-core status.
- Owner decision: yes. Confidence: verified (absence by grep).

### F-kernel-26: bug: smaller arch faults to design tests around
- What (reported by a helper reading the assembly and Crucibles; not re-read by me): no IST for NMI/#DF/#MC, so an NMI in the `syscall` entry window runs on the user stack (K/arch/amd64/trap.S:101, 279); AP trampoline frames freed even when a core timed out (K/src-amd64/Smp.swift:49-53); ITS unmap syncs core 0 and not the target core (K/src/Its.swift:191); ITS map frees an ITT a stalled ITS may still read (:159); warm boot does not check that EnableLPIs cleared and then reuses the tables' memory (:201-214); cache loops step 64 bytes whatever DminLine says (K/arch/arm64/arch.S:47-66); x2APIC cleared without first disabling the APIC (K/crucible/amd64/Crucible.swift:238); TSC-deadline armed without MFENCE (:244, 281); the 8259s not masked.
- Consequence: rare hangs or corruption that QEMU does not show.
- Fix: each gets a line in the arch bring-up checklist and, where QEMU can show it, a test.
- Owner decision: no. Confidence: suspected.

## Documentation drift

### F-kernel-20: doc drift: the exit note against the code
- What: docs/athanor-exit-note.md:81 says leases have no Signal ("STATE is polled") and no owner-death sever; op 19 NOTIFY exists (man/2/ath-lease:91) and leases are severed at the maker's end (man/2/ath-lease:128). :30 and :143 say rv64 is missing and open; docs/kernel/rules.md:3 has it.
- Consequence: the note cannot be used as a list of gaps.
- Fix: the rewrite keeps one gap list, generated from the man pages' BUGS; dated notes are history.
- Owner decision: no. Confidence: verified.

### F-kernel-21: doc drift: stale design limits in comments and interface
- What: K/core/Signal.swift header says "Not yet: watchers (Wait_Set)", which exists. K/core/Hardware.swift:3 speaks of a 64-call ceiling; D227 makes it 38. The support page holds load for 16 cores (man/2/ath-intro:45) while the scheduler and arenas are sized for more.
- Consequence: monitoring is silently truncated above 16 cores.
- Fix: size the per-core array from the core count in the page's header (more pages if needed); limits come from one constants module that the docs are generated from.
- Owner decision: no. Confidence: verified.

## Not covered

- `K/arch`, `K/crucible` and the interrupt controller code were read by a helper (hardware facts, F-kernel-26), not reviewed line by line by me. No review of the arm64 link script or of device quiescing before a warm boot.
- `K/core/Thread.swift`, `Streams.swift`, `CapTable` internals beyond the interface, `FrameTable`, `kernel/lib/{object,memory}`: headers and parts only. Lock ordering was taken from docs/kernel/rules.md and not audited.
- `K/tests` and the model-checker models; kernel user programs; `vx` checks.
- The git history of the kernel was skimmed, not mined; docs/roadmap.md's backlog only in part.
- D12, D196 and D228 were not re-read in full. Performance budgets: docs/performance.md not read.
- No code was built or run.
