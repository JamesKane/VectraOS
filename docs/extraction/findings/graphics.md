# Graphics and codecs: findings

Paths are under `/Users/jkane/Projects/OS/VectraOS`. `man X` is `man/*/X`. "Owner" = needs owner decision.
**verified** = both sides read in code or documents by the extraction (most by a reading agent; 01, 21, 27, 28, 52
and the timeout in 03 were also re-read by the assembler). **suspected** = one side only, or inferred. Nothing was
built or run. Design: `../../design/graphics.md`.

## Synchronisation, faults and lifetimes

### F-graphics-01: Fences are signalled before the GPU has stopped
- kind: bug
- what: `closeContext` raises every pending and submitted signal (drivers/gpu/mali/Service.swift:461-466) before `destroyGroup` terminates the groups (:467). A failed reset also raises while the GPU may run (:1267-1277).
- consequence: a consumer (the compositor, on a client's timeline) reads a buffer still being written.
- fix: signal only after the group is off its slot or the GPU is proven stopped, with an error status.
- owner: no. confidence: verified
- Verification (second reading, 2026-12-27): early signal confirmed; the freed-page part is **refuted**: `zombies`, `reap` and `orphan` hold buffers until the group and VM are gone, and `lose()` frees nothing.

### F-graphics-02: Failed work looks successful
- kind: design mistake
- what: the ring returns a `FenceError`, but `Service.complete`/`raise` drop it (Service.swift:1350-1368). A recoverable CS_FAULT marks the job invalid yet signals normally (Scheduler.swift:602-606). Cancelled, refused and never-run work all signal (man mali; core/mali/lib/Execute.swift raises the timeline on submit failure). The Vulkan layer tests only "completed" (drivers/core/lib/Sync.swift), so a lost group reads as `VK_SUCCESS`; `GPUDevice` has no isLost.
- consequence: silent wrong results; the compositor can show a half-drawn frame (that effect suspected).
- fix: a sticky status word per timeline, written before the counter is raised and read by every observer.
- owner: no. confidence: verified
- Verification (second reading, 2026-12-27): confirmed, with a correction: a wait that has to block calls `MaliDevice.wait`, which returns lost. Status queries and already-reached waits do not; this does not catch a recoverable CS fault.

### F-graphics-03: Vulkan wait timeouts are ignored once the value is submitted
- kind: bug
- what: Sync.swift:168 calls `d.gpu.wait(value)` with no deadline, although the core has `wait(_:timeoutNanoseconds:)`. Mali gives up at 60 s with `VK_ERROR_UNKNOWN`; the Venus-backed device waits forever.
- consequence: `vkWaitForFences(timeout: 1 ms)` blocks until done.
- fix: only deadline waits exist.
- owner: no. confidence: verified

### F-graphics-04: Device lock held across GPU waits
- kind: design mistake
- what: `SerialDevice` holds its one mutex for `wait()` (graphics/core/Serial.swift).
- consequence: one thread's fence wait blocks every device call; with wait-before-signal (07) it deadlocks.
- fix: waits are on the timeline object, outside device state.
- owner: no. confidence: verified

### F-graphics-05: A client can forge its own completions
- kind: design mistake
- what: the driver's sync page is writable by the group's VM (Backend.swift `attachGroup`, ~:502).
- consequence: a stream can signal early and get ring credits back while the CS still reads; rings are per group, so it harms itself, but consumers of its fences must not rely on them.
- fix: state the trust rule: a client's timeline is a claim; every consumer has a deadline; driver reclamation uses its own records.
- owner: no. confidence: suspected

### F-graphics-06: The core cannot wait on another process's counter
- kind: design mistake
- what: `TimelineRule` requires a wait value already signalled by this device (graphics/core/Device.swift:229-245); Mali passes `waits: []` to its driver (Execute.swift:855,864), though the driver protocol takes waits on any counter.
- consequence: cross-process waits are CPU-side; release is CPU-polled by the client (sdk/native/Window.swift:1094).
- fix: submit takes lists of (timeline, value) waits and signals, including imported ones.
- owner: no. confidence: verified

### F-graphics-07: Wait-before-signal refused
- kind: bug
- what: a timeline-semaphore wait on an unsubmitted value returns `VK_ERROR_FEATURE_NOT_PRESENT` (Sync.swift:248-277,387), because of 06. Vulkan 1.2 requires it while the layer claims 1.3.
- consequence: threaded engines and CTS cases fail.
- fix: core timelines accept future values.
- owner: no. confidence: verified

### F-graphics-08: Every timeline is squeezed onto one device timeline
- kind: design mistake
- what: one timeline per device; all fences and semaphores, including timeline semaphores, are points mapped onto it (D174 step 5; man vulkancore).
- consequence: a mapping table and special cases for host signals; unrelated work is ordered.
- fix: a core timeline is an object; Vulkan's timeline semaphore is one.
- owner: no. confidence: verified

### F-graphics-09: Mali runs one step at a time
- kind: design mistake
- what: each step waits on the previous ("never two at once, even where they share nothing", man mali BUGS); submit blocks the CPU on the submission before last; a compute queue buys nothing.
- consequence: no overlap between independent work.
- fix: per-queue timelines and explicit waits from the start.
- owner: no. confidence: verified

### F-graphics-51: The compositor re-wakes for an undrawn present for ever
- kind: design mistake
- what: a queued present that stays undrawn re-wakes Radharc every vblank (services/radharc Main `due()`); a hung but open producer never expires.
- consequence: permanent wakeups and a held image.
- fix: wait on the timeline; expire undrawn presents and drop those of a lost producer.
- owner: no. confidence: suspected

## Memory

### F-graphics-10: Cached readback is dead code and the docs say it works
- kind: two mechanisms
- what: the driver ignores `cpuCached` ("taken and changes nothing", man mali; Backend.swift:382-390); the client passes 0 and `cleanInvalidate` is empty (drivers/gpu/client/CSF.swift:59,144-179); MaliDevice still keeps cache-tracking state (MaliDevice.swift:901-935); man gpucore says readback memory is cached and fast.
- consequence: readback is uncached; dead maintenance code.
- fix: cached readback mappings with user-level clean/invalidate; no ignored flags.
- owner: yes. confidence: verified

### F-graphics-11: Hazard tracking was decided and never built
- kind: contradiction
- what: D58: Loinnir tracks hazards, with budget `loinnir.encode_ratio_x10`. No such code exists; the core has explicit stage barriers, Mali ignores them (all serial), the Venus replay uses global barriers and `ALL_COMMANDS` (core/vulkan/Replay.swift:339-345,555-568).
- consequence: programs must still place barriers, and nothing tests them on Mali.
- fix: explicit stage barriers only; the backend owns layouts and cache work. Test missing-barrier cases with validation once work can overlap (09).
- owner: yes. confidence: verified

### F-graphics-12: Two heap rewrite contracts
- kind: contradiction
- what: core/Device.swift:11-13 says submitted work keeps the descriptor it was submitted with; Mali snapshots the heap, the Venus backend rewrites in place (man gpucore:250,552).
- consequence: code correct on the board breaks under Venus.
- fix: a slot may not be rewritten while in-flight work may read it; delete snapshotting.
- owner: yes. confidence: verified

### F-graphics-13: GPU memory is charged to no one; two allocation paths
- kind: design mistake
- what: driver allocations are pinned outside any client budget; 4 GiB per context × 16 contexts per connection × unlimited connections up to 256 (Service.swift:237,246-247; man mali BUGS). `createBuffer` and `importBuffer` both exist, and `exportVMO`/`exportMappableVMO` grant identical rights (client/CSF.swift:49-57). Contradicts D57.
- consequence: one client exhausts memory or contexts.
- fix: the client allocates, the driver only imports; one export; quotas per principal.
- owner: yes. confidence: verified

### F-graphics-44: Aliasing images is faked
- kind: design mistake
- what: images "made alike" bound at the same offset share one core image (cts.md "Aliasing images"); the core's placed images are linear only.
- consequence: any other aliasing is silently separate storage.
- fix: placement of any image layout in an allocation is a core operation.
- owner: no. confidence: verified (doc)

### F-graphics-45: No buffer type was ever built
- kind: dead or unfinished
- what: D55/D121 part 1 (VMO + layout + acquire/release) does not exist; (vmo, w, h, stride, linear BGRA8) is re-spelled by the SDK's addImage, `PresentImage`, display attach and `importHandle`.
- consequence: no tiling or compression across processes; four ownership conventions.
- fix: one `Buffer` with format, modifier and timeline points (design §3.5).
- owner: no. confidence: verified

## Mali driver

### F-graphics-14: Driver-side counter waits are polled
- kind: design mistake
- what: nothing wakes the driver on a counter raise; it polls 1 ms doubling to 50 ms (Service.swift:255-258,1221-1235; man mali BUGS).
- consequence: up to 50 ms added to a cross-context wait.
- fix: counter waits signal the driver's event source.
- owner: no. confidence: verified

### F-graphics-15: One lock for the whole driver
- kind: design mistake
- what: one server lock covers every IPC call, event pump, firmware handshake (100 ms each), full reset, buffer pinning and heap chunk allocation (ServiceIPC.swift; Backend.swift:23-24).
- consequence: one slow request stalls the realtime compositor.
- fix: a single owner loop with firmware requests as state machines; pinning off the loop.
- owner: no. confidence: verified

### F-graphics-16: Backends are single-caller, then wrapped in locks
- kind: design mistake
- what: the Mali tables, heap, retired regions and buffer table had no lock; three multithreaded CTS cases crashed; fixed with one coarse lock in the core and a second in the layer (cts.md "Threads"; core/Serial.swift).
- consequence: all recording and object creation serialise.
- fix: thread-safety is part of the core contract: locked tables, lock-free per-list recording.
- owner: no. confidence: verified

### F-graphics-17: Two submit calls with two error channels
- kind: two mechanisms
- what: `submit` (call, returns an error) and `post` (one-way; refusal raises signals and sets groupState bit 3).
- consequence: two failure paths to handle and test.
- fix: one asynchronous submit; errors on the timeline (02).
- owner: no. confidence: verified

### F-graphics-18: GPU priority is described three ways; one method always fails
- kind: dead or unfinished
- what: `grantPriorities` always returns notPermitted (ServiceIPC.swift, D240), kept for the IDL baseline; the right is a `resource` in D198, a service entrance in D240, a process right in man gpucore; man mali:204 says the compositor has none.
- consequence: the compositor ran at medium priority on Athanor until D240 (vk.md).
- fix: priority is a property of the capability the device was opened with; no method.
- owner: no. confidence: verified

### F-graphics-19: Halt before power cut races the driver
- kind: bug
- what: `haltBeforePowerCut` runs without the lock and touches `stopped`, the link and registers while `pump` runs (Backend.swift:624-655); `reset()` tests `stopped`, then later starts the MCU (:565-594).
- consequence: firmware can be restarted after the halt.
- fix: halt is a message to the owner loop.
- owner: no. confidence: suspected

### F-graphics-20: Manual disagrees with the code on GPU caching
- kind: doc drift
- what: man mali:217-220 says every buffer is uncached for the GPU; the client binds with `cacheable` and atomics require it (man gpucore, "Memory and GPU caches").
- consequence: an implementer following the page gets silently dead atomics.
- fix: one memory table in the design (§3.2, §8.3).
- owner: no. confidence: verified

### F-graphics-21: The fatal 10 ms power-off value is still a default
- kind: two mechanisms
- what: `CSF.powerOffMicroseconds = 10_000` (drivers/gpu/mali/lib/CSF.swift:407) is the default argument of the global config (CSFHost.swift:76); the board passes `Sky1GPU.powerOffMicroseconds` = 30 min (Control.swift:148). Cores are then never power-gated; idle cost unmeasured; cause unknown (cts.md).
- consequence: a new caller reintroduces the intermittent firmware death.
- fix: one platform-supplied value, no default; read the firmware's log to find the cause.
- owner: no. confidence: verified

### F-graphics-22: Job timeout is wall clock while resident
- kind: design mistake
- what: 5 s resident time, without the specification's sync-wait exception (Scheduler.swift:678-700).
- consequence: a job sharing cores with heavier groups, or blocked on a wait, is killed.
- fix: time out on lack of queue progress, excluding sync-blocked queues.
- owner: no. confidence: suspected

### F-graphics-23: A panic or driver death leaves the MCU running
- kind: bug
- what: panic, watchdog and devmgr-death reboots leave firmware executing in the next OS's memory (man mali BUGS; D196 omits the GPU from the quiesce list).
- consequence: memory corruption after reboot.
- fix: register MCU disable and soft reset in the panic quiesce list once firmware starts.
- owner: no. confidence: verified (documents; whether Athanor's list now covers it was not checked)

### F-graphics-24: MMU faults handled for 16 slots, allocator uses 32
- kind: bug
- what: the fault path guards `slot < 16` (Backend.swift:231) while ASSlots uses every AS_PRESENT bit.
- consequence: faults on slots ≥ 16 ignored (the G720 likely has 8).
- fix: bound the allocator to 16.
- owner: no. confidence: suspected

### F-graphics-53: Some passes still fault fatally when the tiler heap runs out
- kind: dead or unfinished
- what: incremental render is not set up for passes with a resolve, checksums, views, > 8 layers or an unkept plane (cts.md; man malicore also lists non-float MRT and MS integer).
- consequence: device loss from a valid large pass.
- fix: cover them, or refuse or split such passes before submission.
- owner: no. confidence: verified (doc)

## Shader compiler

### F-graphics-25: Two instruction models and three copies of the FAU rules
- kind: two mechanisms
- what: ValhallISA's table-driven `Instruction` versus the interpreter's own `Instr` (compiler/valhall/interp/lib/Instruction.swift), joined by a hand-written mnemonic switch (backend/bridge/Bridge.swift:17+); FAU limits in Legalize.swift, FauRules.swift and Validator.swift.
- consequence: each opcode edited in 3-4 places; the interpreter never tests the encoding.
- fix: the interpreter executes decoded words through the one model; one rules module.
- owner: no. confidence: verified

### F-graphics-26: The decided shader cache does not exist
- kind: dead or unfinished
- what: D174 §3 requires a cache keyed by SPIR-V hash and GPU id; `VkPipelineCache` "keeps nothing: the core's device caches" (drivers/core/lib/Pipelines.swift:41), but MaliDevice compiles every time (MaliDevice.swift:1037-1041).
- consequence: milliseconds per pipeline creation; a false comment.
- fix: one cache in the core device.
- owner: yes (per process or system). confidence: verified (by search)

### F-graphics-27: Execution-mode guard applies to one mode only
- kind: language workaround
- what: `case 12, 14, 15, 16 where e.model == 4` (compiler/ir/Lower.swift:132): the guard binds to 16 alone (docs/freeze.md:50).
- consequence: a vertex shader with DepthReplacing is accepted silently.
- fix: one mode × stage table.
- owner: no. confidence: verified

### F-graphics-28: The backend's buffer ABI is one production refuses
- kind: two mechanisms
- what: the backend implements per-(set,binding) addresses in FAU (backend/lib/Backend.swift `FauLayout.bindings`), but MaliDevice rejects any shader that uses it (MaliDevice.swift:1044). The corpus and board probes (testkit/BoardProbes.swift) use mostly that form.
- consequence: tests exercise a path no program uses; the real root-pointer path is under-tested.
- fix: the IR has only root pointer and heap; write the corpus against that.
- owner: no. confidence: verified

### F-graphics-29: Specialization constants evaluated twice
- kind: two mechanisms
- what: compiler/ir/Lower.swift:448 (integers only) and lowering/Specialize.swift (richer, says the compiler never sees one); core pipelines pass `specialization: []`; `LocalSizeId` works in one only (Lower.swift:144).
- consequence: native users get the weaker semantics.
- fix: one evaluator in the reader.
- owner: no. confidence: verified

### F-graphics-30: A second SPIR-V parser and writer does descriptor lowering
- kind: design mistake
- what: `graphics/vulkan/drivers/core/lowering` (~3k lines) parses, rewrites and re-serialises SPIR-V before the compiler parses it again, because it must accept what the compiler refused (Words.swift header); that reason is gone (matrices now lower, vk.md). GL also goes through it, though D183 says GL is not on the Vulkan layer.
- consequence: every SPIR-V feature handled twice; vertex fetch and robustness written as SPIR-V emission.
- fix: an IR pass parameterised by the layout. A Venus backend then accepts only core-ABI shaders.
- owner: yes (tied to keeping Venus). confidence: verified (code); the fix is inference

### F-graphics-31: The GLSL front end optimises on its own
- kind: two mechanisms
- what: constant-divisor reciprocal (glsl/CodeGenExpr.swift:31,112-120 and passes/Strength.swift:24), matrix expansion, inlining and loop unrolling also in the front end.
- consequence: `precise` must be honoured twice; SPIR-V programs get no unrolling.
- fix: the front end emits plain SPIR-V; optimise in the IR.
- owner: no. confidence: verified (reciprocal), rest from man glsl

### F-graphics-32: CPU/GPU layouts are hand-copied, and the root block accreted
- kind: two mechanisms
- what: `RootBlock` has two vertex-buffer arrays and four sizes (352/488/552/564) by flags (lowering/Layout.swift); GLES writes it by raw offsets (gles/lib/Draw.swift:552,678; Copies.swift:68). D059's generated layouts were never built: `UIQuad`, ui.vert and compose.vert are copied by hand.
- consequence: silent layout drift.
- fix: one declaration per shared layout, one typed writer.
- owner: yes (IDL or language). confidence: verified

### F-graphics-33: The heap ABI has no single declaration, and robust access has holes
- kind: design mistake
- what: the lowering declares bindings 0-4; internal kernels declare their own 0..8 by dimension (core/mali/shaders/blit.comp:18-22) and the driver maps magic numbers (Execute.swift:439,961-983). Robust access: `OpArrayLength` with a short range yields a huge count; descriptor-array indices unchecked (man vulkanlowering BUGS).
- consequence: a heap change breaks mapping silently; out-of-bounds under `robustBufferAccess`.
- fix: one heap declaration; saturate lengths, clamp indices.
- owner: no. confidence: verified (heap), suspected (robust)

### F-graphics-34: One overloaded instruction struct
- kind: language workaround
- what: `Inst` packs meaning into `imm`, `imm2` and `payload` (set<<32|binding, scope<<32|semantics) (compiler/ir/IR.swift).
- consequence: wrong field use compiles.
- fix: a tagged union per operation.
- owner: no. confidence: verified

### F-graphics-52: Emulated atomics silently drop updates
- kind: bug
- what: the CAS loop for float and 8/16-bit atomics gives up after 2^20 rounds and returns as if another lane wrote last (compiler/passes/ExpandAtomics.swift:19,145-194).
- consequence: lost updates under contention, undetectable.
- fix: unbounded loop; the watchdog handles non-progress.
- owner: yes (bound or watchdog). confidence: verified

### F-graphics-59: gl_PointSize accepted and never stored
- kind: bug
- what: `storesPointSize: false` (backend/lib/Graphics.swift:175) though the data model has the record (mali/lib/GraphicsShader.swift:246-247).
- consequence: points render at the wrong size, silently.
- fix: implement or refuse.
- owner: no. confidence: verified

### F-graphics-62: Required Vulkan features are refused
- kind: dead or unfinished
- what: row-major matrices, matrix inverse, determinant, 8/16/64-bit bit operations refused; vector arguments refused before the backend inlines (passes/Scalarize.swift:20-21); D174 amendment promises everything a 1.3 device must have.
- consequence: valid ports fail.
- fix: inline before scalarise; keep the required list as tests.
- owner: no. confidence: verified (Scalarize), rest man

### F-graphics-60: Capability claims disagree across pages
- kind: doc drift
- what: vulkanlowering says Valhall refuses texel buffers (it implements them); glsl and gles pages say cube images are refused (only cube storage is); glsl and valhallbackend disagree on vertex texturing; man mali BUGS still lists `empty_fs.masked_samples`, which cts.md records as fixed; D055-D062, D173, D174 are "proposed" though built.
- consequence: no page can be trusted for what works.
- fix: generate the supported/refused matrix from tests.
- owner: no. confidence: verified

### F-graphics-61: A ballot workaround kept after the board answered
- kind: dead or unfinished
- what: `ballotWithoutWMASK` (backend/lib/Contract.swift:101) and `wmaskLaunched` in the interpreter; WMASK was measured to mean active lanes, while the same page still calls it open.
- consequence: two paths tested for ever.
- fix: keep the measured one.
- owner: no. confidence: verified

## API layers and presentation

### F-graphics-35: Window presentation written three times
- kind: two mechanisms
- what: loinnir/native/Present.swift (3 images, drops frames); vulkan Presentation.swift + registry/Windows.swift (2-4, blocks, OUT_OF_DATE); gles EGL.swift + native/Platform.swift (3, never resizes). The Vulkan copy shares one unlocked `Loop` and window table across surfaces (Windows.swift:24-26), which GLES's copy locks. `PresentOutcome.outOfDate` is never returned and a resized window's present carries the new configure sequence with an old-size image.
- consequence: behaviour diverges (37); two threads with two Vulkan windows race (race not reproduced); stale-frame check defeated.
- fix: one swapchain module.
- owner: no. confidence: verified

### F-graphics-36: The Vulkan WSI creates windows and carries input
- kind: design mistake
- what: `VK_VECTRA_window_surface` (unregistered vendor tag, placeholder number) makes a window from a title and size and polls key and pointer events through the instance.
- consequence: a toolkit window cannot be rendered into; a second event loop and a private input API.
- fix: surface made from an SDK window; events stay in the SDK.
- owner: yes. confidence: verified

### F-graphics-37: Close, resize and swap interval differ by API
- kind: contradiction
- what: the SDK makes close an event the program decides; Vulkan passes it on; EGL kills the surface (gles/native/Platform.swift:148,184). EGL surfaces never follow resize (man egl BUGS). Interval 0 drops frames instead of using mailbox (D184 open).
- consequence: a GL program cannot confirm or ignore close.
- fix: in the swapchain module: close is an event, resize rebuilds, interval 0 is mailbox.
- owner: no. confidence: verified

### F-graphics-38: Loinnir is a second API of the core's shape
- kind: two mechanisms
- what: D55 "one GPU library", D174 "core has Loinnir's shape"; Radharc reaches through `gpu.gpu.core` for priority, import and timed wait (services/radharc/gpu/GPURenderer.swift:63,111,167,254); Loinnir pipelines allow one alpha-blended target (Loinnir.swift:69).
- consequence: the friendly library is too thin and every consumer is split.
- fix: the core is the native API.
- owner: yes. confidence: verified

### F-graphics-39: Vulkan leaks into the native error type
- kind: design mistake
- what: Loinnir re-exports `Vulkan` and has `.vulkan(VulkanError)` even on Mali (GPUContext.swift:12,15); `GPUError.failed(code)` is a VkResult on one backend and a driver code on the other.
- consequence: callers cannot interpret errors portably.
- fix: one error set.
- owner: no. confidence: verified

### F-graphics-40: Two routes to Vulkan, a loader, and a registry chosen by duplicate symbol
- kind: two mechanisms
- what: raw Venus driver and the core layer are both drivers behind a generated loader, picked at link time; the layer under QEMU crosses the Vulkan C ABI twice and replays.
- consequence: ~3000 generated loader lines and a whole second driver for one static implementation.
- fix: the layer exports `vk*`; Venus becomes a core backend.
- owner: yes. confidence: verified

### F-graphics-41: A Venus workaround is in the core contract
- kind: language workaround
- what: nothing is exportable under Venus, so `venusFrameCopy`/`copyForVenus` appear in `GPUDevice` and in all three presenters, copying each frame on the CPU. Root: virtio-gpu blob memory is not client-shareable.
- consequence: platform detail in every presenter.
- fix: exportable blob memory; delete the hook.
- owner: yes. confidence: verified

### F-graphics-42: Missing commands are silent no-ops
- kind: design mistake
- what: the loader gives a no-op with one log line for a command the driver lacks (vulkan/loader/Missing.swift).
- consequence: wrong output with no error.
- fix: generate only what is implemented; never advertise the rest; trap in debug.
- owner: no. confidence: verified

### F-graphics-43: Backend selection copied three times with different heaps
- kind: two mechanisms
- what: loinnir/native/Present.swift:30, vulkan registry/Registry.swift:37, gles/native/Platform.swift:63; GLES asks for no storage or texel arrays.
- consequence: the heap's shape depends on who opened the device.
- fix: one `openDevice`; all arrays always present.
- owner: no. confidence: verified

### F-graphics-46: Two C headers for one set of Vulkan types
- kind: language workaround
- what: `td_vulkan.h` (vkgen) and `td_venus.h` (venus/gen) cannot both be imported; modules are joined by `@_silgen_name` strings.
- consequence: unchecked linkage between modules.
- fix: one Vestra type module generated from `vk.xml`.
- owner: no. confidence: verified

### F-graphics-47: A virtio-gpu restart faults clients
- kind: bug
- what: blob memory dies with the driver; any client, Radharc included, faults on the next touch instead of seeing device loss (man virtio-gpu, venus BUGS).
- consequence: a driver restart kills the desktop.
- fix: memory is client-owned and imported; loss is reported.
- owner: yes (memory model). confidence: verified (documents)

### F-graphics-48: A lost device cannot be replaced
- kind: design mistake
- what: one core device per `VkInstance`, shared by every `VkDevice` (drivers/core/lib/Instance.swift:112).
- consequence: destroy and recreate returns the same dead device; one priority and heap for all.
- fix: one core device per `VkDevice`.
- owner: no. confidence: verified

### F-graphics-49: One display lock for every GL and EGL call
- kind: design mistake
- what: held across `glFinish`, ReadPixels and client waits (man egl/gles BUGS; docs/freeze.md).
- consequence: one waiting thread stalls all contexts.
- fix: per-context state, locked name tables, no lock across waits.
- owner: no. confidence: verified

### F-graphics-50: Events and queries act at submit
- kind: bug
- what: `vkCmdSetEvent` takes effect at submit (Sync.swift:294); query results are NOT_READY while any submission is unfinished; a discard pipeline with no attachment skips vertex stores (man vulkancore BUGS).
- consequence: wrong ordering with no error.
- fix: GPU-written availability words; refuse what cannot run.
- owner: no. confidence: verified

### F-graphics-63: Unreachable code in the Venus driver
- kind: dead or unfinished
- what: `VK_FUCHSIA_external_memory` is implemented and generated, but both transports return nil from `exportVMO`; `useRing`/`direct:` exists for tests only (venus/driver/Driver.swift:20,89).
- consequence: code and generator surface with no user.
- fix: do not port either.
- owner: no. confidence: verified

### F-graphics-64: Venus accepts hosts too old for what it sends
- kind: bug
- what: a renderer ≥ 1.1 is accepted and sent 1.3 structures (venus Context.swift:106; man venus BUGS).
- consequence: context lost later.
- fix: require 1.3.
- owner: no. confidence: verified

### F-graphics-65: Venus has two sync schemes and a coarse lock
- kind: two mechanisms
- what: client-side syncs for fences, renderer polling for timeline semaphores, events and queries (up to 10 ms late); the context lock is held over every replying call and ring spin.
- consequence: latency and serialisation.
- fix: as a core backend, one core timeline = one transport sync.
- owner: no. confidence: verified

### F-graphics-66: Decided validation and GPU tracing are absent
- kind: dead or unfinished
- what: D60: Loinnir validates heap indices, root pointers and use after free and writes GPU timestamps to the trace ring. Only texture generations exist; the thread check is a no-op natively; GLES prints its own statistics.
- consequence: GPU misuse is found as device loss on the board.
- fix: one validation and trace hook in the core, used by all APIs.
- owner: no. confidence: verified (by search)

### F-graphics-67: Scope was set to "Loinnir's shape only" and reversed the same week
- kind: contradiction
- what: D174 §1 "Loinnir's shape and nothing more" versus its amendment "a full GPU feature set" (sparse, multiview, geometry, tessellation and more).
- consequence: a very large core before the basics were hardened (01, 02, 09, 15).
- fix: build the minimal set first (design Q5).
- owner: yes. confidence: verified

## Codecs

### F-graphics-54: There are no decoders, though the documents say they were lifted
- kind: doc drift
- what: `codecs/` holds an index, matcher and four manifests only; D107:98, docs/apps.md:264, provenance.md:69, D110:46, ui Images.swift:3-5 and the manifests' own comments describe PNG/JPEG/WAV/FLAC decoding. Only man codecs BUGS admits it. File types are advertised as decodable.
- consequence: the rewrite would plan on code that does not exist.
- fix: design decoders as new work; a manifest exists only with its decoder.
- owner: yes (first codec set). confidence: verified

### F-graphics-55: The one JPEG decoder is unsafe on hostile input
- kind: bug
- what: tools/npu/lib/Jpeg.swift: sampling factors need not divide the maxima, so e.g. h=(3,2,2) at 24×8 indexes out of bounds (:255,262-264,403-415); no size limit (:244-249,304-366); a marker inside entropy data yields zero bits and "success" (:84-91); a second SOF leaves stale maxima (:259-260). Also suspected: `ImageCache.resample` indexes out of bounds for a 0×0 or short image (ui Images.swift:145-153).
- consequence: crash, multi-GB allocation or garbage from a small file.
- fix: the decoder contract of design §9; reject such factors; one frame header.
- owner: yes (default limits). confidence: verified (read, not run)

### F-graphics-56: The file name outranks the content
- kind: bug
- what: the codec index falls back to the extension (codecs/lib/Index.swift:151-159) and is asked before the file manager's own signature table (shell/tracker/lib/Types.swift:47-53), then the result is stored (Volume.swift:395). Extension matching is case-sensitive (Index.swift:157).
- consequence: a PDF named x.png is typed image/png for good; IMG.JPG is missed.
- fix: all signatures first, then case-folded extensions.
- owner: no. confidence: verified

### F-graphics-57: Type knowledge is split and weakly validated
- kind: two mechanisms
- what: codec manifests plus hard-coded tables (Types.swift:22-43); manifests are embedded as an unescaped string literal and reparsed at run time (Index.swift:161-175); conflicts are tested, not rejected; a huge magic offset overflows (:57-59); `try?` at Types.swift:20 silently disables all of it.
- consequence: two places to add a type; latent trap once records are fetched.
- fix: one typed table generated and validated at build time.
- owner: no. confidence: verified

### F-graphics-58: Decoding is planned twice
- kind: design mistake
- what: decoders linked into programs (manifest comments, Images.swift) versus confined translator processes (docs/apps.md:134-137,255), plus the host-only JPEG with its own image type and no progressive mode though the manifest claims it.
- consequence: two libraries to secure.
- fix: one library per format, run in a translator for untrusted files, linked by host tools.
- owner: yes. confidence: verified (split), suspected (plan)

## Not covered

- `specs/valhall`, `specs/panthor`, chinese-wall, Mesa, Linux, Khronos headers (by rule). git log was not used.
- Read only in part or through man pages: most compiler source (reader, IR lowering, most passes, backend
  selection and allocation, interpreter), the GLSL front end, the lowering bodies; MaliDevice and MaliExecute
  beyond excerpts, graphics/mali descriptor and recipe code, core's types/rules bodies, core/vulkan; the Vulkan
  layer's commands, resources, pipelines, descriptors and render passes; most GL ES bodies; Venus wire and
  generator output; drivers/gpu Link/CSFHost/Control/Firmware beyond excerpts.
- Tests (names and headers only); the virtio-gpu driver (man BUGS only); devmgr supply and quiesce code; display
  and SMMU (D146); the video and accelerator drivers (another area).
- docs/boards/orangepi-6-plus/backlog.md; cts.md's per-case Venus list was skimmed. man loinnir, malicore only in part.
