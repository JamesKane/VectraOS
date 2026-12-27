# Cross-document consistency

Conflicts and gaps found by reading all nine documents in `docs/design/` together. The design documents were not
edited and the original source was not consulted: where two documents disagree, this page recommends a side.

Type: **a** contradiction, **b** unmet dependency, **c** defined twice, **d** scope disagreement.
Owner: **yes** = the project owner had to decide.

Every entry's **Status** is now *applied* (the design pages say it). Owner
decisions 1-32 ([open-decisions.md](open-decisions.md)) are all folded in; none
is waited on. The entry text records the conflict as found, "Cited" names the
text as it then stood, and where a status says the owner decided otherwise, the
design pages are right. Decisions 29 (RC1 without GPU, NPU, VPU), 30 (no versioning
before a feature freeze), 31 (amd64 kept working) and 14 (only broken builds
block merges until RC1 stabilisation) were made after these entries and
override them.
Decisions 33 to 43 came later still; 33 changes how X-02's loader reloads, and
decision 2 overrides 33 for libraries (the note on 33 in open-decisions.md).
Documents are cited as `name §n` (`kernel` = `design/kernel.md`).

Entries are ordered by how early each blocks the rewrite:

| Stage | Entries |
|---|---|
| Before any code (scope, boot contract) | X-01 to X-04 |
| Before the kernel ABI is frozen | X-05 to X-20 |
| Before the system layer and first services | X-21 to X-28 |
| Before drivers, desktop, graphics, release | X-29 to X-37 |

The requirement table is at the end.

---

## Before any code

### X-01 Arches, boards and firmware sources (d) — owner: yes
**Status:** applied (decisions 1, 31).
**Cited:** decisions §3.6 (D154, D155, D160, D161, D163 keep), §5 Q6; platform §1, §2 limits, §8 Q4; drivers §1, §7 Q3; kernel §1, §2.8, §3.12, §7 Q9; services §3.12; storage §6.
**Conflict:** platform and drivers leave devicetree and the K1 out of the first system; decisions marks the devicetree path "keep"; services §3.12 still takes devicetree operating points. rv64 is a floor of RVA22 in kernel and platform but RV64GC+Zba+Zbb in D155. Core limit: kernel "one constant ≥ 64", platform 256. Kernel command line: 3,071 bytes (kernel §4.5 warm boot) against 3,839 (platform §2).
**Resolution:** first system = arm64 (Orange Pi 6 Plus and QEMU) and amd64 (QEMU), ACPI only. rv64 keeps its `Machine` slot but is not in CI until both others pass. Devicetree, K1 and EHCI deferred; mark D154, D158, D160 to D163 "later". 256 cores, one constant in the boot module; one command-line limit, also there.

### X-02 Shared libraries and hot reload (a, d) — owner: yes
**Status:** applied (decision 2).
**Cited:** system §7.1, §7.3, §11; desktop §3.11, §3.12; storage §4.8; platform §1, §7.3; decisions D92, D124, D195.
**Conflict:** system and platform said static PIE only and plugins as separate processes; desktop kept shared libraries possible and specified in-process reload.
**Resolution (the owner):** shared libraries and in-process hot reload from the first version. system §11 is the one loader design; the other pages refer to it. Its loading rules and its reload of modules are Vestra's draft (decision 33); libraries also reload, by generation, which the draft lacks (system §11.11). The `libraries` launcher resource and the parent-side library step are gone. Vestra has no linking model yet: [vestra-requirements.md](vestra-requirements.md) lists what is needed; [M0](../milestones/M00-toolchain.md) schedules it.

### X-03 C/C++ tier and its consumers (d) — owner: yes
**Status:** applied (decision 3): no C/C++ only because Vulkan is delayed; revisited when Vulkan returns.
**Cited:** platform §1, §7.2, §7.4, §8 Q3; system §8 ("Tier 1 only"), §10; decisions D80; graphics §2 (ports, `vk*`), §4.5, §7 (glmark2, vkmark rows), §6.5 (CTS); desktop §1.
**Conflict:** platform says there is one tier and no C ports. system specifies libc and fdio for ported C/C++. graphics specifies a Vulkan layer "for ports", a GL ES layer built to compare against glmark2, and C-program budgets. With no C tier those layers have no consumer.
**Resolution:** no C/C++ in v1. Keep system §10 as a note, not a work item. Keep fdio only if Vestra's own standard library uses it, otherwise defer with libc. Defer the Vulkan `vk*` layer and GL ES; delete the glmark2 and vkmark budget rows until a port exists (see X-32).

### X-04 The boot interface is defined twice (a, b, c) — owner: no
**Status:** applied.
**Cited:** kernel §3.12, §4.5; platform §2 invariant 8, §3.3, §4.4; storage §3.8 (partition GUID from the loader), §4.7 (`--system`); system §7.3.
**Conflict:** kernel §3.12 and platform §3.3 each define the loader-to-kernel record, with different fields. kernel's has no boot partition GUID, slot, trial flag or typed memory kinds. Storage and update need the GUID, slot and trial flag in user space, and kernel passes userboot only a domain, the boot image, the log and the command line.
**Resolution:** platform §3.3 `BootInfo` is the only definition (add PSCI, IORT, MCFG, SMMU bases, firmware reserved regions, seed); kernel §3.12 keeps only placement and first-program rules and refers to it. The kernel hands userboot a read-only page with the user-visible subset (slot, trial, GUID, warm-boot count, console).

---

## Before the kernel ABI is frozen

### X-05 Synchronous calls against event loops and held calls (a, b) — owner: yes
**Status:** applied (decision 8).
**Cited:** decisions P7 (the one wait covers calls in flight); kernel §2.1 (Wait_Set sources), §3.4, §3.6; system §3.3 (one call in flight per session; cancel "from a second thread or its wait set"), §3.4, §4.4; services §2.1, §3.1 (second `ctl` write while a connect is held); desktop §3.10 ("IPC completion is a source on the one loop"); storage §2.3.
**Conflict:** kernel `call` blocks the thread and a call in flight is not a Wait_Set source, so a client cannot wait for it and cancel it from the same loop. A held read or connect also occupies the whole session, so services' "second write while held" cannot happen. services assumes fibers; system and drivers assume one dispatcher thread per server.
**Resolution:** add one asynchronous call form to the kernel: `call_start` returns a pending-call handle that is a Wait_Set source and can be cancelled; `call` is start plus wait. Allow several calls in flight per session (the txid already exists). Server model: one dispatcher thread per server that may keep reply tokens; fibers are a library convenience over that, not a second model.

### X-06 Cancel and deadline semantics (a, b) — owner: no
**Status:** applied.
**Cited:** kernel §3.4, §4.1; system §2 (deadline "bounds only the wait for a server to take the call"), §3.3, §6 (Tflush), open questions 1 and 8; services §2.1; decisions D84, D137.
**Conflict:** kernel's deadline bounds the whole call; system §2 says only until it is taken. system wants the server to answer a cancel exactly once with the real reply or `canceled`; kernel kills the token at once and the server learns only when its reply gets Revoked. So a server holding a waiting read is never told that the reader left, and held calls accumulate.
**Resolution:** kernel's deadline rule stands. When a taken call is cancelled, timed out or its caller dies, the kernel sends the endpoint a kernel-flagged CALL_GONE notice naming the token (like BADGE_GONE, never dropped). No wire `cancel` kind and no `cancel(txid)` Node method. A client that must know whether a write happened uses an operation that says so.

### X-07 How the launcher learns of deaths, and what a death reports (a, b) — owner: no
**Status:** applied.
**Cited:** system §7.1 (status page), §7.2 (exit record with message and cause), §7.3 (ends, faults and registrations "arrive on one endpoint"); services §2.2 A5, §3.11; kernel §2.1, §3.3 (`info`), §3.6 (Domain dead is a Wait_Set source; 63 sources), §4.3; decisions D72, D232.
**Conflict:** the launcher design removes a 62-service limit by receiving domain ends on an endpoint; the kernel reports them only through a Wait_Set with 63 sources. Kernel domain `info` returns only an id: no end code, cause, CPU time or pages. The exit message has no kernel carrier. The fault message names a `thread` word but gives the handler no thread handle for registers.
**Resolution:** kernel: `domain_watch(domain, badge)` queues a DOMAIN_GONE notice on an endpoint; `info(domain)` returns end code, cause (exit, fault, killed), CPU time and pages; `kill` takes a code; a fault call carries a thread handle. The exit message stays in a user-space status page written by the runtime. No kernel exit string.

### X-08 One timeline, with a peer that can die (b, c) — owner: yes
**Status:** applied (decision 9).
**Cited:** decisions P6, D27, D181; graphics §3.4 ("needs a kernel counter with a gone state"), §3.5, §4.2; drivers §3.9, §3.10 audio `clock() -> (count, signal)`, GPU fence `signalled/error`; desktop §2.3, §3.1 `addImage(timeline)`; kernel §2.1, §3.6.
**Conflict:** every area asks for "the one timeline"; no document defines its layout, and the kernel has no counter. Signal is 64 sticky bits, Doorbell reports death to one Signal, and a shared address wait has no death notice and cannot join a Wait_Set.
**Resolution:** a kernel **Counter** object: u64 value plus sticky status word, mapped read-only by waiters; rights SIGNAL and WAIT; a Wait_Set source with a threshold; status becomes `gone` when the last SIGNAL handle closes. GPU, audio, display and video hand it around; drivers' fence and graphics' status word are this status. kernel §3 owns the definition. The alternative (a Memory page plus one Doorbell per consumer) needs no kernel object but makes every producer manage its consumers.

### X-09 Rings and event queues are defined several times (c) — owner: no
**Status:** applied.
**Cited:** kernel §3.11 ("owns the ring format"); system §3.3 (a different event ring: own header, variable records), §4.5 (NBSQ/NBCQ), §4.6, §13; drivers §3.9 (64-byte SQ/CQ); desktop §3.2 (state slots overwritten in place, edge events, `lost`); storage §2.4 (watch queue 1024); services §3.10 (32, drop oldest), §3.9 (16); system §16; decisions P5.
**Conflict:** the session event ring is a second ring format against P5. Four overflow policies exist (`busy` and coalesce, `overflow` record, `lost`, silent drop-oldest).
**Resolution:** all rings use kernel §3.11. Session events are fixed-size slots (large payloads by reference into the session memory). Bulk uses one SQ/CQ slot header defined once, with per-protocol payloads (Node, port kit). One queue library in the system layer: latest-wins state slots plus counted edge events with a single `lost` record; desktop §3.2 is its model.

### X-10 Scheduling model, deadlines and leeway (a, b) — owner: yes
**Status:** applied (decision 10).
**Cited:** decisions P8, P9, §5 Q1, D98, D181, D221; kernel §3.1 (absolute deadline, no leeway), §4.2, §7 Q3; services §3.12 Q9, §3.13 (admitted deadline reservation); desktop §3.10 (`wait(deadline, leeway)`), §5; graphics §5.2.
**Conflict:** kernel implements fixed priorities with budget and period; principle 9 asks to say scheduling as intent only if implemented; audio wants an admitted deadline; P8 and the SDK want leeway, which kernel waits do not take. "0 idle wakeups" depends on leeway and coalescing.
**Resolution:** fixed priority plus budget/period is the v1 model; drop intent language. Audio gets a high fixed priority with a period budget. Every wait takes (deadline, leeway) from the first ABI. No deadline class, no capacity scaling notice until a measurement asks.

### X-11 Kernel trace events are missing (b) — owner: no
**Status:** applied.
**Cited:** decisions P12 ("trace events from the first version"), D50, D102; system §13 (kernel rings, sampler, one clock); kernel §3.3 (no trace operations; only a Trap "trace sampler"); platform §7.1 (`vx trace`); desktop §5.
**Conflict:** budgets are to be read from trace events; the kernel design has none.
**Resolution:** add to kernel: a per-core overwrite ring (kernel §3.11 format) handed out under a lease right, event kinds for switch, call, reply, wake, IRQ and fault, an enable mask, and the sampler writing into the same rings. Record layout from system §13.

### X-12 Paged memory cannot support the file page cache (b) — owner: no
**Status:** applied.
**Cited:** storage §1.1, §4.2 (mapped stores dirty pages; write-back; eviction; page read error handleable), §5 (`fs.refault_4k`); decisions D131; kernel §1, §3.5 (supply fills holes only), §4.3; system §2.
**Conflict:** the kernel gives a pager no way to learn which pages were written, to write-protect them again, to remove a page, or to answer a fault with an error. A pager that dies leaves "no usable pager" bus faults that end the domain.
**Resolution:** add pager operations on a paged Memory: `dirty(range)` (fetch and clear, re-protect), `evict(range)` (drops clean pages), `fail(range)` (faulting threads get a distinct fault kind, delivered to the fault endpoint with a resume-at-handler verdict). State that pager death makes holes fail the same way. Without these, v1 must have no writable mappings and no eviction.

### X-13 Memory pressure and who owns the page cache (a, b) — owner: yes
**Status:** applied (decision 20): `fs` owns cache and eviction, the kernel adds a machine-wide pressure signal, no kill bands.
**Cited:** kernel §2.4 (per-domain budget and pressure Signal; no operation in §3.3), §7 Q5; storage §4.2, §7 Q2, Q6; decisions D99 (keep bands), D131; system §7.3, open question 4 (pressure bands "not carried"); services §2.3.
**Conflict:** decisions keeps pressure bands, system drops them. storage needs the machine-wide "memory is short" signal; kernel offers only a per-budget threshold and lists no call to bind it. Page-cache pages are charged to `fs`, so its budget must be most of RAM.
**Resolution:** `fs` owns the cache and eviction. Kernel adds `pressure_bind(domain or machine, signal, thresholds)`; machine-wide binding needs a lease right. No kill bands in v1; mark D99 "later". The cache is excluded from `services.rss`.

### X-14 Who may make contiguous and uncached memory, and how much exists (a, b) — owner: no
**Status:** applied.
**Cited:** kernel §2.8 (pool 1/32 of free RAM, ≤ 128 MiB, none under 64 MiB), §3.5 (contiguous and uncached need a Stream MANAGE), §3.7; graphics §3.2, §4.2 (client allocates, driver imports; "≤ 4 GiB, uncached"), Q10; drivers §3.4, §3.10 display (driver allocates), §6.3 (audio carve-out), §6.6 (NPU, < 2 GiB contiguous); desktop §6 (Mali samples only uncached).
**Conflict:** a GPU client has no Stream, so it cannot create the uncached memory graphics tells it to allocate. 128 MiB cannot hold three 4K scan-out images plus NPU, audio and video buffers. Nothing says contiguous allocation honours a stream's reach.
**Resolution:** memory type and physical constraint are separate. Uncached (not contiguous) needs no Stream. Contiguous keeps the Stream requirement and is allocated inside its reach; drivers hand such buffers to clients. Pool size is a boot setting taken from the platform record, default large enough for the display (≥ 256 MiB on the board). Keep user-level cache maintenance enabled (EL0 `dc civac`) for cached readback.

### X-15 IOMMU and the life of a DMA attachment (a, b) — owner: yes
**Status:** applied (decision 11), **against the resolution below**: SMMUv3 is required in v1 and in board bring-up, and drivers are confined, not listed by `trust` ([kernel §3.7](../design/kernel.md)). Masters with no unit in front are accepted and shown `unconfined` (decision 27); no amd64 driver for RC1 (28).
**Cited:** kernel §2.3 (Stream ends at last handle), §2.8 (2,048 records, 512 pages per call), §3.7, §4.4, §7 Q1; drivers §2.2 I3, §3.4, §3.12, §4.3, §7 Q1, Q4; graphics §4.2 (4,096 memory objects per context), §5.3, §8.3; desktop §6 (attach needs write rights); decisions §5 Q2, D74, D146.
**Conflict:** (1) Whether an SMMU ships is open in three places. (2) The kernel releases a Stream at its last handle, so a dying driver releases pins unless devmgr holds a handle and derives the stream from a separate lease; drivers needs a frozen state until reset. (3) `attach` needs MAP_READ and MAP_WRITE, so read-only scan-out or sampling cannot be granted. (4) Record limits are smaller than GPU limits. (5) No invalidate, IOMMU fault report or reserved-region call exists.
**Resolution:** IOMMU interface in v1, SMMUv3 implementation when the first untrusted-client DMA device (NPU, VPU) ships; until then `trust` lists them. devmgr creates and keeps each Stream from its own lease; its handle is the freeze. `attach` takes a direction. Limits charged to budget, not fixed. Add invalidate and a fault notice with the SMMU. Say whether a requester may have a second Stream while a frozen one exists (yes, with the new one disabled until the old is released).

### X-16 Supply leases, shared lines and narrowing (b) — owner: yes
**Status:** applied (decision 21).
**Cited:** drivers §2.2 I4, §3.3, §3.5, §3.6, §3.12, §7 Q2; kernel §2.3, §3.7, §4.4; decisions D169; services §3.7, §3.12.
**Conflict:** drivers needs a window, line or stream to depend on a supply as well as on the device grant; kernel gives each a single parent lease. drivers needs shared wired lines; kernel allows one holder. A lease's Trap permission is one bit, so the time service, power and devmgr cannot be given different functions.
**Resolution:** no second parent. devmgr derives one register lease per (instance, supply set) and ends it before cutting a supply; cross-device supplies are ordering in devmgr. That satisfies I4 with the existing kernel. Add shared-line delivery (all holders notified, unmask when all ack). The lease set carries a Trap function mask.

### X-17 Panic-time device quiesce (a, b) — owner: yes
**Status:** applied (decision 12).
**Cited:** platform §3.8 (`lib/quiesce` drop, F-platform-17), §4.4; drivers §3.12, §4.6, §5; graphics §5.5; kernel §4.5, §7 Q7; decisions D196.
**Conflict:** platform drops the panic quiesce list; drivers and graphics require the kernel to replay it; kernel has no such thing.
**Resolution:** keep it (drivers reports a real failure it fixes). Kernel: `quiesce_register(window, ops)` with bounded WRITE/UPDATE/POLL, at most 8 ops × 128 sets, removed with the window, replayed at panic and before warm boot. Correct platform §3.8.

### X-18 Executable memory (a, b) — owner: no
**Status:** applied.
**Cited:** kernel §2.4 (MINT_EXEC), §3.5 (exec flag at creation), §2.5 invariant 1; system §2 ("sealed"), §4.2 `memory(fid, executable)`, §7.1 (bootfs, launcher and dev push are the only producers); storage §3.7 `memory(write?)`, §4.8 (commands get non-executable copies); desktop §3.11; drivers §3.2 (firmware).
**Conflict:** storage bootfs returns non-executable memory except `lib/`, so a static program could not be started from it. `fs` has no `executable` argument. "sealed" is not a kernel property: rights only shrink per handle, and the producer can keep a writable one.
**Resolution:** MINT_EXEC goes to bootfs, launcher and dev push only. They copy into a new exec Memory, write it through their own mapping, then give out handles without MAP_WRITE. bootfs `bin/` returns that. Drop "sealed": a server trusts the producer, and checks only kernel flags (not resizable, not paged) on client memory.

### X-19 Log record (a) — owner: no
**Status:** applied.
**Cited:** kernel §3.8 (64-byte slots, 40 bytes text, no severity or program, Signal bind with no operation); services §3.8 (sequence, time, CPU, severity, program id, ≥ 120 bytes, wake object); decisions D38, D209.
**Resolution:** 192-byte slot: sequence, time, CPU u16, severity u8, length, domain id, 160 bytes of text; the kernel fills time, CPU and domain. `log_watch(signal)` is a listed operation. services' numbers win.

### X-20 Panic record, watchdog and trial reset (c) — owner: no
**Status:** applied.
**Cited:** kernel §4.5 (halt unless `panic.reset=1`; kernel prints, userboot clears); platform §3.4, §4.2 (panic resets; 120 s commit deadline), §4.5 ("nothing refreshes before the first program starts"); services §3.11.
**Conflict:** the record is described three times; reset-on-panic default differs from what trial boots need; no document says who enforces the 120 s deadline.
**Resolution:** kernel §4.5 owns the record layout and place (inside the kernel layout); others cite it. A trial boot (BootInfo flag) forces reset on panic. The supervisor enforces the commit deadline by rebooting; a hang is the watchdog's job.

---

## Before the system layer and first services

### X-21 Identity, grants and reconnection after a restart (a, b, c) — owner: no
**Status:** applied.
**Cited:** system §2 (badge epoch), §5.1 ("nothing goes through the launcher"; badges naming a path), §7.3 (per-client services via `Clients.open`), open question 2; services §2.2, §2 A1, A2; desktop §2.1 (launcher-issued identity), §2.4; kernel §3.4 (badge has one u64 cookie; 4,096 per endpoint); decisions D100 (reconnect through the launcher), D240.
**Conflict:** services scope net, proc, plumber and factotum by words the launcher passes per client. A client that reconnects to a durable endpoint without the launcher loses them, or the restarted server must remember what it cannot. A u64 cookie cannot encode (path, rights). Grant words exist in three forms (manifest strings, capability rows, per-service trees).
**Resolution:** the launcher keeps each service's endpoint and mints the badges itself (it holds REPLY). The cookie is a grant-record id; a restarted server asks the launcher for the table. Reconnection is then client-to-endpoint with identity intact. A confined subtree is a grant record (path, rights), not a path in the badge. Epochs are not needed: replace system §2's sentence. Raise or remove the 4,096 badge limit (charge to budget).

### X-22 Who supervises and restarts (c) — owner: no
**Status:** applied.
**Cited:** system §7.3 (5 in 30 s with backoff); drivers §3.7 (3 resets in 60 s), §4.2, §5 ("restart storm | launcher"), §2.4; services §2.5; desktop §3.10, §3.14; storage §4.5 (no replay of the request that crashed `fs`); system §5.1 (retry once).
**Conflict:** drivers has devmgr restart driver instances and also names the launcher as the restart checker. Two client retry rules.
**Resolution:** one supervision library (policy and counters) used by the launcher for services and by devmgr for drivers, since devmgr must sever leases between instances. Device reset counting is the class framework's and separate. One client rule: system §5.1; a side-effect-free batch is retried once, so storage's rule holds.

### X-23 Node, the filesystem protocol and names (a, c) — owner: no
**Status:** applied.
**Cited:** system §4.1–4.3 (one batch protocol, fid the only open object, "names compare as bytes", "one enum for Node and the filesystem"); storage §2.4 (NFC on every input), §3.7 (typed calls, channels and fids, its own rename, setMeta, `memory(write?)`, a different error list); services §2.1 (a second file-kind server library); drivers §2.1 and graphics §4.2 ("IPC channel", not a kernel object).
**Conflict:** two filesystem protocols, two error lists, two name equalities, and "channel" used for something the kernel does not have.
**Resolution:** `fs` serves Node; query, snapshot and send are a second typed protocol exported as service nodes. One error enum: system's plus `tooLarge, needsIndex, corrupt, locked, busy, readOnly, wouldBlock`. Names compare as bytes in Node; Taisce normalises to NFC before storing and looking up, and says so (a server property). One server library (system §4.7 with services §2.1's file kinds). "Channel" means a session (system §3.3); define it once.

### X-24 Settings, grants and the lock flag (a, c) — owner: yes
**Status:** applied (decision 13).
**Cited:** system §16 (a settings service is sole writer, on `/data`; grants there; it holds trials); desktop §2.2 invariant 8, §3.6, §3.7 ("library/service" owns layers; compositor enforces the trial), §4.6 (lock flag readable before the volume opens), §7 Q2, Q13; system §7.3 (install records); services §3.5 (consent).
**Conflict:** `/data` is the encrypted volume, so the lock flag and pre-unlock settings cannot live only there. Two owners of the trial timer. Grants, consents, install records and trust lists each have their own store.
**Resolution:** system §16's service owns settings, layers and the trial timer (the compositor only asks and confirms). One small trusted store, outside the encrypted volume (on the system partition, launcher-writable only), holds the lock flag, app grants and install records. factotum consents and gate trust stay with their services.

### X-25 Unlock, passphrase prompts and the lock screen (a, b) — owner: yes
**Status:** applied (decision 22).
**Cited:** storage §1.1, §4.6 (`keyd`, port 17021), Q9; services §1 (no keyd), §3.3, §3.5 (factotum opens the window system's `lock` file), §3.6, Q4; desktop §3.6 (typed `lock` client verifies the password itself), §4.6 (compositor serves no client until the volume opens); system §7.3 (a locked tree must not block boot).
**Conflict:** `keyd` appears in no service, desktop or launcher design; the headless/console case has no prompter. factotum's lock-file behaviour does not match the typed lock interface. "Serve no client" against "do not block boot".
**Resolution:** `keyd` is a service in services.md, using the trusted prompt when the compositor is up and the console otherwise; the compositor may serve the prompt only. factotum is the lock client of desktop §3.6. Boot continues for everything not needing `/data`. Swarm unlock deferred (X-26).

### X-26 Swarm, unlock and replication in the first release (d) — owner: yes
**Status:** applied (decision 5).
**Cited:** storage §1.2, §7 Q9 (defer swarm unlock and send/receive); services §3.3–3.6 (specified in full); decisions D152, D153 (keep); system §6.
**Resolution:** v1 has gate (export, import, session) and static trust. Swarm membership, unlock answering and send/receive are deferred; keep the key-slot type and subvolume format.

### X-27 Two front doors on the network (c) — owner: no
**Status:** applied.
**Cited:** system §6 (`9gate`, prologue `9gate`, extensions `9P2000.vx`), §7; services §3.3 (one `gate`, prologue `vectra gate 1`, port 17019); decisions D75, D77, D151.
**Resolution:** services §3.3 is the design (one program, one handshake, service selector). system §6 keeps only the 9P mapping and refers to it. One prologue, defined there.

### X-28 Who writes crash records and serves /proc (c, b) — owner: no
**Status:** applied.
**Cited:** system §7.3 (launcher is every domain's fault handler and keeps records); services §1, §3.11, Q5 (a `crash` service holding the exception channel, or the launcher); kernel §3.3, §4.3; decisions D191, D218.
**Resolution:** launcher handles faults and writes records; no `crash` service and no hold in v1. `/proc` is the launcher's. For `/proc` it needs X-07's `info` and a way to stop a domain: add `domain stop/resume` with DEBUG, or drop `ctl stop/start` from v1 (recommended: drop).

---

## Before drivers, desktop, graphics and release

### X-29 Input: one service or kbdfs plus mouse (a, c) — owner: no
**Status:** applied.
**Cited:** desktop §1 (an input service owns layout and repeat), §3.2, §3.7; services §1, §3.9, Q6; drivers §3.10 (driver → "input service"), services §2 A3; decisions D83.
**Resolution:** one input service (desktop's and drivers' view, services' own recommendation). It serves `cons`, `kbd` and `mouse` as text views.

### X-30 Terminal stream, interrupt and process groups (b) — owner: no
**Status:** applied.
**Cited:** desktop §3.13 ("one kernel/SDK byte-stream object" with raw mode, size, interrupt events); services §3.9 ("if the kernel has none, the feature is not declared"); system §7.2 (notes), §8 (stream rings); kernel §1 (no signals).
**Resolution:** no kernel object. A terminal stream is a system-layer protocol over two byte-stream rings plus an event queue (X-09). Interrupt is a note delivered by the launcher to a process group; the group is a launcher concept. Correct desktop's "kernel/SDK".

### X-31 The GPU driver interface (a, c) — owner: no
**Status:** applied; the Mali interface comes after RC1 (decision 29).
**Cited:** drivers §3.9 (port kit used by GPU submit; host-allocated or attached buffers), §3.10 GPU (`buffer`, context lost on group fault), Q5; graphics §4.2 (no driver-side allocate; one asynchronous submit; timelines), §5.3 (fault makes the group or VM's groups lost).
**Resolution:** graphics §4.2 is the Mali interface; it uses the port kit's session, quota and teardown rules but not its SQ/CQ. No driver `buffer` call. A group fault loses that group; an MMU fault loses every group of the VM; the core maps either to sticky device `lost`, which gives drivers' "context lost" at the API.

### X-32 Venus, GL ES, Vulkan and the CTS (d, b) — owner: yes
**Status:** applied (decision 4).
**Cited:** graphics §1, §2, §4.3–4.6, Q3, Q5, Q6, Q11; decisions D121, D174, D183, D205, §5 Q5; drivers §3.10 GPU (no virtio-gpu 3D class); kernel §3.5, §3.7; platform §7.4.
**Conflict:** graphics keeps a Venus backend as the only GPU path without the board, but drivers defines no virtio-gpu rendering interface, and the kernel cannot give a client memory that is a device BAR (host-visible blobs). Vulkan and GL ES depend on X-03.
**Resolution:** v1 = core library and Mali; CPU rendering under QEMU. Defer Venus, GL ES, the `vk*` layer and CTS. If Venus is kept, first add a virtio-gpu class to drivers.md and a kernel "Memory over a window" object.

### X-33 Installer (d) — owner: yes
**Status:** applied (decision 6); updating over a session is in.
**Cited:** platform §1, §3.6, §8 Q1 (deferred; `vx disk` on the host); decisions D185, D192, D204 (keep); system §1; storage §4.6 (volume created by "image build or install"), §3.8.
**Resolution:** defer the on-device installer (platform). Keep its rules in platform §3.6 and the A/B layout from the first image. `vx disk` creates the encrypted volume and slots.

### X-34 Release scope of the desktop and services (d) — owner: yes
**Status:** applied (decision 7): [scope.md](scope.md).
**Cited:** decisions §5 Q7; desktop §1, §3.14 (full program list), §4.9, §3.6 (capture); drivers §1 (video, accel); graphics §9 (decoders, "confined translator process" no service design owns); services §1.
**Conflict:** no document states one first cut; each area's "out" list was chosen alone.
**Resolution:** write `architecture/scope.md` before the plan. Suggested first cut: compositor, input, toolkit, text, terminal, rc, deskbar, tracker, preferences; defer capture, notices, inspector, about, guide, video, accel, camera, codecs beyond PNG.

### X-35 Budgets: mechanism and numbers (a, c) — owner: yes
**Status:** applied (decision 14), **going further than the resolution below**: until RC1 stabilisation only a broken build blocks a merge; counts and sizes report too. Platform §5 is the only budget table.
**Cited:** decisions P11, §5 Q4; platform §5, §4.6 (timing on hardware only); kernel §5; system §9; storage §5 ("boot test or host bench that fails CI"); services §5; desktop §5, Q14; drivers §5; graphics §7.
**Conflict:** figures differ (round trip 1 µs target, 1.6 µs, 2.45 µs limit; cross-core wake 2 µs against 3.3 µs), and some documents fail CI on timings platform says may only be judged on a board.
**Resolution:** platform §5's table is the only one; areas name rows, not limits. Counts and sizes gate merges; timings come from the board and block releases. Initial limits are the kernel's targets, reported only until first recorded.

### X-36 Audio stream parameters (a) — owner: no
**Status:** applied.
**Cited:** drivers §3.10 (8 periods of 1024 frames, lead 2, `clock()`); services §3.13 (period 256, renders 2 periods beyond the device).
**Resolution:** the driver publishes constraints and a default; the mixer asks for 256 × 8 and accepts what `prepare` returns. One text, in drivers.

### X-37 Small naming and numbering items (a) — owner: no
**Status:** applied: [names.md](names.md).
**Cited:** platform §8 Q7 (`vectra` prefix), decisions D12; storage §4.6 (17021); services §3.3 (17019, unlock port unnumbered); kernel §3.12 ("userboot only starts the launcher") against system §7.3 ("first user process").
**Resolution:** `architecture/names.md`: product prefix, ESP directory, ports, magic numbers. userboot is first; the launcher is the first service.

---

## Requirements on the kernel

Status: **Met**, **Partial**, **Missing** (kernel.md does not say it or says otherwise). Every Partial and Missing row is a change to kernel.md or a deliberate refusal.

| R | Requirement | Required by | kernel.md when found | Status now | X |
|---|---|---|---|---|---|
| R-01 | Bounded call deadline, sibling cancel | system §3.3, decisions P7 | §3.4 | Met | 06 |
| R-02 | Calls in flight as wait sources; several per session | decisions P7, desktop §3.10, system §3.3, services §3.1 | §3.6 | Met | 05 |
| R-03 | Server told that a held caller left | services §2.1, system §3.3, gate Tflush | — | Met | 06 |
| R-04 | Reply token may be kept and answered later; dropped = canceled | system §3.3 | §3.4 | Met | |
| R-05 | Badge-gone notice to server | system §3.3 | §3.4 | Met | |
| R-06 | Peer-death notice on shared memory | system, services, drivers I6 | §3.6 doorbell | Met | |
| R-07 | Unlimited clients and badges per server | system §3.4, services, storage §2.4 | 4,096 badges | Met | 21 |
| R-08 | Domain ends delivered without a source limit | system §7.3 | Wait_Set only | Met | 07 |
| R-09 | End code, cause, CPU time, pages per domain | system §7.2, services §3.11, D232 | `info`: id | Met | 07 |
| R-10 | Fault delivery with thread held and registers readable | services A5, system §7.3 | §4.3; no thread handle stated | Met | 07 |
| R-11 | Stop/resume a process | services §3.11 | per-thread Stop, no enumeration | Refused (no stop/resume in v1) | 28 |
| R-12 | Counter/timeline with sticky status and `gone` | graphics §3.4, desktop §3.1, drivers §3.9 | — | Met | 08 |
| R-13 | Shared-memory ring, model-checked | all | §3.11 | Met | 09 |
| R-14 | Deadline plus leeway on every wait | decisions P8, desktop §3.10 | deadline only | Met | 10 |
| R-15 | Real-time guarantee for audio and frames | services §3.13, desktop §3.3 | priority and budget; no admission | Met (priority and budget; no admission) | 10 |
| R-16 | Priority carried by a capability | decisions D240, graphics §4.2 | max priority, Sched_Context | Met | |
| R-17 | Trace events and sampler | decisions P12, system §13 | Trap sampler only | Met | 11 |
| R-18 | Pager: supply | storage §4.2 | §3.5 | Met | |
| R-19 | Pager: dirty tracking, eviction, error reply | storage §4.2 | — | Met | 12 |
| R-20 | Memory-pressure notice, machine-wide | storage §4.2, Q2 | per-domain, no call | Met | 13 |
| R-21 | Per-domain budgets and charging | graphics §3.2, decisions D232 | §2.4 | Met | |
| R-22 | Uncached memory without a Stream | graphics §3.2, §4.2 | refused | Met | 14 |
| R-23 | Contiguous memory large enough and inside a reach | drivers §3.4, §6 | ≤ 128 MiB; reach unstated | Met | 14 |
| R-24 | User-level cache maintenance | graphics Q2 | unstated | Met | 14 |
| R-25 | Lease as explicit set; derive subset | drivers §3.3, §3.12 | §3.7 | Met | |
| R-26 | Lease end severs windows and lines, separate stream lease | drivers §4.3 | §4.4 | Met | |
| R-27 | Supply dependency removes windows before power cut | drivers I4 | by lease nesting only | Met | 16 |
| R-28 | Narrowed firmware functions (clock, reset, capacity) | services §3.7, §3.12 | one Trap bit | Met | 16 |
| R-29 | Shared wired line demux | drivers §3.5 | one holder | Met | 16 |
| R-30 | IOMMU backends, invalidate, fault report, reserved regions | drivers §3.4, §3.12 | interface only, open | Met (SMMUv3) | 15 |
| R-31 | Frozen attachments after driver death | drivers I3, graphics §5.3 | only if a handle is kept | Met | 15 |
| R-32 | Read-only (directional) DMA attach | desktop §6, graphics | needs read and write | Met | 15 |
| R-33 | Attach records for GPU-scale use | graphics §4.2 | 2,048 | Met | 15 |
| R-34 | Panic quiesce list | drivers §4.6, graphics §5.5 | open question 7 | Met | 17 |
| R-35 | Executable memory by authority; W^X | system §7.1 | §2.4, §3.5 | Met | 18 |
| R-36 | Log record with severity, program, long line, wake | services §3.8 | 40 bytes | Met | 19 |
| R-37 | Boot facts in user space (GUID, slot, trial) | storage §3.8, platform §4.2 | not passed | Met | 04 |
| R-38 | Reset on panic during a trial | platform §4.2 | command-line option only | Met | 20 |
| R-39 | Watchdog refresh, warm boot, panic record | platform §3.4, §4.4–4.5 | §4.5 | Met | 20 |
| R-40 | Kernel entropy for user space | system §12, storage §4.6 | §3.10 | Met | |
| R-41 | Wall clock in the support page; set by a holder of the right | services §3.7 | §3.9, Trap | Met | |
| R-42 | Device BAR shared with a client as memory (Venus) | graphics Q11 | — | Deferred | 32 |
| R-43 | Exec map into a running domain is safe on every core (context synchronization) | system §11.6 | §3.5 | Met | 02 |
| R-44 | Thread pointer set at creation and by the thread itself | system §11.2, §11.5 | §3.3 `tls`, `set_tls` | Met | 02 |
| R-45 | One executable Memory mapped by many domains; no exec authority needed to map it | system §11.6 | §2.4, §3.5 | Met | 02, 18 |

## Later passes

Decisions 20-28 and 32 were folded in after the entries above, and the
architecture and design pages were re-read in full. Found and fixed then; none
needed the owner.

| X | Type | Was | Now |
|---|---|---|---|
| 38 | b | masters with no IOMMU (xHCI and HD Audio are in RC1) had no way to get a Stream or device addresses | a Stream that pins and returns physical addresses (kernel §3.7) |
| 39 | b | the node key had to be readable for a session, but no disk driver is in the remote set | the boot stage reads the node files from the ESP and hands them up in memory (platform §3.3, §4.1; decision 25) |
| 40 | a | "system partition" for the trusted store, separate from the ESP in one list | the ESP, `\vectra\store\` (platform §3.1) |
| 41 | b | warm boot builds BootInfo from the running system, which cannot match a changed record | refused on a different stamp; `update` carries the change (platform §4.4; decision 32) |
| 42 | a | a hardware note kept another OS as the default boot entry | until the base image holds a session (decision 23) |
| 43 | a | plans and one finding assumed hardware runs with no person, or a power switch | a person in every hardware run, batched (decision 24) |
| 44 | a | stale: a `version` in session attach, a `hot` manifest word, three boot arches in kernel checks, a fault call with no thread handle | schema hash, `loads`, two arches, handle listed |
