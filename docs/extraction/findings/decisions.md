# Findings: decisions, principles and process

Paths are in the original (`/Users/jkane/Projects/OS/VectraOS`). "verified" means both sides were read; "suspected" means one side, or an inference.
Ordered by how much each shapes the rewrite.

## Contradictions in the design

**F-decisions-01. Scheduling: the principles promise intents and deadlines, the kernel does fixed priority.**
- kind: contradiction
- what: `docs/principles.md` 10 and 11 ("Threads declare intent, never priority"; realtime admission-tested). `docs/architecture.md` §2: "Scheduling is by fixed priority"; `SCHED_CREATE(kind, priority, quantum, budget, period)` (`kernel/kernel/include/athanor/abi.h:106`). D181's amendment: "Athanor gives a program no profile yet, so the mixer runs as an ordinary thread". D98's profile lending assumes deadline profiles.
- consequence: the audio, frame and compositor designs (D98, D179, D181) rest on a mechanism that went away with Croi.
- recommended fix: decide the scheduler model before the call ABI, and write principles 10/11 to match it. Recommendation: priority plus budget/period contexts with admission and lending; express intents as library presets over them.
- needs owner decision: yes. confidence: verified.

**F-decisions-02. "One wait" is several waits.**
- kind: contradiction
- what: principle 9. The ABI has `ADDR_WAIT`, `SIGNAL_WAIT`, `WAITSET_WAIT`, `IPC_RECV`, blocking `IPC_CALL` (`abi.h:111-130`). A wait set watches signals, endpoints and domains only, 63 objects (`man/2/sys-channel`); a call in flight cannot be waited on; "A thread that serves `b` can't call `a`" (same page). The record shows threads used to get round it (D114 a thread per gauge source, D135 a forwarded batch holding the tree).
- consequence: servers need extra threads and lock-order rules; two programs serving each other deadlock unless one calls from another thread.
- recommended fix: asynchronous calls whose completion is a wait-set source; no object limit that forces multiplexing in user space.
- needs owner decision: no (yes if it means changing the Athanor design). confidence: verified for the ABI, suspected for the cost.

**F-decisions-03. The control plane was designed for queued channels; the kernel has none.**
- kind: design mistake
- what: D3, D18, D41, D64 and Node fill 64 KiB, 64-handle messages; Athanor's Endpoint carries 256 bytes and 3 handles (`docs/athanor-rework-scope.md` §4.1). The userland emulates channels as endpoint + badge (`man/2/sys-channel`) and builds a session Memory with request half, reply half and event ring (`system/ipc/runtime/Connection.swift:12,185-228`).
- consequence: two layers of message semantics, and back-pressure patched per server (D213: a hung client could get Radharc killed on Croi).
- recommended fix: design the IPC runtime from the kernel's call shape: small inline call, a session region for large frames, one bounded event ring with back-pressure, cancellation. Keep nothing channel-shaped.
- needs owner decision: no. confidence: verified.

**F-decisions-04. Five or six ways to read a file.**
- kind: two mechanisms
- what: a Node read message; the SQ/CQ bulk ring (D67); the ring on the channel (D103); a pager memory mapping (D131); first bytes with the open (D141, `system/node/lib/Client.swift:89-138`); fids instead of channels for read-only opens (D142, `Namespace.swift:251,636`); FDIO reading the mapping itself (D145, not checked in code).
- consequence: each has its own consistency rule (close-to-open, mapped coherence); known issue 10 (stale bytes after shrink through a mapping) is this class. D103 and D141 to D145 were added for speed, most to get round channel-per-open and a round trip per read.
- recommended fix: one path: open returns a cheap id plus, for regular files, the file's paged Memory; reads are memory reads, writes go through one ring; the server owns size changes and revokes pages.
- needs owner decision: no. confidence: verified that they exist; suspected that one path meets the budgets.

**F-decisions-05. A DMA-confinement story with no IOMMU under it.**
- kind: contradiction
- what: D74 ("every driver host's DMA goes through a real IOMMU"), D168 (trust list), D182 ("Behind an IOMMU the window bounds I/O addresses") against `docs/architecture.md` §2 ("No IOMMU is driven yet, so a device's DMA isn't confined") and `docs/unported.md` (boot-amd-iommu and SMMUv3 suite gone).
- consequence: principle 26 does not hold against any driver that does DMA; the Croi IOMMU code (4.2k lines) is gone.
- recommended fix: the kernel ABI's DMA stream object is translated from day one (SMMUv3, then VT-d/AMD-Vi), with untranslated as the listed exception; boot tests fail without translation where hardware has it.
- needs owner decision: yes (in v1 or not). confidence: verified.
- owner (decision 11, 2026-12-27): SMMUv3 is required in v1; the untranslated exception is accepted and reported (decision 27).

**F-decisions-06. "One ring format", and a second ring anyway.**
- kind: two mechanisms
- what: principle 6 ("nothing else defines one"). `IPCEventRing` is its own byte ring with its own header and skip marker (`system/ipc/runtime/Connection.swift:22-73`); the kernel log's "slots are its own, not this layout" (`docs/architecture.md:116`); plus D61 (Venus) and D180 (hardware buffers), which are justified, and D46's byte mode.
- consequence: the model checker (D43) covers one of them; IPC events, used by every GUI program, are not it.
- recommended fix: one ring library with named modes (records, bytes, overwrite) used by IPC events and the kernel log; only hardware- or protocol-defined layouts excepted, listed in one table.
- needs owner decision: no. confidence: verified.

**F-decisions-07. Two or more text record formats, each chosen "so there is one".**
- kind: contradiction
- what: D86 rejects ndb headers because manifests' directives are the one text format; D109 then makes themes ndb entries because the "system should have one rules syntax". Also TSV records (`docs/*.tsv`), plumb rules, `ctl` lines; D152 adds an ndb swarm file.
- consequence: several parsers for hostile input, and no rule for the next file.
- recommended fix: one record syntax (ndb-like) and one parser for manifests, driver records, themes, swarm and man headers; `ctl` stays verb lines.
- needs owner decision: no. confidence: verified (D86, D109 text).

**F-decisions-08. No single timeline object.**
- kind: design mistake
- what: D27 cut display timelines for counters; D181 makes audio "a counter"; Athanor has no counter, so Sys's `Counter` is a page plus a Signal and D181, D207 were amended in place; Node's doorbell changed with it.
- consequence: principle 8's "timeline fence" is a user-space convention each class restates; who may write the page is per-protocol.
- recommended fix: a timeline kernel object (or one ABI-defined page + signal type with rights) specified before the first device class.
- needs owner decision: no. confidence: verified.

## Lost in the kernel change, or claimed and not true

**F-decisions-09. Kernel tracing and accounting left behind, while budgets and tools assume them.**
- kind: contradiction
- what: principle 14 and D50, D102 against `architecture.md` §2 ("There is no trace of the kernel's own events beyond the samples of trace(8)"). Per-process CPU and memory read 0 until D232 (2026-12-25). D198's GPU priority silently failed on Athanor, so the desktop composed at medium until D240.
- consequence: regressions that no test saw; speed work without the measuring tool.
- recommended fix: the rewrite's first kernel milestone includes trace events, domain accounting and a test for every right a service depends on (a refused grant fails the boot).
- needs owner decision: no. confidence: verified.

**F-decisions-10. "Performance numbers block releases" never held.**
- kind: contradiction
- what: principle 13. `CLAUDE.md:81,106`: bench is "advisory". `docs/roadmap.md`: "No running check judges the budgets that m2 measured"; `docs/freeze.md`: "`vx bench --enforce` can't pass until new runs are recorded". Misses accepted at milestone exits (D122/D107 reload, D123 compose, D124 RSS, D131 refault, D159 ring; V6f closed with a budget open).
- consequence: the list of budgets grows and nobody knows which are real; QEMU/TCG timing is meaningless (D88, D123) and there is one board.
- recommended fix: gates (deterministic counts, sizes, wakeups, traced operation counts) in CI; timing budgets as reports from the board, at most a dozen, judged at release.
- needs owner decision: yes. confidence: verified.

**F-decisions-11. Flaky checks are deleted while the budget stays on the books.**
- kind: design mistake
- what: D107's amendment: "Deskbar's idle wakeups are no longer tested: the check flaked and was removed"; D123 "stay untested"; `CLAUDE.md` "a check that flakes is removed, not retried" against principle 13's "A budget with no check running is not a budget". Known issues 5, 6, 8, 13 are host-timing failures.
- consequence: coverage falls silently.
- recommended fix: assert on traced events under a controlled clock, not wall-clock windows; removing a check removes or marks the budget in the same change.
- needs owner decision: no. confidence: verified.

**F-decisions-12. Host tests compile code that doesn't ship.**
- kind: bug
- what: `Package.swift:196-201` builds `DriverHost` with its Croi backend (`drivers/host/croi`); `docs/freeze.md` "Tests": the shipped `Device.swift`, `DMA.swift`, `Notice.swift` are compiled by no host test. BenchTests reads a file the risk map doesn't know. `docs/unported.md`: nine tier 1 tests don't build.
- consequence: green tests say nothing about the driver runtime in use.
- recommended fix: one backend interface, host fake and native, both compiled from the same upper files; CI lists sources no test or boot compiles and fails.
- needs owner decision: no. confidence: verified.

**F-decisions-13. Decisions recorded as true and not applied.**
- kind: doc drift
- what: D128 records that "the baselines never reached the build" (arch flags empty), found by a review weeks after D51 to D53; D155 (rv64 floor) is decided while `cmake/arch/rv64.cmake:11` still says `rva22u64` (its milestone is unbuilt).
- consequence: later work builds on facts that are false.
- recommended fix: a decision that sets a flag or limit lands with the check that reads it, or is marked `not yet`.
- needs owner decision: no. confidence: verified.

## Process and scope

**F-decisions-14. Built on a kernel that was then thrown away.**
- kind: design mistake
- what: D2 lifted Croi and rejected a new kernel; D20 to D45 trimmed its calls (about 26 decisions, caller edits such as 216 closes in D33); eight weeks later D228 replaced it. The adaptation left IOMMU, trace, debug rings, profiles, programs and many boots behind (`docs/unported.md`, `athanor-rework-scope.md` §5), board runs owed (`freeze.md`).
- consequence: the largest cost in the record.
- recommended fix: freeze the rewrite's kernel ABI (from Athanor plus this list: trace, debug, IOMMU, async call, scheduler model) before writing userland; write userland once, against it.
- needs owner decision: no. confidence: verified.

**F-decisions-15. Two test styles and a suite that outgrew its time box.**
- kind: design mistake
- what: D20 sends new tests to Swift suites and leaves the C usertest to shrink as touched (D21, D136); D88 exists because a full run took several minutes; D165 cannot mutate RingCheck (92 s a run against a 5 min cap).
- consequence: slow feedback; safeguards unmutated where they matter most.
- recommended fix: one test framework; most logic host-testable; each suite has a time budget (seconds) enforced by the runner.
- needs owner decision: no. confidence: verified.

**F-decisions-16. Much design was written for later and not built.**
- kind: dead or unfinished
- what: D7/D92 Wasm (reversed by D176), D57, D62/D63, D90, D95, D96, D175, D177, D205, D206: proposed, unbuilt. D208, D207 classes partly built and not run on Athanor.
- consequence: readers can't tell plan from system; D176 had to retract Wasm from four other decisions.
- recommended fix: design documents cover what v1 builds; everything else is one line in a later list.
- needs owner decision: no. confidence: verified.

**F-decisions-17. Compatibility promises with no users.**
- kind: design mistake
- what: principle 16 ("v1 promises are permanent"), protocol baselines committed beside libraries (D212, D183's metrics); D240 keeps a dead method `grantPriorities` "since a method that goes breaks its baseline". D136 to D138 then argued the opposite rule.
- consequence: dead surface; D208/D181 re-record baselines anyway.
- recommended fix: no baselines or version negotiation before the first release; add with the first user.
- needs owner decision: no. confidence: verified.

**F-decisions-18. The decision log stopped meaning what it says.**
- kind: doc drift
- what: `docs/decisions/README.md` says entries are "never edited after the fact"; 24 files carry "As built" or "Amended" sections (D174's is hundreds of lines). About 35 are still marked proposed, many built (D86, D98, D99, D111, D112, D173, D174). D205 is missing from the index; D197 and D245 don't exist; D227 names `kernel-athanor/`, which is now `kernel/`.
- consequence: the current rule needs several entries read in order.
- recommended fix: in the rewrite, design documents state the present; decisions are short (question, choice, reason, status) and only reference them.
- needs owner decision: no. confidence: verified.

**F-decisions-19. Founding documents contradict later decisions.**
- kind: doc drift
- what: `docs/vision.md:29,43` and D3's title say 9P2000.L; D78, D150 and `architecture.md:148` say 9P2000. vision names the Q8B first (D5); D69 chose the Orange Pi.
- consequence: an implementer picks the wrong dialect.
- recommended fix: one architecture document; vision states goals without protocol names.
- needs owner decision: no. confidence: verified.

**F-decisions-20. Dynamic linking depends on what Vestra hasn't got.**
- kind: language workaround
- what: D124 shares one Swift runtime and Kit among tier 1 programs, to meet a memory budget; D202 then needs "rebuild needed" after updates; principle 24 says apps are single files. `Vestra2/SWIFT-GAPS.md:24,47`: "No dynamic-linking model".
- consequence: a loader, an ABI and an update rule carried for one language's runtime size.
- recommended fix: The owner decided on 2026-12-27 that shared libraries and in-process hot reload are in the first version. Keep D124's aim; specify one loader with interface hashes (system §11) and make Vestra provide a linking model (architecture/vestra-requirements.md).
- needs owner decision: decided by the owner 2026-12-27. confidence: verified (SWIFT-GAPS; Vestra's spec not read).

**F-decisions-21. Breadth ran ahead of the base.**
- kind: design mistake
- what: the GPU alone has a core API, a Vulkan layer, Venus, Loinnir, GLES with a GLSL front end (D183), UIGPU and a CPU renderer (D193), a CTS port (D205); `graphics` + `drivers/gpu` is about 162,000 lines (D206's figure, not recounted) against principle 2. Meanwhile IOMMU, trace and unit budgets were lost (F-decisions-05, -09, -10).
- consequence: principle 2 has no practical force; every kernel change drags this along.
- recommended fix: v1 graphics is the core, one backend, and the CPU renderer; line ceilings per component set before code, not after.
- needs owner decision: yes. confidence: verified for the list; line count unverified.

**F-decisions-22. One board, and its runs queue up.**
- kind: design mistake
- what: `freeze.md`: "Nothing merged since 2026-12-26 has run on the board"; `roadmap.md`: runs owed since 2026-12-09; video, NPU and bus drivers never run on Athanor; GPU faults that "QEMU can't show".
- consequence: faults found late and in batches.
- recommended fix: board runs as a `vx` target from the first board milestone, batched and with a person present (decision 24: no remote power switch, no unattended hardware runs); a missing run blocks no merge (decision 14) and is owed and recorded before a release (15).
- needs owner decision: made (14, 15, 24). confidence: verified.

## Not covered

- D174's and D186 to D248's "as built" sections, mostly unread; D186 to D208 read by decision sections only.
- `docs/roadmap.md` beyond the freeze, status, carried-forward, known-issues and open-questions parts; `docs/decisions/README.md` beyond the index entries searched; `syscall-audit.md`, `performance.md`, `design/*.md`, `ghost.md`, `audio.md`, `apps.md`.
- Vestra's `SPEC.md` and `PRIMER.md` for this audit; git history.
- Code was checked only where cited. Subsystem code is other agents' work. Nothing was built or run.
