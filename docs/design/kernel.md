# Kernel design

The VectraOS kernel, rewritten in C23. `[changed: F-kernel-NN]` marks a departure from the Swift original (Athanor); the reason is in `docs/extraction/findings/kernel.md`. Compatibility with the original is not a goal. Unmarked behaviour is what the original does. This document owns the ring format (§3.11).

## 1. Purpose and scope

A capability microkernel for arm64 (Orange Pi 6 Plus first, and QEMU) and amd64 (QEMU, built and tested from the start to keep the per-arch seams honest), ACPI only, plus a hosted build of the portable core for tests. rv64 keeps its `Machine` slot and joins CI after the other two pass. It provides address spaces, threads, scheduling, memory objects, IPC, waiting, and leases on hardware. It is a setup engine: a job that a shared ring and a doorbell can do is not a kernel operation.

Out, deliberately:

| Out | Where it lives |
|---|---|
| Files, names, networking, drivers, ACPI AML, devicetree interpretation, PCI enumeration | user space |
| UEFI calls (none after ExitBootServices); loading the kernel | loader and boot stage ([platform §4.1](platform.md)) |
| Unix signals, fork | nowhere |
| Page eviction policy and swap | pagers in user space |
| Timers as objects | deadlines on waits |
| Older ABI versions | nowhere |

## 2. Concepts and invariants

### 2.1 Objects

| Object | What it is | Made by | Wait_Set source |
|---|---|---|---|
| Domain | address space, handle table, budget, authorities, max priority | domain_create | dead |
| Thread | registers, FP/vector state, bound to a Sched_Context | thread_create | exited `[changed: F-kernel-07]` |
| Sched_Context | priority, kind, quantum, budget, period | sched_create | no |
| Memory | pages: anonymous, resizable, paged, contiguous or uncached | mem_create | no |
| Endpoint, Badge | call queue; a badge is an endpoint plus a server cookie | endpoint_create, badge_create | has callers |
| ReplyToken | one-shot right to answer one call | recv | no |
| PendingCall | one call in flight; may be cancelled | call_start | replied |
| Counter | u64 value and sticky status: the one timeline | counter_create | threshold |
| Signal | 64 sticky bits | signal_create | yes |
| Wait_Set | registrations of sources | waitset_create | no |
| Doorbell | right to raise fixed bits on one Signal; tells when its last handle goes | doorbell_create | no |
| Stop | a debugger's hold on a thread `[changed: F-kernel-05]` | debug_stop | no |
| Lease | a set of hardware resources `[changed: F-kernel-01]` | lease_root, lease_derive | via notify Signal |
| Window | MMIO range with a memory type | window_create | no |
| Line | one wired interrupt, or 1-32 message vectors | line_wired, line_message | yes |
| Stream | a device's DMA identities and the I/O address space they translate through `[changed: F-kernel-02]` | stream_create | no |
| Trap | a fixed set of firmware and machine functions | trap_create | no |

### 2.2 Handles and rights

- A handle is a u64: 24-bit slot, 40-bit slot generation. A slot whose generation reaches the maximum is retired.
- An entry holds a kind, an object reference (index and object generation) and u32 rights. Rights only shrink.
- Common rights: GRANT (copy or send), DESTROY, INSPECT, DEBUG, MANAGE. Kind rights from bit 8: Domain KILL, MAP, SPAWN; Memory MAP_READ, MAP_WRITE, MAP_EXEC, RESIZE; Window MAP_READ, MAP_WRITE; Endpoint CALL, REPLY; Signal RAISE, WAIT; Counter SIGNAL, WAIT; others at most one. The full table is [M01-1 §2.2](../milestones/lld/M01-1-kernel-abi.md), which also has the operations; §3.3 here is the outline.
- A handle to an ended object answers Revoked; a value never issued or since closed, BadHandle.
- Check order in every operation: handles, then rights, then arguments.
- A table holds 15,456 entries of 32 bytes, grown a frame at a time and charged to the domain.

Lookup returns a typed reference that must be released; `[[nodiscard]]`, the cleanup attribute and a debug-build pin count at kernel exit catch a forgotten one.

### 2.3 Lifetimes `[changed: F-kernel-03]`

| Rule | Applies to |
|---|---|
| Ends at its last handle, wherever that is | Memory, Counter, PendingCall (which cancels its call), Signal, Wait_Set, Doorbell, Sched_Context, Lease, Window, Line, Stream, Trap, Stop, ReplyToken |
| Ends when the last handle with REPLY goes (attenuating it away counts); callers and badges revoked | Endpoint |
| May also be ended early by a right holder, whatever other handles exist | Lease (§4.4), Window, Line, Stream |
| Runs on its own; ends by exit or domain end. Slot freed when over and the last handle closed | Thread |
| Ends by kill, by its last thread ending, or by the last MANAGE handle held by an ancestor domain closing `[changed: F-kernel-04]` | Domain |
| Ends with its parent | Window, Line, Stream, Trap with their Lease; derived leases with their parent |

A mapping holds its Memory, a Sched_Context binding holds its context, and a Stream attachment holds its Memory and forbids shrinking it. A domain's end closes every handle in its table; what has no other holder ends.

An object ends (it answers Revoked and its destructor runs, once) separately
from its slot being freed for reuse (ended, and nothing pins it). One word holds
generation, dead and pins; handles and holds keep one pin between them, so a
slot is never reused under one. A claim by atomic maximum, needed by earlier
designs that ran both ends at once, is not needed
([M01-2 §2.2](../milestones/lld/M01-2-objects.md)).

### 2.4 Domains

Set at creation, never exceeding the parent's: authorities (LOG: write the log; MINT_EXEC: make executable memory; HARDWARE: make the root lease; HEARTBEAT: send the supervisor's heartbeat, §4.5), maximum priority `[changed: F-kernel-11]`, frame budget carved from the parent's `[changed: F-kernel-17]`.

Every frame taken on a domain's behalf (pages, page tables, handle table, kernel objects) is charged to it. Over budget is BudgetExceeded; NoMemory means the machine is out. A domain may bind a pressure Signal with thresholds on its own budget. A holder of a lease that carries the right may bind one for the whole machine ("free memory is short"). The kernel only signals: it kills nothing for pressure, and the page cache is `fs`'s to shrink (decision 20).

### 2.5 Invariants

1. No mapping is writable and executable, in user space or the kernel `[changed: F-kernel-22]`. An access never rises above what the mapper's right allowed (its ceiling).
2. A frame is zeroed before anyone else sees it.
3. A generation is never reused.
4. The kernel reaches user memory through one module, a page at a time, via its physical address, under that domain's lock, refusing what no mapping allows. SMAP/SMEP/PAN are on `[changed: F-kernel-23]`.
5. The support page is at a fixed address in every domain and cannot be mapped over, unmapped or protected.
6. The kernel names no board device by address: locations come from the handoff or a lease.
7. Every status an operation can return is in the interface description and tested `[changed: F-kernel-13]`.
8. Every section with interrupts masked has a constant bound `[changed: F-kernel-12]`.
9. Shared memory is hostile: copy once, validate the copy, never read again.
10. Every user-supplied value that reaches a privileged register is range-checked (entry, sp, thread pointer, debugger registers) `[changed: F-kernel-24]`.

### 2.6 Execution model and locks

Non-preemptible: entered with interrupts masked, one kernel stack per core (with a guard page), no per-thread kernel stack. A blocking operation saves state in the thread record and returns to the scheduler; a wake either writes result registers or rewinds the call to be issued again. Long operations (unmap, supply, sever) work in bounded pieces (64 pages or 2,048 steps) and drop locks between.

Lock order, outer first:

| Chain |
|---|
| Lines → source (signal, line, endpoint, domain watchers) → Wait_Set → run queue → core deadline or thread stop lock |
| address-wait table → domain → memory object → frame table or contiguous pool |
| stream → IOMMU unit → frame table |
| Sched_Context configure → run queue |

Leaves (nothing taken under them): frame table, contiguous pool, object slot, handle table, window table, lease notices, ASIDs, wall clock, domain port list, thread call lock. Never two domain locks or two core locks. No frame allocation, user-memory access or last unref under an endpoint, handle-table or Wait_Set lock. On amd64 and rv64, every spin with interrupts masked serves TLB shootdowns (`relax`), or two cores deadlock; the console lock is exempt (its holder waits for no core).

Aim to make the order checkable: a lock type carries its rank and acquiring needs a token of lower rank. C cannot check this at compile time; a debug build checks ranks at run time.

### 2.7 Portability seam

One protocol, `Machine` (the original's Crucible), implemented for arm64, amd64, rv64 and the host: saved frames, page tables, shootdown, interrupt lines, timer, counter, kicks, console, physical words. The portable core touches hardware only through it. A new member lands with its first use in all four. The build checks that the core has no inline assembly and includes no device header.

### 2.8 Limits

| Limit | Value |
|---|---|
| Handles per domain | 15,456 |
| Domain nesting | 32 |
| Mappings per domain | 8,192 |
| Port ranges per domain (amd64) | 16 |
| Message words / handles | 32 (256 bytes) / 3 |
| Sources per Wait_Set / events per wait / Wait_Sets per source | 63 / 8 / 8 |
| Interrupt line vectors, machine-wide | 252 |
| Pages per attach or supply call | 512 |
| Attachment records per Stream | charged to the domain's budget; no fixed cap |
| Contiguous pool | a boot setting from the platform record, enough for the display (≥ 256 MiB on the board); allocated inside the Stream's reach |
| Scheduling times | one-shot timer; quantum 1-100 ms; budget and period in µs, < 2^32 |
| Cores | 256, one constant in the boot module, excess reported (original: 16 in places) |
| Command line | one limit, one constant in the boot module |

Object counts are bounded by budgets, not boot-time arenas `[changed: F-kernel-18]`. Objects live in typed per-kind slab pools that grow from the charged budget; an index is stable for the life of a slot. (The original sized arenas from RAM, 510 to 65,407 per kind, and spent a 4 KiB frame on each object.)

## 3. Interfaces

### 3.1 Calling convention

| | arm64 | amd64 | rv64 |
|---|---|---|---|
| Instruction | `svc #0` | `syscall` | `ecall` |
| Number | x8 | rax | a7 |
| Arguments | x0-x5 | rdi rsi rdx r10 r8 r9 | a0-a5 |
| Status | x0 | rax | a0 |
| Results | x1-x4 | rdi rsi rdx r8 | a1-a4 |

**Speculative execution** (decision 35): RC1 has no mitigations beyond firmware defaults; this is a hobby system, not hardened. The entry and exit paths are written so that mitigations can be added later `[changed: F-kernel-25]`.

Every register but the result registers is preserved (amd64 `rcx` and `r11` aside). Every wait takes a deadline and a leeway. Deadlines are absolute nanoseconds on the counter clock: 0 is none, 1 is poll (answers WouldBlock). Leeway is how much later the kernel may wake the thread to share a wakeup.

### 3.2 Statuses

| Status | Meaning |
|---|---|
| Ok | |
| BadHandle | never issued, or wrong kind |
| Revoked | the object or the handle's authority has ended |
| NoRights | the handle lacks a right |
| Invalid | argument |
| Unsupported | this machine or build cannot |
| WouldBlock | a poll found nothing |
| TimedOut | deadline passed |
| Canceled | the call was ended by the other side or a cancel |
| Busy | the state forbids it now |
| Limit | a fixed bound |
| NoMemory | the machine is out of frames |
| BudgetExceeded | the domain's budget `[changed: F-kernel-17]` |

No Stale or Poisoned `[changed: F-kernel-16]`.

### 3.3 Operations

One operation, one number, one typed signature; no operation-code multiplexers `[changed: F-kernel-13]`. A single interface description (a table in one file, read by a generator) generates numbers, stubs, the rights table, statuses and man-page tables. Numbers are dense. Until an RC feature freeze (decision 30) numbers may be reassigned at any build, there is no call-count ceiling or baseline, and kernel and programs are rebuilt together; a build stamp refuses a program built for another kernel interface.

| Group | Operations (needed right) | Notes |
|---|---|---|
| handles | close; attenuate (in place); copy (GRANT), optionally into a domain (MANAGE); info (INSPECT) | info: kind, rights; Memory size and flags; Domain id |
| memory | create(pages, flags, max, pager, stream, align); resize (RESIZE); supply (pager MANAGE, source MAP_READ); dirty, evict, fail (pager MANAGE); pressure_bind(own domain or machine, signal, thresholds; machine needs a lease with the right) | §3.5 |
| mappings | map (domain MAP; memory, offset, length, hint, access); unmap; protect | §3.5 |
| threads | create (domain SPAWN, context BIND; entry, sp, arg, tls); set_tls (own thread) → START, INSPECT, DEBUG, MANAGE, GRANT, DESTROY; start; exit(code, clear address); info | sp 16-aligned; amd64 starts at sp-8. Registers zero but sp and arg; FP zero, exceptions masked (x87 CW 0x37F, MXCSR 0x1F80) |
| scheduling | sched_create(kind, priority, quantum, budget, period); configure (MANAGE); info (INSPECT); bind (thread MANAGE, context BIND); yield | §4.2. A program's inherited context has BIND and GRANT only |
| address wait | wait(address, expected, deadline, owner); wake(address, count) | §3.6 |
| IPC | endpoint_create; badge_create; call; call_start; call_result; call_cancel; recv; reply; reply_recv; cancel(thread) | §3.4 |
| counters | counter_create; signal (SIGNAL; value, status); wait (WAIT; threshold, deadline) | §3.6 |
| signals | create; raise (RAISE); wait (WAIT; mask, deadline); doorbell_create (signal MANAGE; ring bits, gone bits); doorbell_ring (RING) | §3.6 |
| wait sets | create; watch(source, mask, cookie; mask 0 removes); wait(buffer, deadline) | |
| domains | exit(code); create(authorities, max priority, budget); kill(code) (KILL); info (INSPECT); fault_bind (MANAGE; endpoint REPLY, cookie; 0 unbinds); watch(endpoint REPLY, cookie) | §4.3. info gives end code, cause (exit, fault, killed), CPU time and pages |
| log | write (LOG); watch(log memory, signal) | §3.8 |
| trace | lease(rings); set_mask | §3.8 |
| random | read; add_entropy (HARDWARE) | §3.10 |
| debug | stop (thread DEBUG) → Stop; get_regs, set_regs (parked, else Busy); mem_read, mem_write (≤32 words) | closing the Stop resumes `[changed: F-kernel-05]`; set_regs never yields privileged state |
| hardware | §3.7 | |

### 3.4 IPC

- A message is a tag, up to 32 words and up to 3 handles (in the last words). Handles are copied, need GRANT, and install all or none; a failure undoes staging and leaves the call where it was.
- `call_start(endpoint or badge CALL, message, deadline)` returns a PendingCall handle. It is a Wait_Set source (ready when replied or ended), `call_result` collects the reply, and `call_cancel` or closing the handle ends it. `call` is start plus wait. Several calls may be in flight on one endpoint from one client.
- The deadline bounds the whole call `[changed: F-kernel-06]`: at expiry the caller gets TimedOut, the token dies and the server's reply gets Revoked. `cancel(thread)` does the same from a sibling.
- When a call the server has taken is cancelled, times out or loses its caller, the endpoint gets a CALL_GONE notice naming the token (kernel-flagged, never dropped), so a held call does not accumulate. There is no wire cancel message.
- `recv(endpoint REPLY)` returns the next call or notice with a ReplyToken and the badge cookie. Kernel-origin messages carry a flag in the received header that no user message can set.
- A ReplyToken is one-shot and not copyable. Closing it unanswered gives the caller Canceled.
- The queue is bounded only by the number of threads `[changed: F-kernel-09]`.
- Badge: the server (REPLY) gives a u64 cookie; the kernel allocates the slot and delivers the cookie with each call. Badges are charged to the domain's budget; there is no fixed per-endpoint cap `[changed: F-kernel-10]`. When a badge's last handle closes, the next recv returns BADGE_GONE (kernel tag 1), ahead of queued calls, never dropped. The launcher mints a service's badges itself and the cookie is a grant-record id ([system](system.md)).
- Handover: a thread woken by a call, reply, notice, raise or ring, with no core idle or a waker about to block in `call`, a fault call or `reply_recv`, goes to the front of the waker's queue and runs for the rest of the waker's slice, only between timeshare contexts of equal priority with no budget, one per core at a time. The caller's priority is donated to the server thread for the call `[changed: F-kernel-11]`.
- Bulk data goes through shared Memory and rings.

In the server library a path that forgets to reply is caught by a debug-build check.

### 3.5 Memory and mappings

| Flag (bit) | Effect |
|---|---|
| eager (0) | pages present at creation |
| exec (1) | may be mapped executable; needs MINT_EXEC, which only bootfs, the launcher and dev push hold. They fill a new Memory through their own mapping and hand out handles without MAP_WRITE |
| resizable (2) | starts empty, up to `max` pages; handle gains RESIZE |
| paged (3) | holes filled by `pager` (an endpoint held with REPLY, and a cookie); handle gains MANAGE; starts empty |
| contiguous (4) | one physical run inside the Stream's reach, eager, aligned 2^align; needs a Stream (MANAGE). Drivers hand such buffers to clients |
| uncached (5) | never mapped cached (amd64 maps cached: DMA is coherent); eager; needs no Stream. User code may do cache maintenance for cached readback |

- Contiguous and uncached memory is not executable, resizable or paged, and is refused as a kernel call buffer.
- The memory type is the object's, fixed at creation, never a mapping's.
- map: hint 0 takes the lowest free range; overlap is Invalid. A touch past the size is a bus fault.
- unmap and protect may split a mapping; if the split cannot be allocated, nothing changes. Cost is per present page, not per range. A long one is done in pieces: other threads may see a mix, and freed addresses may be reused before return.
- A grant of exec synchronizes the instruction cache before returning (arm64 user code cannot). Code written through a second mapping needs a protect on the executable one afterwards. A map or protect that grants exec returns only after every core running the domain will pass a context synchronization before executing from the range: the loader maps code into a process whose other threads are running (system §11.6). That guarantee includes a full memory barrier on each such core, so that what was written before the map is seen as well: replacing a library relies on it (system §11.11).
- resize returns the old size; a shrink unmaps first and is Busy while pages are attached or being supplied; one resize per memory at a time. A shrink sets the size first; the kernel finishes it if the caller dies.
- supply copies up to 512 pages into holes, leaves present pages, supplies zeros for source holes, and returns the count filled.
- Each Memory and Window keeps the list of its mappings, so shrink, window end and lease end visit only real mappings `[changed: F-kernel-12]`.

**Pager operations** on a paged Memory: `dirty(range)` fetches and clears the written set and write-protects again; `evict(range)` drops clean pages; `fail(range)` makes faulting threads get a distinct fault kind at their fault endpoint, with a resume verdict. A dead pager's holes fail the same way.

### 3.6 Waiting `[changed: F-kernel-08]`

| Mechanism | Use |
|---|---|
| address wait | user locks and ring sleeps: compare a word, sleep, wake FIFO |
| signal wait | one thread on one Signal, the fast path |
| Wait_Set wait | one thread on many objects, calls in flight included |
| Counter wait | one thread until a timeline reaches a value or ends |

- Address key: (Memory object, offset), of a writable mapping, so shared mappings meet across domains. Wake releases only waiters present when it began. A nonzero `owner` names the lock holder, which inherits the waiter's priority. (The original has private per-domain keys and no owner.)
- Signal: raise ORs; wait takes the set bits of its mask and clears them, or sleeps. A waking raise hands the bits over in the same step, so none is lost or delivered twice. A raise over many waiters walks in bounded batches and a concurrent raise makes the walk take one more pass (`RaiseModel`).
- Doorbell: raises only its ring bits (nonzero). Its gone bits (disjoint) are raised when its last handle closes, including by domain death. This is the only peer-death notice for shared memory: each side of a channel holds a doorbell for the other. The maker must close its own copy after sending it.
- Wait_Set: one waiter (a second is Busy). Sources are levels and reporting consumes nothing. Sources: Signal (masked bits), Line (vector bits), Endpoint (bit 0: callers queued), Domain (bit 0: dead), Thread (bit 0: exited), PendingCall (bit 0: replied or ended), Counter (bit 0: at or past the threshold, or status set). Events coalesce per source; bits already set show at watch time. An event is 4 words: cookie, bits, kind with bit 32 = source gone, 0.

- **Counter**: a u64 value and a sticky status word in a page waiters map read-only. A SIGNAL holder raises the value and may set the status once (ok, error, gone); the status is written before the value. When the last SIGNAL handle closes, the status becomes `gone`. GPU, audio, display and video hand it around; a driver fence and a graphics timeline are this object.
- **Domain ends** reach a supervisor as DOMAIN_GONE notices on an endpoint (`watch`), with no source limit.

### 3.7 Hardware

A lease is a set: MMIO ranges, I/O port ranges, wired interrupt numbers, DMA identities (PCI requester ids, firmware-named platform streams and platform-record names for masters firmware does not name), a message-vector budget, a mask of Trap functions and whether it may bind machine-wide memory pressure `[changed: F-kernel-01]`. There is no supply object (decision 21): the device manager derives one register lease per (driver instance, supply set) and ends it before it cuts a supply. Every operation checks membership. `derive` takes a subset; vectors come out of the parent's budget and return when the child is severed.

| Operation | Needs | Rules |
|---|---|---|
| lease_root | HARDWARE | everything; also returns the RSDP address |
| lease_derive | parent MANAGE | subset only |
| window_create(parent, base, length, type) | lease MANAGE, or window MANAGE to divide it | types Device, WriteCombine, Cached. Never RAM (ACPI reclaim and NVS excepted: cached and read-only, which is how the device manager reads firmware's tables), kernel, handoff, boot image, an IOMMU unit, an interrupt controller or ITS frame, or config space of a bus the MCFG does not decode. Overlapping a live window of another type is Busy. Never executable |
| line_wired(lease, number, level, active-low, shared) | MANAGE | one holder, or several that all ask `shared` with the same trigger (else Busy); a shared arrival signals every holder; a level line is masked from arrival until all have acked (a holder that ends counts as acked), an edge line is not masked once armed (the IOAPIC drops an edge that arrives while masked); 1 vector; steered round the cores; masked when taken, until its first holder acks |
| line_message(lease, requester, msix, count) | MANAGE | MSI 1, MSI-X 1-32; returns address, data, core per vector. The kernel never masks message vectors |
| line_ack(bits), line_info, line_steer(vector, core) | line | ack before reading the device; steer returns new address/data for the driver to write; Busy (amd64) for a level interrupt in service |
| stream_create(lease, identity) | lease MANAGE | identity: requester id, or an IORT named component (all its streams, one address space). Revoked or Busy if not free |
| stream_attach(memory, range, direction) | stream; MAP_READ to let the device read; MAP_READ and MAP_WRITE to let it write | returns device addresses; pages pinned and private; paged holes Invalid |
| stream_detach(address, pages) | stream | invalidates and waits before unpinning; attaches count, and each is detached by the device address it got |
| stream_exclude(segment, ranges) | the root lease, MANAGE | a PCI segment's host bridge windows, never handed out as device addresses; required, once, before its first stream |
| stream_reach(base, length) | stream MANAGE | narrows the device addresses; Busy while attached |
| stream_notify(signal) / stream_faults | stream MANAGE | fault reports |
| ports_grant(lease, domain, base, count) | lease MANAGE, domain MANAGE | amd64; no handle: a domain keeps them until the lease is severed or it dies, and has each port once (else Busy). Kernel ports (console, PM1a, 0xCF8-0xCFF, the 8259s) NoRights. Others fault as #GP |
| destroy(window, line, stream) | DESTROY | handles become Revoked; unmapped everywhere before return |
| lease_end(gone) / done / state / notify(signal, quiesce bits, clear bits) | DESTROY / MANAGE / INSPECT / INSPECT | §4.4 |
| platform_framebuffer(lease) | INSPECT | base, size, width, height, stride, format |
| trap_create(lease, mask) / trap_call(function) | mask within the lease's | probe, reset, power off, warm boot, trace sampler, set UTC, set core capacity |

Two Stream rules hold everywhere `[changed: F-kernel-02]`: the device address is opaque and chosen by the kernel, and, behind a unit, whatever is not attached faults.

#### DMA confinement: SMMUv3

Required in v1 and part of Orange Pi 6 Plus bring-up (decision 11). Drivers are confined, not trusted. Predecessor kernel notes (`git show 1c150d19:docs/kernel/design/iommu.md`) record an SMMUv3 driver that ran on the board's PCIe unit; the frozen original (Athanor) has none. Its code is not carried over.

| Concern | Design |
|---|---|
| discovery | IORT: units, root-complex id mappings, named components (platform devices), reserved memory ranges (RMR). The boot stage passes the table in BootInfo |
| one interface | a `Machine` IOMMU backend: claim, map, unmap, invalidate, release, drain faults. SMMUv3 is the first; it runs in QEMU arm64 (`iommu=smmuv3`) |
| address space | one stage-1 translation per Stream (4 KiB pages), one context descriptor and ASID; several stream ids may share it |
| stream table | covers every id the IORT routes to the unit, named components included |
| default | a stream nobody claims aborts. Exception: a stream with a reserved range stays able to reach it |
| reserved ranges | identity-mapped in the domain before the claim takes effect; never handed out; overlaps merged, empty or wrapping ones ignored and reported |
| claim and release | rewrite a live entry with no invalid moment (second word first, then the first in one store): a scanning display engine must not fault |
| MSI | the ITS doorbell is mapped in every domain that takes message interrupts; the ITS DeviceID isolates vectors |
| direction | a read-only attach maps the pages read-only for the device (scan-out, sampling) |
| invalidate | unmap, invalidate, `CMD_SYNC`, then unpin. A barrier precedes every command-queue producer write |
| queue failure | a submit waits at most 1 s; past it the unit is wedged: claims refused, invalidations unconfirmed, pages stay pinned. A command error replaces the bad command with a sync and acknowledges |
| faults | the unit's event queue is drained by the kernel, attributed to a stream, counted, and signalled to the stream's holder with address, direction and kind; rate-limited, so a faulting device cannot flood |
| tables | cleaned to memory where the unit is not coherent |
| a unit firmware left enabled | taken over only where the platform record names it (the Sky1's PCIe unit at `0x0B010000`): abort globally, disable, rebuild, enable. Otherwise refused and reported |

The unit's states, structures, take-over, warm boot and failure handling are in [M04-2](../milestones/lld/M04-2-streams-smmu.md).

**Death and freeze.** devmgr creates each Stream from its own lease and keeps a handle. When a driver dies, its attachments stay mapped and pinned (the device writes only into memory no one else can get). devmgr stops and resets the device, then ends the Stream. A device that cannot be confirmed stopped is released to abort: the entry is changed to abort and invalidated, after which its pages may be freed. A requester may get a second Stream only after the first is released. If devmgr dies the machine resets.

**Panic and warm boot.** Before the handover the quiesce list runs and PCI bus mastering goes off. A unit with no reserved stream is left disabled and aborting, so that it touches no memory; one with reserved streams stays enabled over tables in kept memory, which the next kernel adopts ([M04-2](../milestones/lld/M04-2-streams-smmu.md) §4.8). Warm boot is refused while a device could still reach pinned pages.

**Bring-up order.** (1) Stream semantics and the host backend, from the first ABI. (2) SMMUv3 in QEMU arm64, with tests that provoke a translation and a permission fault; virtio devices run behind it. (3) Board: the PCIe unit, before the first board driver that masters the bus (the NIC of the remote loop, then NVMe). No driver is bound to a master behind a unit that failed to come up. (4) The display unit (`0x0B1B0000`, off in firmware, one reserved range: the GOP framebuffer) with the display driver, then the NPU.

**Unconfined masters** (decision 27). A device with no unit in front cannot be confined this way. The IORT puts the NICs and NVMe behind the PCIe unit and the display and NPU behind the display unit. The GPU and video engine translate through their own MMUs, and the board's xHCI hosts and HD Audio are not among the IORT's named components. These are accepted as named exceptions and `status` shows each `unconfined`; check on the board whether USB and audio pass a unit after all. After RC1 the kernel is to own the GPU's and video engine's page tables. Such a master still gets a Stream: attach pins the pages and returns physical addresses, direction and attach records are kept, and freeze and release work as below except that nothing stops the device's accesses, so pages are freed only after a confirmed reset or power cut: a Stream of this kind that ends other than by `destroy` keeps its pages for ever.

**Unknown, to find on the board.** Whether the PCIe unit is enabled at entry (the predecessor's notes say firmware leaves it on; an Athanor boot read it off, in bypass: possibly the boot path); which power domain the display unit sits in (the tables give it no supply); whether the reported event-queue interrupt storm occurs; whether a panic-time abort disturbs the framebuffer.

amd64 (QEMU) is built and tested from the start (decision 31). The backend interface above must fit VT-d and AMD-Vi (per-device tables, a command queue, fault reports, interrupt remapping); no amd64 backend is required for RC1 (decision 28), and until one exists its devices are reported unconfined.

**Panic quiesce list.** `quiesce_register(window, ops)`: bounded WRITE, UPDATE and POLL operations, at most 8 per set and 128 sets, registered by devmgr, removed when the window is destroyed or its lease ends (not when its holder dies or closes it: the device is still as it was left), replayed with no allocation or lock at panic and before warm boot. Built in M4: device pages are mapped in a window of their own, at most 1024, in the part of the kernel's tables that every root shares; a replay waits up to 10 ms for the other cores to halt.

**Trace, pressure and sampling (M4).** `trace_rings` gives the per-core rings, read-only, and `trace_mask` sets the kinds; both, and a machine-wide `pressure_bind`, need a live lease with the right. Rings and bindings already given outlive the lease. The sampler is a Trap function taking a rate in Hz (0 stops, at most 20000); a sample is the user program counter, in the core's ring, with no frames yet.

**Contiguous memory (M4)** is allocated anywhere and refused if the Stream cannot reach it; allocating inside a narrow reach is not built.

### 3.8 Log ring

A kernel-owned Memory holding an OVERWRITE ring (§3.11), format `0x4C4F4701`, 512 slots of 192 bytes: sequence u64, time u64, core u16, severity u8, length u8, domain id u32, 160 bytes of text `[changed: F-services-34]`, and 8 reserved bytes, so that a reader's copy is the whole slot after the sequence (`struct vx_log_record` in `<abi/abi.h>`). The kernel fills time, core and domain. Written by the common ring module `[changed: F-kernel-15]`. `log_watch(signal)` raises a Signal on publish (the original's readers poll).

**Trace.** One overwrite ring per core (§3.11 format), handed out under a lease right, with an enable mask over switch, call, reply, wake, IRQ and fault events; the sampler writes into the same rings. Record layout: [system §13](system.md).

### 3.9 Support page

Read-only, at `0x7FFFFFC000` (Sv39: `0x3FFFFFC000`), sized by core count `[changed: F-kernel-21]`.

| Word | Content |
|---|---|
| 0, 1 | ABI stamp of this build (not a compatibility version), core count |
| 2, 3 | counter Hz, counter kind (1 cntvct, 2 TSC, 3 `time`) |
| 4, 5, 6 | UTC seconds, counter value at it, seqlock |
| 8, 9, 10 | frames total, free, time counted (about 4 Hz) |
| 11 | times any core has left idle, since boot (`idle.wakeups`) |
| 16+ | per core 4 words: sequence (odd while written), busy ns, since (counter value), running (0 or 1) |

Readers retry while a sequence is odd or has changed. Reading time costs no call.

### 3.10 Random

ChaCha20 keyed at boot from the CPU instruction (RNDR, RDSEED/RDRAND), the firmware RNG and the counter. Rekeyed after every draw; reads wait until seeded from a real source `[changed: F-kernel-19]`. rv64 has no usable CPU source in the original, so it depends on the firmware seed.

### 3.11 The shared ring

Used by every byte or record channel in the system, session events included (fixed-size slots; large payloads by reference). Bulk protocols share one submission/completion slot header, defined with the queue library in the system layer. One C implementation for kernel and user space, generic over its memory operations so the model checker runs the same code `[changed: F-kernel-15]`. It makes no system calls; it tells its caller when to ring or sleep. Little-endian.

| Offset | Content |
|---|---|
| 0 | producer line: cursor u64, waiting u32 at +8 |
| 128 | consumer line: cursor u64, waiting u32 at +8 |
| 256 | header, 128 bytes: magic "VRNG" u32 (0x474E5256), version u16 = 1, flags u16, slot_size u32, slot_count u32, format u64, 13 u64 zero |
| 384 | slots |

Setup
- flags: OVERWRITE 1, BYTE_STREAM 2, never both. slot_size a multiple of 8, ≤ 65,536 (BYTE_STREAM > 8). slot_count a power of two ≤ 2^20.
- The creator writes the header into zeroed memory once. Attach copies it once and requires magic, version, flags, slot_size and format to equal what this side expects, and the size to fit the mapping. (`version` is a format marker checked for corruption and mismatched builds, not a compatibility promise; decision 30.)
- Cursors are free-running; index = cursor mod slot_count. One producer, one consumer (OVERWRITE: any number of readers, consumer line unused).
- A side keeps its own cursor privately after attach. Attach also requires producer − consumer ≤ slot_count (new).
- A peer cursor implying more than slot_count used or ready marks the ring broken for good.

Transfer
- Producer: fill slots; store cursor (release); fence(seq_cst); ring if the peer's waiting ≠ 0.
- Consumer: load peer cursor (acquire); copy each slot exactly once; store own cursor (release); fence(seq_cst); ring if the producer waits.
- Sleep: waiting = 1; fence(seq_cst); re-read peer cursor; sleep only if still empty (full), else clear. Clear on wake. No kernel entry while both sides are busy.

OVERWRITE
- Slot begins with its sequence. Write: seq = all ones (relaxed); fence(release); payload from byte 8; seq = cursor (release); publish cursor (release). Never waits.
- Read: a reader starts at the oldest record; if lapped, skips to `tail − slot_count` and counts the drop; keeps a copy only if seq == cursor before the copy and again after fence(acquire); else counts a drop and advances. A stalled writer never stalls a reader.
- Payload copies that race a writer must be word-sized relaxed atomics or volatile, or they are a data race in the language's memory model.

BYTE_STREAM
- Slot: length u32, flags u32 (END 1), bytes. The reader keeps a private copy of the head header, may consume one slot over several reads, and treats a length over the payload or an unknown flag as broken. END is a zero-length slot after the data.

Peer death is not part of the ring: it is the Doorbell's gone bits.

Each side is an opaque endpoint; a slot lent for filling is valid until publish.

### 3.12 Boot interface

- Handoff: the loader-to-kernel record is `BootInfo`, built by the slot's boot stage and defined only in [platform §3.3](platform.md) (it includes the PSCI, IORT, MCFG, SMMU, reserved-region and seed facts the kernel needs). This section says only where it goes and what the first program gets.
- Placement: an 8 MiB kernel region (handoff at +0x10000, image at +0x80000, panic record near the top), at the lowest address ≥ 4 GiB, else the highest below, 2 MiB aligned within one GiB, under 128 GiB; low windows arm64 1-4 GiB, amd64 16 MiB-2 GiB, rv64 2 MiB-4 GiB. Static PIE, RELATIVE relocations only. The boot stage zeroes what it allocates (firmware does not) and on arm64 cleans the image to the point of coherency before turning the MMU off.
- First program: the kernel creates one domain, loads `userboot` from the boot image and passes a domain handle, the boot-image Memory, the log Memory (read-only), the command-line Memory, the node files (read-only) and a read-only page of boot facts (slot, trial, boot partition GUID, warm-boot count, console); priority 5, timeshare, quantum 2, 4-page stack.
- Boot image: 16-byte header (magic 0xA56D3FF9), entries of name length, data length, data offset, 4-byte aligned.
- userboot is the first user process and only starts the launcher, the first service. (The original's is also the probes' bus manager and test driver.)

## 4. Behaviour and state machines

### 4.1 Thread and call

Thread: created → ready → running ↔ blocked → exited.

- Kill stores the mark, then reads the state; sleeping or picking stores the state, then reads the mark (both seq_cst), so one side always sees the other.
- created: claimed and ended. ready: discarded when picked. running elsewhere: kicked, ends at its next kernel entry. blocked: removed from its queue and woken to be discarded.
- Whoever removes a thread from what it waits on owes it the wake, and nobody else wakes it. So a thread a kernel step has in hand is still counted in its domain, which therefore outlives the step.

Call: queued → taken → done → collected, each step under the call's lock ([M02-1](../milestones/lld/M02-1-ipc-waiting.md) §4.1). A token names the call, which is not reused while the token exists, so a reply to an ended call answers `REVOKED`. Model-check kill and timeout against take and reply.

### 4.2 Scheduling

- Per-core run queues, 256 priorities, higher first, FIFO within one. A woken thread goes to its last core if idle, else the least loaded, and preempts at once if it outranks. An idle core steals the last-queued thread of the highest priority from the busiest.
- Kinds: timeshare and fixed. Fixed priority with budget and period is the whole model (decision 10): no deadline class and no statement of "intent". Audio runs at a high fixed priority with a period budget.
- Budget per period, refilled lazily; a throttled thread waits on the deadline queue. configure never refills: a smaller budget cuts the remainder; a context that was unlimited starts whole. bind of a running thread takes effect after its slice.
- Cores have capacity 1-1024; placement prefers faster ones; cores look for better work every 2 ms.
- yield: to the back of its priority, charged for what it used.

### 4.3 Faults, paging, domain death

A fault the kernel cannot fill becomes a call on the domain's fault endpoint: tag 0, words thread, kind, address, pc, sp, syndrome0, syndrome1, flags (bit 0 write), and a handle to the faulting thread. Kinds: 1 unmapped, 2 permission, 3 bus (past size), 4 pager failed or gone, 7 no memory. The reply tag is the verdict: 0 retry, 1 resume at word 0, 2 end thread, 3 end domain with word 0. With no endpoint the domain dies with code `0xFA17 << 48 | address`; a killed domain reports its killer's code, or `0xDEAD << 48` when its last outside handle closed.

A hole in paged memory is a call on its pager: tag 2, words thread, page index, 1, flags (bit 0 write); the cookie names the memory. The pager supplies and replies retry, or fail. A domain that pages its own memory can deadlock itself, and can be killed.

Domain: live → dying → reaping → dead. A thread is counted in before it can be found and out as its last act; a killer counts itself in; whoever takes a dying domain's count to zero claims the reap (`ReapModel`). Reap is iterative: close handles, remove mappings, end owned objects. "Dead" is reported only after everything is given back.

CPU time: one word per thread (time run, minus start while running), moved to the domain at thread end; readings never decrease (`CpuTimeModel`).

### 4.4 Lease

held → quiescing → severing → clear; state only rises. Observers see 0 held, 1 quiescing, 2 clear (severing shows as quiescing).

- First end: quiescing; answers Busy; raises the quiesce bits, and those of every lease derived from it, which go to quiescing too. Holders keep what they have to stop their devices; nothing new is made or mapped (Revoked).
- done, a second end, the gone flag, the parent's severing, or the last handle closing: severing.
- One core severs, others wait. The state rises before anything is taken apart, and every maker re-checks it after making (mappings and ports under the domain lock). Windows are unmapped everywhere, ports removed on every core, lines and streams end as their last in-flight call returns, derived leases at any depth; the parent gets its vectors back.
- clear is reported, and its bits raised, only when no domain has a mapping or port range of it or a descendant. notify on a lease already past held raises at once. The signal is not held.
- Keep the model (`LeaseModel`).

Unplug: the bus driver ends the device's lease with `gone`; drivers get the notify bits, their windows fault, their line sources report gone.

DMA ordering contract for device managers: stop the device, reset it, then end the lease. The Stream is ended last (§3.7, "Death and freeze"). If the device manager dies the machine resets.

### 4.5 Panic, watchdog, warm boot

- One panicker; stop the other cores first (amd64 by NMI; arm64 by an interrupt, which a core running kernel code takes at its next wait or way out). Write one crash record `[changed: F-kernel-14]`: header (magic, version, fresh/shown, length, CRC-32C, sequence, core, time, image and link base, arch) and tagged sections (message, registers, backtrace, log tail, the panicking core's last trace events) in a reserved page range that no boot clears: the last 64 KiB of the kernel region, which the boot stage does not zero. The writer allocates nothing and takes no lock; magic last; cleaned to memory (arm64 `dc cvac; dsb sy`, amd64 `clflush; mfence`). Then halt, or reset with `panic.reset=1`; a trial or unconfirmed boot always resets ([remote-loop](../architecture/remote-loop.md) R7). This section owns the record's layout and place; other pages cite it. On arm64, before a reset or a power off, every other core turns itself off (PSCI CPU_OFF) and is waited for (AFFINITY_INFO) at most 200 ms in all, so that firmware is not asked while it is taking a core down; a core that does not answer is left on and the reset goes on.
- Next boot: the kernel validates and prints it, and passes the region to userboot; user space stores and clears it.
- Stuck report (opt-in, `watchdog=SECONDS`): every unexited thread and what it waits on. Lockup: a core without a tick for 5 s is reported with what it runs and the device memory mapped there (the likeliest cause is a device read that never completes). The SBSA watchdog, armed before the kernel is entered ([platform §4.5](platform.md): two stages of at most 4.29 s at a 1 GHz counter), is refreshed at the points of the boot, then only while all cores tick; while a boot is unconfirmed it also needs the supervisor's heartbeat, but for the first 21 s of uptime while none has arrived. The heartbeat is `heartbeat` ([M01-1](../milestones/lld/M01-1-kernel-abi.md)), by a domain with the HEARTBEAT authority; one older than 5 s is none. A boot is unconfirmed when it is a trial or a warm boot, or the command line has `test.unconfirmed`. `test.mute` has the kernel ignore every heartbeat, which is how a board shows a watchdog reset and an unconfirmed boot expiring. `test.reset2` has arm64 ask for PSCI SYSTEM_RESET2's warm reset before the ordinary one (remote loop §6's experiment). A trial stays so until it is committed: `heartbeat` with `VX_HEARTBEAT_CONFIRM`, by the same authority, says so, one way. A warm boot is never committed, and the kernel ignores it there. From then a panic halts (or resets with `panic.reset=1`; where a watchdog is armed, it resets a halted machine), the watchdog asks for no heartbeat, and the first domain's failure powers off, as in any confirmed boot. The refusal is logged once an episode, `watchdog: not refreshed, no heartbeat`, with or without a watchdog; before the first heartbeat, when the 21 s end. The watchdog is armed by the boot stage and again before a warm boot's jump.
- Warm boot (a Trap function): kernel ELF, boot image and command line from user memory (≤ 64 MiB, ≤ 1 GiB, ≤ the one command-line limit). Stage everything (a refusal gives every page back); stop other cores; replay the quiesce list and stop the IOMMU units (§3.7); take down interrupt-controller state; relocate; jump with a new handoff, counting warm boots.

## 5. Budgets and checks

Limits are only in [platform §5](platform.md). Kernel rows: `kernel.null_call`,
`kernel.ipc_rtt`, `kernel.cross_core_wake`, `kernel.irq_to_driver`,
`kernel.rt_wake_p99`, `ring.rtt_spinning`, `ring.throughput`,
`lock.uncontended_calls`, `idle.wakeups`, `boot.userboot`, `sys.spawn_to_main`.
No running check enforced the kernel ones on the original (they were measured
on its predecessor); the rewrite has a benchmark program from the first
milestone. They report and gate nothing before RC1 stabilisation (decision 14).
The stripped release kernel's size (Athanor: 223-312 KB) and the longest
interrupts-masked section (constant; `[changed: F-kernel-12]`) are watched the
same way.

Correctness: a model checker over the shipped source (pins, ring, signal raise, domain reap, lease end, CPU time); the host `Machine` for the whole core; QEMU boots on arm64 and amd64 (rv64 when it joins); a test that walks page tables for W+X `[changed: F-kernel-22]`; board runs for cache and interrupt behaviour QEMU cannot show.

## 6. Hardware facts worth keeping

Gathered by a helper from the assembly and Crucibles; paths under `kernel/kernel/`. Items marked (inf) are inferences from architecture knowledge, not checked against a manual. Faults in the original are F-kernel-22 to 26, not repeated here.

### 6.1 What the portable core sees

| | arm64 | amd64 | rv64 |
|---|---|---|---|
| TLB invalidation | hardware broadcast | IPI shootdown | IPI shootdown |
| Address-space ids | ASID in TTBR0 | none (CR3 reload) | none (sfence after satp) |
| "Not present" cached? | no | no | may be: on a fault, sfence the page, re-walk, retry |
| Publishing code | clean/invalidate by CTR_EL0 | nothing | fence.i on every hart |
| Non-coherent DMA | DC clean/invalidate | none needed | cbo.clean/flush (Zicbom); uncached only with Svpbmt |
| Saved frame / FP words | 34 / 66 | 22 / 104 | 34 / 34 |
| Thread pointer | system register | MSR | frame register `tp` |
| Syscall restart rewinds | 4 | 2 | 4 |
| Line identity | global SPI number | per core (core×256+vector) | per core |
| User address window | 128-512 GiB | 128-512 GiB | 128-256 GiB |

Shootdown rule (amd64, rv64; `core/Shootdown.swift`): change the PTE before bumping the request count; the target reads the count, flushes, then publishes it. Any wait with IRQs masked, spinlocks included, must service requests and warm-stop requests.

ASID reuse (`core/AddressSpaceIds.swift`): a core leaves the root (ASID 0, ISB) before its thread is seen stopped; `tlbi aside1is; dsb ish` (also drops walk caches); free tables, then the ASID. If any core has 8-bit ASIDs, all are limited to 256.

### 6.2 arm64

| Topic | Fact | Source |
|---|---|---|
| Entry | EL1 or EL2 (UEFI, PSCI CPU_ON). Drop: clear M/C/I/WXN, HCR RW+API+APK, CNTHCTL, CNTVOFF=0, CPTR with TSM/TZ only if features absent, ICC_SRE_EL2, SPSR 0x3c5. VHE-only CPUs unhandled (inf) | arch/arm64/start.S:32-102 |
| MMU | on before compiled code (atomics need Normal cacheable); tables written with MMU off need DSB then DC IVAC; MAIR 0x44ff00; 4K, T0SZ 25; `tlbi vmalle1; dsb nsh; isb` before SCTLR.M; EOS required | start.S:8, 168-220 |
| Per core | CPACR.FPEN, CNTKCTL, MDSCR_EL1=0 (reset unknown), VBAR, core index in TPIDR_EL1 | start.S:105-184 |
| EL0 | wfe runs, wfi traps; the event stream (every 4096 counts) rescues a missed SEV | include/el0.h |
| Return | spsr keeps only NZCV; any ELR is safe | crucible/arm64/Crucible.swift:301 |
| Kernel fault | switch to boot TTBR0 first; count recursion, park on the third | start.S:352-385 |
| Idle and IRQs | PSTATE.I stays set; `dsb sy; wfi`, then read ICC_IAR1 | arch.S:241-244 |
| RAS | ESB and clear DISR at EL0 entry; a deferred SError on SVC rewinds ELR by 4. SError stays masked in the kernel, so a kernel-caused one is blamed on the next thread (inf) | src/Trap.swift:6 |
| Map/unmap | map: `dsb ishst`; unmap/protect: `dsb ishst; tlbi vae1is; dsb ish; isb`; live rewrite without break-before-make is safe only for permission changes (inf) | arch.S:362 |
| Code publish | OR of every core's CTR_EL0 (IDC, DIC, PIPT, line <64): DC CVAU, DSB, IC IVAU or IALLUIS, DSB, ISB; before granting exec | crucible/arm64/Crucible.swift:247-276 |
| Uncached RAM | DC CVAC+IVAC before handing out the NC alias and at release; the cacheable direct-map alias remains (attribute mismatch risk, inf) | core/MemoryObject.swift:99, 228 |
| Timer | virtual, PPI 27; program CVAL not TVAL (TVAL is 32-bit signed); ISB before CNTVCT; level stays up until stopped, so stop before draining; counter×1e9 overflows: split | arch.S:410-419 |
| GICv3 init | CTLR ARE_NS+Grp1NS, poll RWP (bounded); find the redistributor by GICR_TYPER affinity (128K or 256K stride); hvf reads TYPER=0; wake: clear ProcessorSleep; SRE, PMR 0xff, BPR1 0 | src/Gic.swift:12-30; arch.S:245-258 |
| GIC ordering | DSB after IAR1; `DSB ISHST`, SGI1R, ISB to send; Aff0 < 16 only; level SPI: ack, mask, then EOI | arch.S:260; src/Gic.swift:94 |
| Erratum 2941627 | GIC-700 (CIX Sky1): an SPI ended on a core other than its route stays active; match GICD_IIDR, then after EOI `dsb sy` and write ICACTIVER | src/Gic.swift:33, 105 |
| SPI move | disable, wait RWP, reconfigure, re-enable, under a lock | crucible/arm64/Crucible.swift:198-245 |
| ITS | quiesce before setup; one 64K pending table per redistributor; read BASER back; RDbase is address or processor number by TYPER.PTA; MAPC+SYNC, MAPD, MAPTI, INV, SYNC; move: MOVI then SYNC old and new; unmap: DISCARD, SYNC, MAPD invalid; bound every poll; DeviceID from IORT; clean tables and commands to PoC | src/Its.swift |
| EnableLPIs | need not clear once set: tables are never reusable unless read back clear | src/Its.swift:8 |
| PSCI | HVC or SMC by FADT; end a board with SYSTEM_RESET, not OFF | arch.S:99-137 |
| SBSA watchdog | on Sky1 the refresh frame does not refresh: rewrite WOR | src/Platform.swift:16 |
| Warm boot | secondaries CPU_OFF and poll AFFINITY_INFO; copy trampoline out of the image (clean, IC IALLU); clean+invalidate sources and destinations; MMU off; TLBI; copy; IC IALLU; jump | src/WarmStop.swift, arch/arm64/warm.S |
| FP | eager save/restore of q0-q31, FPSR, FPCR; the kernel must be built with no FP codegen | arch.S:457 |

### 6.3 amd64

| Topic | Fact | Source |
|---|---|---|
| Entry | long mode on firmware's identity map; NXE, WP, OSFXSR, MP; the original's loader zeroes .bss (also rv64) | arch/amd64/start.S:69-87 |
| FP | XSAVE with AVX required, XCR0=7, 832-byte 64-aligned area, zeroed header; MXCSR 0x1F80 | arch.S:176-204 |
| GDT | layout forced by syscall/sysret (STAR base 0x18). Return by IRETQ only | trap.S:366-372 |
| Return hazard | non-canonical RIP faults IRETQ in ring 0: zero it if ≥ 2^47; force CS/SS; mask RFLAGS (no IOPL, TF, NT). Apply to every user-supplied register write | crucible/amd64/Crucible.swift:357 |
| Entry hygiene | CLD on every entry; interrupt gates only; thread entry rsp ≡ 8 mod 16 | |
| TSS | per core, full I/O bitmap plus trailing 0xFF; base 0xffff closes all ports | trap.S:14 |
| AP start | trampoline below 1 MiB; INIT, 10 ms, SIPI, 200 µs, SIPI | src-amd64/Smp.swift:42 |
| LAPIC | xAPIC; PAT entry 1 = WC; TPR 0; SVR 0x1ff; no EOI for 255. After a warm boot taken in a trap, EOI every in-service vector or the timer never fires | crucible/amd64/Crucible.swift:236-277 |
| Timer | TSC-deadline (writing 0 disarms) else LAPIC one-shot calibrated on TSC; TSC invariance and sync are not checked | :281 |
| IOAPIC | original hard-codes one at 0xFEC00000, GSI 0: read the MADT instead. Index/data needs a lock; to move: mask, check Remote IRR, rewrite | :323 |
| MSI | 0xFEE00000 \| apicid<<12, data = vector; 8-bit ids without remapping | |
| TLB | no PCID or global pages: unmap = INVLPG locally, IPI others to flush all. The same IPI reloads I/O bitmaps | |
| Caches | DMA and I-fetch coherent; CLFLUSH+MFENCE only for data surviving reset | |
| Reset | 0x06 to 0xCF9; power off by the PM1a port and value from BootInfo | |
| Warm boot | park secondaries in a blob outside the image; temporary identity tables; toggle CR4.PGE; copy | warm.S |

### 6.4 rv64

| Topic | Fact | Source |
|---|---|---|
| Baseline | S-mode, Sv39 (RVA22); AIA (IMSIC+APLIC) required, no PLIC; secondaries by SBI HSM | arch/rv64/start.S:43 |
| Trap | sscratch = per-CPU in user, 0 in kernel; the kernel runs with the user's gp: forbid gp relaxation (inf) or load its own | trap.S:31-44 |
| Return | dummy sc.d to drop any reservation; force sstatus (no SUM, MXR, VS); any pc is safe; ecall advances sepc by 4 | trap.S:68 |
| Per hart | scounteren.TM; senvcfg CBIE = flush, so user cbo.inval cannot expose pre-zeroing data | arch.S:134-162 |
| FP / vector | FS always on, eager save; vector off (state not kept) | |
| PTEs | set A and D up front; Svpbmt types only if present; software bit 8 marks device | |
| MMIO | `fence rw,o` before store; `fence i,rw` after load | arch.S:92-112 |
| Timer | stimecmp with Sstc, else SBI TIME; keep a shadow | |
| IMSIC | clear eidelivery and pending at init; claim by swapping stopei; IPI is an MMIO write to the target file | |
| APLIC | disable all, domaincfg IE+DM; msiaddrcfg is firmware's; re-pend a still-asserted level source with setipnum at unmask; read sourcecfg back | crucible/rv64 :313 |
| Entropy | no usable instruction | |
| Idle | wfi wakes on pending+enabled with SIE=0; then pulse SIE | trap.S:173 |

## 7. Open questions for the owner

1. Last-handle lifetimes for leases and scheduling contexts, replacing "dies with its maker"? (F-03)
2. Donation through calls and lock owners as described? (F-11)
3. Shared-address wait, or only Signals, Doorbells and Counters across domains? Keep signal wait beside Wait_Set? (F-08)
4. Speculative-execution threat model. Decided (35): no mitigations beyond firmware defaults (§3.1).
5. Are breakpoints and an interposed fault endpoint needed at once? Neither was built.

IOMMU scope is decisions 11, 27 and 28, the panic quiesce list 12, memory pressure 20, supplies 21; rv64 follows decision 1.
