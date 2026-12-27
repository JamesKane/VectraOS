# Graphics and codecs: design

Scope: the GPU stack from the driver interface up, the shader compiler, the Vulkan and GL ES layers, window
presentation as the GPU sees it, and codecs. Findings: `../extraction/findings/graphics.md` (F-graphics-NN).
Source paths are under `/Users/jkane/Projects/OS/VectraOS` (the original).

Evidence: facts marked **(read)** were read in code; **(doc)** come from man pages, decisions or board notebooks;
**(inferred)** is this document's design and not something the original does. Unmarked design text is the clean
design. Nothing was built or run for this extraction.

## 1. Purpose and scope

One GPU library that native programs, the compositor, UI toolkit and ports all sit on; one shader compiler; one
driver process per GPU; one way a frame reaches a window.

| In | Out (deliberately) |
|---|---|
| Mali-G720 (CSF, arch 12.8) on the Orange Pi 6 Plus | other GPUs until Mali is complete; discrete VRAM |
| compute, triangle, textures, blend, depth, MSAA, present | sparse, multiview, tessellation, geometry, pipeline statistics in the first release (owner, Q5) |
| SPIR-V consumed on device; our own compiler to Valhall | a SPIR-V producer on device for first-party code |
| Vulkan for ports as one layer over the core | a Vulkan driver per GPU; an ICD loader, layers, registries `[changed: F-graphics-40]` |
| Venus as a core backend for QEMU testing | a second, raw Venus Vulkan driver |
| FIFO and MAILBOX presentation | IMMEDIATE, FIFO_RELAXED (nothing reaches the screen between vblanks) (doc, D184) |
| image and audio decoders (new work, §9) | DRM; encoders in the first release |
| GL ES 2.0: optional, last (owner, Q6) | GL ES 3.x, desktop GL |

The Mali first-party path is written from a clean-room specification (`specs/valhall`, `specs/panthor`, held
outside this repository). Implementers never read Mesa or Linux. Whether the rewrite's implementers get those
specs is an owner question (Q1); this document restates only what the repository records.

## 2. Architecture

```
 compositor (Radharc)   UIGPU   native apps        ports (vk*)            GL ES programs (optional)
        \                |          |                  |                        |
         \               |          |          vulkan layer (handles)     gles layer (state machine)
          \              |          |                  |                        |
           +-------------+----------+------ gpu library ("core") ---------------+
                  device, memory/buffer, image, heap, pipeline, command list, timeline, swapchain
                  validation and trace (one place)
                     |                                              |
              mali backend                                    venus backend
     command-stream builder, descriptors,                 encodes core calls to the
     recipes, internal kernels, compiler                  Venus wire protocol; ring
                     |  csf interface (IPC)                         |  GPU class (IPC)
              mali driver process                             virtio-gpu driver -> host
     service (objects) | scheduler (pure) | backend (MMIO, MMU, firmware)
```

Rules:

| # | Rule |
|---|---|
| G1 | The core is the only GPU API. It is safe to call and is what native programs use; there is no second "friendly" library over it `[changed: F-graphics-38]`. |
| G2 | One bindless heap, one 64-bit root pointer per draw or dispatch, command lists as data, layouts owned by the device, timelines for all synchronisation. A shader has no other binding (doc, D174). |
| G3 | Command and descriptor validation is written once, in the core, above every backend (read, graphics/core/Rules.swift). |
| G4 | A feature is reported only when the hardware was seen to do it. A missing feature is refused by name, never emulated silently or accepted and ignored (doc, D174). |
| G5 | One SPIR-V reader, one IR, one set of passes. Source-level transforms live in the IR, not in front ends `[changed: F-graphics-30, F-graphics-31]`. |
| G6 | Driver policy (objects, scheduling) is pure code over traits, tested against a model firmware; no registers in policy (read, drivers/gpu/mali/Service.swift, Scheduler.swift). |
| G7 | Every wait has a deadline, holds no device or display lock, and returns done, timeout or lost. |
| G8 | Fence completion carries status. No path signals "done" for work that did not run. |

## 3. Concepts and invariants

### 3.1 Objects and ownership

| Object | Owner | Lifetime rule |
|---|---|---|
| Device | the program | one per GPU per opener; priority fixed by the capability it was opened with |
| Memory | the client; allocated by the client as a kernel Memory object and *imported* by the driver `[changed: F-graphics-13]` | charged to the client's budget; pinned while any VM maps it |
| Image / buffer range | device | `destroy` is always safe: retired until every submission made before the call has finished |
| Heap slot | the sampler or view object | taken at first descriptor write (doc, cts.md); freed after the retiring timeline value passes |
| Pipeline | device | compiled from the cache key, §6.4 |
| Command list | one thread | plain data until submitted |
| Timeline | device (or imported) | monotonic 64-bit; only increases; a sticky error word beside it |
| Buffer (shareable frame) | whoever currently holds it; see §3.5 | |

Vestra shaping: handles are `unique struct`s with `deinit`; a presented image and a submitted-but-unreclaimed
upload region are `linear`; recorded resource references in a command list are views only if the list cannot
outlive them, otherwise the list holds reference counts. (Vestra has no shader target in SPEC.md; do not assume
one.)

### 3.2 Memory by intent

| Intent | CPU | GPU | Use |
|---|---|---|---|
| upload | write, write-combining | read | staging, uniforms, root blocks |
| device | none | read/write, GPU-cacheable | textures, buffers, attachments |
| readback | read, **cached**, with explicit maintenance (Q2) `[changed: F-graphics-10]` | write | screenshots, results |
| shared | write-combining or cached per export | read/write | frames and data crossing processes |

- Every allocation has a 64-bit GPU address. Alignment: root and set records 16; buffers 16.
- Memory the GPU may still read is never written again: replace it and free the old one when the timeline passes
  (doc, docs/design/gles.md).
- Memory the GPU writes with atomics, occlusion counts or workgroup storage **must** be mapped GPU-cacheable
  (§8.3).
- Images have no layouts at the interface. The backend tracks them.
- Aliasing: placing two objects in one allocation is a core operation for every image layout, not only linear
  `[changed: F-graphics-44]`.

### 3.3 Heap ABI (one declaration) `[changed: F-graphics-33]`

Declared once, used by compiler, both layers, the backend and the driver's internal shaders:

| Array | Kind |
|---|---|
| 0 | sampled textures (dimension comes from the shader's use, not the slot) |
| 1 | samplers |
| 2 | storage images |
| 3 | uniform texel buffers |
| 4 | storage texel buffers |

- All five always exist `[changed: F-graphics-43]`.
- Contract: a slot must not be rewritten while in-flight work may read it. Backends do not snapshot the heap
  `[changed: F-graphics-12]`.
- Slot 0 of the sampler array always holds a valid nearest sampler (hardware fact, §8.4).

### 3.4 Timelines and synchronisation `[changed: F-graphics-06, -07, -08]`

A **timeline point** is (timeline, value). One timeline type for CPU, GPU, compositor and cross-process use.

- `submit(queue, lists, wait: [point], signal: [point])`. Waits may name any timeline, including one imported
  from another process, and values not yet submitted (Vulkan's wait-before-signal needs this).
- Each signalled timeline is strictly increasing. Submissions on one queue start in order; unrelated queues
  need not serialise `[changed: F-graphics-09]`.
- A timeline has a status word, written before the counter is raised: ok, or lost/cancelled/fault with the first
  value affected. Status is sticky. Every observer (wait, poll, fence status, compositor) reads it.
- A signal is raised only when the group that would write is off its slot or the GPU is proven stopped
  `[changed: F-graphics-01]`.
- `wait(point, deadline) -> done | timeout | lost(reason)`. Waits are on the timeline object, not under any
  device lock.
- A counter wait in the driver is woken by the counter, not polled `[changed: F-graphics-14]`.
- A dead producer never signals: the kernel side of an imported timeline reports peer death, and every consumer
  also sets a deadline. **Inferred**; needs a kernel counter with a "gone" state (cross-area).
- Barriers are explicit and name pipeline stages only (compute, vertex, fragment, transfer). There is no
  automatic hazard tracking of buffers (bindless access cannot be seen without declarations). The backend
  orders its own layout and cache work `[changed: F-graphics-11]`.

### 3.5 Frames crossing processes `[changed: F-graphics-45]`

One `Buffer` type replaces the loose (memory, width, height, stride, format) tuples:

```
Buffer { memory, size, format, width, height, stride, modifier (linear | tiled | compressed),
         acquire: point, release: point }
```

- Sent from client to compositor to display, and for capture. Modifier negotiation: intersection of what
  producer and consumers list; linear always listed.
- Ownership moves on present and returns when the release point is reached. A client has no write access to an
  image it has presented (in Vestra: present is `sink`, the image comes back from `acquire`).
- The compositor refuses resizable, discardable or pager-backed memory, so a client's death cannot fault it
  (doc, man/5/radharc-window). It maps read only, plus write only where no mapping is cached.
- Acquire is a point on the producer's GPU timeline: nobody CPU-waits for a frame to finish (read,
  graphics/core/Present.swift `followTimeline`).
- Release is the number of the last present that read the image, raised when a later present replaces it on
  screen, or at replacement time in mailbox. A producer may wait on it from the GPU (§3.4).

### 3.6 Lock order and threads

| Component | Rule |
|---|---|
| Core device | safe to call from several threads. Object tables and heap allocation are internally locked; command recording is per list with no lock `[changed: F-graphics-16]` |
| Waits | never under a lock |
| Mali driver | one owner thread holds all device state. IPC, interrupts, timer and host shutdown are messages to it. Firmware requests are state machines with deadlines, never blocking polls `[changed: F-graphics-15]` |
| Memory pinning and large allocations | off the owner loop |
| Compositor | the display's present call is made outside the state lock (doc, D184: holding it cost half the frame rate) |
| GL ES | per-context state single-threaded; shared name tables locked; no lock across a GPU wait `[changed: F-graphics-49]` |

## 4. Interfaces

### 4.1 Core API (shape)

| Group | Operations |
|---|---|
| Open | `openDevice(priority capability) -> Device`: one function picks the backend `[changed: F-graphics-43]` |
| Info | features (all false by default), limits, per-format capabilities (sampled, filterable, render, blend, storage, atomic, depth, sample counts) |
| Memory | allocate(intent, size), import(memory object), export(buffer), free |
| Images | create(2D, 1D, 3D, cube; mips, layers, samples, format, usage), view(format-compatible, mip range, layer range, swizzle), sampler |
| Heap | write(array, slot, view or sampler) |
| Pipelines | compute / graphics from SPIR-V words + specialization values + fixed state |
| Lists | dispatch (direct, indirect, base), pass{load/store per attachment, depth, stencil, resolve}, draw (direct, indexed, indirect, count), copy/blit/resolve/fill/update/clear, barrier(stages), timestamp, occlusion |
| Queues | graphics+compute, and compute where the GPU has one; submit; wait |
| Swapchain | §4.4 |

Errors (one set for all backends; no `VkResult` in it `[changed: F-graphics-39]`):

| Error | Meaning |
|---|---|
| invalid | wrong shape on any device; judged before unsupported |
| unsupported(name) | this device lacks it |
| outOfMemory | including the client's quota |
| lost | sticky for the device; recover by opening a new one |
| staleHandle | a texture/heap handle of a destroyed object (generation check) |

### 4.2 The csf driver interface (Mali)

A context is one channel; closing it ends everything it made. The object model follows the hardware's (panthor's
in shape); encoding is ours (read, drivers/gpu/mali/Service.swift; drivers/gpu/idl).

| Object | Operations and limits |
|---|---|
| VM | create (32 per context); client manages [0, userRange); driver keeps a region for rings, sync page, tiler heap. At most 16384 bindings, 1024 page-table pages |
| Memory | import a client Memory (≤ 4 GiB, uncached or as Q2 decides); one export. No driver-side allocate `[changed: F-graphics-13]` |
| Bind | 4 KiB granularity, 2 MiB blocks where possible; replace and split; flags read-only, no-exec, uncached, GPU-cacheable, sparse |
| Group | 1..32 queues (bounded by CS slots); 128 per context; ring 4..64 KiB power of two, written only by the driver; group priority 0..3, queue priority 0..15 |
| Submit | jobs{queue, stream address 64-aligned, size % 8, flush id}, waits[], signals[]. **One** asynchronous call; errors arrive on the timeline `[changed: F-graphics-17]` |
| Heap | tiler heap: ≤ 128 per VM, ≤ 2 GiB, chunks 128 KiB..8 MiB, ≤ 128 initial |
| Timeline | create/import; client-visible page + wake signal |
| Info | GPU id, shader/tiler/L2 masks, firmware interface version, slots, work registers, scoreboards, thread limits, texture features, allowed priorities |

Limits kept: 4096 memory objects, 1024 timelines, 256 jobs per submit, 1024 waiting submissions per context.
Per-principal quotas replace the per-context 4 GiB and 16-contexts-per-connection caps `[changed: F-graphics-13]`.
Priority is a property of the capability the device was opened with; there is no grant method
`[changed: F-graphics-18]`.

Diagnostic tree: `gpu/{gpu,status,ctl(halt),halted,load}`.

### 4.3 Core backend obligations

A backend implements: memory import/export, images and layouts, heap writes, pipeline creation, list
execution, submit/timelines, capability report. It may not add public hooks for its own platform
`[changed: F-graphics-41]`.

### 4.4 Swapchain (one module) `[changed: F-graphics-35]`

Used by native programs, the Vulkan WSI and EGL.

- Made from an existing SDK window. Events (close, resize, input) stay in the SDK; the swapchain never creates a
  window or reads input `[changed: F-graphics-36]`.
- Images: FIFO 3, MAILBOX 4 (on screen, drawn waiting, being drawn, free).
- `acquire(deadline) -> image | timeout | outOfDate | lost`; `present(image, waitPoint, damage)`.
- Carries the window's configure sequence it was built for; a new configure makes it outOfDate. It never sends
  an old-size image under a new sequence number.
- Close is an event; the swapchain stays valid until destroyed `[changed: F-graphics-37]`.
- Mailbox presents never wait for a frame credit; the newest *drawn* present replaces older ones.
- Two paths, chosen by the device's capability: **direct** (the image's own pages are the window's; linear, rows
  64-byte aligned on Mali) or **staged** (a GPU copy into shared memory, stride = width). No path copies pixels
  on the CPU.

### 4.5 Vulkan layer for ports

Exports `vk*` directly (table generated from `vk.xml`); no loader, no ICD, no driver selection
`[changed: F-graphics-40]`. Unimplemented entry points do not exist as silent no-ops: the feature or extension is
not advertised, and a debug build traps `[changed: F-graphics-42]`.

| Vulkan | Core |
|---|---|
| VkPhysicalDevice | device info (no open device needed) |
| VkDevice | one core device **each**, so loss is recoverable `[changed: F-graphics-48]` |
| fence, binary semaphore | a timeline point |
| timeline semaphore | a core timeline (not a map onto the device's one timeline) |
| command buffer | a core command list; secondaries append |
| render pass / subpasses / dynamic rendering | one core pass per subpass; first use has the load op, last has the store op; input attachment = fetch after a barrier |
| descriptor sets, pipeline layouts, push constants, vertex input | lowered in the compiler, §6.2 |
| pipeline cache | the core's compile cache |
| dispatchable handles | real handle types; no loader magic |

Claim: 1.3 with dynamic rendering, descriptor buffers, buffer device address, timeline semaphores. Conformance
is a report, not a claim (doc, D174). Events and query availability are GPU-written words, so
`vkCmdSetEvent` takes effect at execution `[changed: F-graphics-50]`. Robust buffer and image access is
in-shader (§6.2).

### 4.6 GL ES layer (if kept)

On the core, not on Vulkan, sharing the compiler. Rules worth keeping (doc, docs/design/gles.md; D183):

- One open command list and one open pass per context. A pass begins at the first draw that needs it and ends at
  anything that reads what it writes or writes what it reads; it is recorded at its end so load and store ops are
  deduced (tiler cost).
- Submit at flush, finish, swap, ReadPixels and fence creation; each signals the next value of the context's
  timeline; `eglCreateSync` is that point.
- Current context is per thread; a context current on another thread is `EGL_BAD_ACCESS`; thread exit releases.
- All caller arithmetic is widened or checked; an out-of-range vertex read yields zero; hostile SPIR-V binaries
  are bounded (1 Mi words, id bound 1 Mi, arrays 65536, block 4096 uniforms / 1 MiB, nesting 8). Buffers ≤ 1 GiB.
- Swap interval 0 maps to MAILBOX; surfaces follow resize (both through §4.4) `[changed: F-graphics-37]`.
- Device loss is `EGL_CONTEXT_LOST`; recover with `eglTerminate` + `eglInitialize`.

## 5. Behaviour

### 5.1 Submission on Mali

Per job the driver writes into the queue's ring (16 or 24 words, padded to 64 B) (read, drivers/gpu/mali/lib/Ring.swift):

```
MOV32 flush-id; FLUSH_CACHE2; [profiling]; MOV48 stream; MOV32 size; WAIT slot0; CALL;
MOV48 sync; MOV48 1; WAIT all scoreboards; SYNC_ADD64 (system scope, propagate error); ERROR_BARRIER
```

Publish order: ring words, write barrier, EXTRACT := output EXTRACT, INSERT, doorbell (group slot + 1). A
complete (`dsb`) barrier is needed after write-combining stores before the doorbell.

- Queue sync object: 16 B {sequence u64, status u32}. Status is sticky until the next error, so attribute an
  error to the first unfinished job. Map that status onto the timeline's status word `[changed: F-graphics-02]`.
- Inside one submission, order between queues is a GPU `SYNC_WAIT64` on a chain counter (~18 µs on the board);
  same-queue order needs none. Streams for one queue are merged into one job that CALLs each.
- The final step waits all scoreboards and cleans L2 and LSC (flush id loaded immediately before) so memory is
  coherent before the signal. Every job starts with clean+invalidate. A step after a wait invalidates the
  shader-core caches (LSC, texture, tile) but not L2.
- A pass is one stream on one queue (tiling then fragment); two queues only for incremental rendering (§8.5).
- Independent work is not forced through one serial chain `[changed: F-graphics-09]`.

The driver's ring and sync page are written by the GPU VM, so a client stream can forge its own completions.
Treat a client's timeline as that client's statement only: every consumer has a deadline, and the driver's own
reclamation uses its own records **(inferred)**.

### 5.2 Scheduler

Pure function over a firmware trait (read, drivers/gpu/mali/Scheduler.swift; spec panthor 07).

- Resident groups ≤ min(CSG slots, 16); distinct VMs ≤ user address-space slots (slot 0 is the MCU's; bound to
  16 by the MMU fault mask `[changed: F-graphics-24]`). Idle groups get slots only after non-idle. LRU
  address-space recycle.
- CSG priority 15 downward by (group priority, selection order). Write all priorities first, then collect acks,
  so firmware never sees two equal.
- Tick 10 ms measured from the last **full** tick, so a short-job client cannot prevent slice expiry. Only
  realtime preempts mid-slice; new realtime work runs a pass immediately. Top resident rotates last; groups that
  ran dry go behind equals.
- Job timeout: 5 s of no queue progress while resident and not blocked in a sync wait `[changed: F-graphics-22]`.
- Realtime has no budget; only the timeout bounds it. Record as accepted.

### 5.3 Events and faults

| Event | Action | Client sees |
|---|---|---|
| SYNC_UPDATE | collect completions (before expiring timeouts) | timeline advances |
| IDLE, global IDLE | tick | |
| CS_FAULT (recoverable) | mark job invalid at EXTRACT, ack | error on that signal `[changed: F-graphics-02]` |
| CS_FATAL, progress timeout | group dead; reset if unrecoverable | group lost |
| TILER_OOM | §8.5 | nothing, or fatal |
| MMU fault | all groups of that VM fatal; address space disabled | group lost |
| unknown CSG state, ping missed, MCU fatal (GPU interrupt), request unacked 100 ms, AS/flush busy 100 ms | full reset | per below |

**Full reset:** suspend or terminate residents (suspend failure = timed out; bystanders = innocent), mask
interrupts, disable MCU, soft reset, coherency, system cache, L2, reload firmware sections from the kept copy,
AS0, start MCU, rediscover the interface, global init, ping; drain the retire list; resume suspended groups,
clean up the rest with error status.

**Reset fails:** every timeline gets status lost (the counters are raised only after the GPU is known stopped or
its address spaces are off), the driver exits **without unpinning**; the kernel quarantines the pins; devmgr
resets the GPU; the new driver disables the MCU and soft-resets before pins are released.

**Retire invariant (keep):** if any MMU lock/flush/unlock/disable timed out, no memory is returned until a full
reset has succeeded.

### 5.4 Object teardown

| Action | Effect |
|---|---|
| memory handle closed | freed when handle closed and bind count 0; a failed unmap keeps both |
| VM destroyed | mappings go at once (running work faults); tables live until its last group is off a slot (firmware writes suspend and heap state) |
| group destroyed | handle gone now; pending jobs abandoned with error; resident group TERMINATEd; memory freed after the scheduler forgets it |
| context closed | pending signals get status cancelled **after** its groups are terminated `[changed: F-graphics-01]`; still-mapped memory is orphaned until the VM goes |
| heap destroyed | chunks freed at once; in-flight use faults that client's group |

### 5.5 Restart, shutdown, unplug, loss

- Before reboot, kexec, power cut, and from panic: halt the MCU (version-keyed halt request, wait ≤ 300 ms,
  MCU_CONTROL 0, MCU_STATUS 0 ≤ 100 ms) then soft reset regardless. The halt writes are registered in the
  kernel's panic quiesce list when firmware starts `[changed: F-graphics-23]`. A warm reset need not reset the
  GPU; firmware keeps running in the next OS's memory otherwise.
- Halt is a message to the owner thread; the panic path is the only one that writes registers without it
  `[changed: F-graphics-19]`.
- Driver restart or virtio-gpu restart: clients' mappings stay readable (memory is client-owned); devices report
  lost; a new device is opened `[changed: F-graphics-47]`.
- Compositor restart: the SDK keeps images, re-adds them and replays the last present and mode (doc, man/2/sdk).

### 5.6 Presentation at the compositor (the graphics side)

- FIFO: take the oldest drawn present per vblank; credits 1..3, one returned per `frame` event.
- MAILBOX: before each latch and at each present, every queued present older than the newest **drawn** one is
  replaced: never shown, no frame event, damage folds into the next, release raised at once. Replacing on
  arrival instead would show nothing when the producer runs a frame behind (doc, D184).
- The compositor never waits on a client's timeline. A present not drawn within a deadline is dropped, and a
  producer whose timeline is lost has its present discarded `[changed: F-graphics-02, -51]`.
- Capture takes the presented output image out of rotation and hands it over read-only (doc, D210).

## 6. Shader compiler

Runs on the device at pipeline creation and builds on the host for tests. Per-GPU backends; Valhall first.

```
SPIR-V -> reader -> IR -> [binding / vertex-input / robustness lowering] -> passes -> backend -> ISA validator
(GL ES only: GLSL ES -> SPIR-V, straightforward, no optimisation of its own) `[changed: F-graphics-31]`
```

### 6.1 Reader and IR

Reader: validate structure (ids, types, one terminator, merge before branch, phi placement, capability against
use). Refuse by name with the instruction ("OpTypeImage %5: not supported"); never crash or guess; can list all
unsupported items. Specialization values are an input to the reader, the only evaluator of spec constants
`[changed: F-graphics-29]`. Execution modes are validated per stage from one table `[changed: F-graphics-27]`.

IR invariants (read, graphics/compiler/ir/IR.swift):

- Function 0 is the entry; values and instructions in arenas; every block ends in one terminator.
- Types: void, i1, i8..i64 (signless), f16/f32/f64, vectors 2..4 until scalarised, pointer by address space.
  No aggregates: structs, arrays, matrices flatten to leaves (≤ 4096 held by value).
- Spaces: global (64-bit VA), storage, uniform, push, workgroup, private, function.
- Structured control flow kept: headers name merge and continue blocks (the reconvergence points). Phis one per leaf.
- **No descriptor bindings.** Resources are the root pointer and heap(kind, index) `[changed: F-graphics-28]`.
- Constants are values, not instructions. Purity is a property of the op; implicit-LOD sample, derivative and
  lane operations are not movable across control flow.
- `precise` is a per-instruction bit no pass may fuse or reciprocate.
- Subgroups are built from two primitives (ballot, lane-permute) over 32-bit words.
- A verifier checks types, dominance, phi/predecessor match, address-space and structure rules.
- Each operation is its own variant of a tagged union `[changed: F-graphics-34]`.

Passes: inline all calls (callee variables into the entry block so they promote) → alloca split + mem2reg →
scalarise → mem2reg → to fixpoint (≤ 16 rounds): fold, copy-propagate, block CSE, DCE, strength reduction →
multiply-add contraction (graphics stages) → repeat. Backend-shared: localise private globals, sink read-only
loads to uses, expand integer division and i64↔f32, legalise i8/i16 (widen at readers only), promote f16
transcendentals to f32, expand atomics.

Defined semantics where SPIR-V leaves UB (keep, testable): x/0 and INT_MIN/-1 give fixed results, never a fault;
workgroup zero-init is explicit; float x*0 = 0 (no signed-zero/NaN preservation unless asked).

### 6.2 Binding, vertex-input and robustness lowering (the port ABI)

One IR pass parameterised by the pipeline layout `[changed: F-graphics-30]`. One fixed **root block**, declared
once and written by a typed writer shared by all layers `[changed: F-graphics-32]` (field order is free; the
original's offsets are history):

| Field | Content |
|---|---|
| set[4] | addresses of set records |
| vertexBuffer[16], range[16], stride[16] | fetch is done in the shader; format conversion included |
| push[128 B] | |
| dynamicOffset[16] | added in the shader to the plain record's address |
| dispatchBase[3] | hardware numbers workgroups from zero, so the base is added in the shader |
| scratch | robust out-of-range target |

- Set record: bindings in order, 16 bytes per element: buffer {address u64, range u64}; image/sampler/texel
  {heap slot u32}; combined {texture u32, sampler u32}; inline uniform block = descriptor + data.
  `vkGetDescriptorEXT` writes the same 16 bytes, so descriptor buffers cost nothing extra.
- Robust buffers: out-of-range accesses are redirected by `select` to a scratch region, leaving control flow
  unchanged; array length saturates at 0 and descriptor-array indices are clamped `[changed: F-graphics-33]`.

First-party shaders (native programs, compositor, UI, the backend's internal kernels) are written directly
against the root pointer and heap ABI and skip this pass.

### 6.3 Valhall backend

Order: select over virtual registers → fit FAU/constant limits → register allocation (linear scan; class 32 =
r0-r15 and r48-r63 first, then class 64; spills 8 bytes) → message slots and waits → reconverge/end → branches →
**ISA validator** (runs on device and in tests; failure is a compile error).

| ABI item | Rule (read/doc, graphics/compiler/valhall/backend, graphics/mali/lib/GraphicsShader.swift) |
|---|---|
| Compute preload | global id r60-r62, workgroup id r57-r59, local id r55-r56; lane id is a FAU special and, with workgroup memory or barriers, disables workgroup merging |
| Subgroup | a warp of 16 lanes = consecutive local invocations |
| Vertex | r59 slot in vertex buffer, r60 vertex index, r61 instance; one program serves both IDVS passes (position group, varyings group); shader does the perspective divide and viewport transform (r = 1/w clamped to \|2^15\|) |
| Fragment | r60 coverage, r59 pixel, r58 facing, r61 sample info, r62 layer, r57 primitive id; first interpolating load stores weights in a hidden register, later ones retrieve and must wait for the storing one |
| Epilogue | wait, ATEST, wait, one BLEND per colour output, last carries `end`; ZS_EMIT after ATEST; SampleMask ANDed into r60 before ATEST |
| Blend shader | 16-byte call after BLEND; colour r0-r3 (r4-r7 dual source); may use only r0-r15 and r48 |
| FAU | plain data in the driver (dispatch needs no compiler); ≤ 128 slots |

Output: code, register class, preload mask, workgroup size, stack/workgroup bytes, FAU layout, merge flag, flush mode.

### 6.4 Compile cache `[changed: F-graphics-26]`

In the core device: key = hash(SPIR-V words, specialization, pipeline state that affects code, options, GPU id,
compiler build id). In memory per process first; on disk later (Q7). Vulkan's pipeline cache maps onto it, so
"compile required" pipeline flags can be answered truthfully.

### 6.5 Tests

| Layer | Check |
|---|---|
| Encoder | every encoded example in the spec, round-trip fuzz, validator negatives |
| Front end, passes | SPIR-V assembly corpus; IR interpreter (shares nothing with the folder) before and after passes against a CPU reference |
| Backend | the same text compiled and run on an ISA interpreter that executes the **encoded words** through the one instruction model `[changed: F-graphics-25]`; it faults on a missing wait |
| Fuzz | differential: IR interpreter vs ISA interpreter |
| Hardware | a probe list with one entry per "spec says, board unverified" item (§8.6) |
| Report | Vulkan CTS subset |

A board disagreement is fixed in the spec text first, then the interpreter. A test that needs an absent external
tool fails in CI rather than skipping.

## 7. Budgets

Performance is judged on the board, on release builds, by the platform's one budget mechanism
(`platform.md`). Figures are the original's measurements on the Orange Pi 6 Plus; set limits from the rewrite's
first recorded runs.

| Budget | Original | Check |
|---|---|---|
| empty job / boot of GPU | 16 µs / 3 ms (7 after power cycle) | driver test |
| empty frame, clear+draw, 100 draws, two passes, small pass (64²) | 9 / 158 / 559 / 277 / 102 µs (D183) | driver-level tests |
| copy beside another context, 800×600 image / copy + pass | ≤ 3000 / 3500 µs (after fix: 828 / 1023) | loinnir-test equivalent; `gpu.mali.beside_copy_*` |
| compose 4K, 12 windows | ≤ 1.5 ms (1.47-1.49 measured, direct targets) | compositor test |
| compile per corpus shader | ~7 ms | compile test |
| UI frame vs CPU renderer | every channel within 3/255 (D193) | pixel comparison |
| compositor compose under GPU load, realtime | median 0.53 ms vs 5.6 ms at equal priority (D198) | reported |
| glmark2 per scene and score | ≥ 98% of Panfrost on the same board (D183); ours 4838 vs 3064 | board run, only if GL is kept |
| vkmark headless / mailbox window | 9283 / 6051 (re-run ~9100 / 6170) | reported |
| draw recording cost | ~450 ns/draw; 227-draw frame CPU ~300 µs on host profile | CPU bench with a many-draws frame |

A budget line with no runnable check is not a budget. Measurement traps (doc, vk.md): a per-frame `getenv` IPC
round trip halved CPU-bound scenes; run-to-run spread is ~10% between boots; a 17 ms "other context" cost was
our own copy kernel.

## 8. Hardware facts (Mali-G720 "Immortalis" MC10, Cix Sky1)

GPU_ID 0xc8700008, arch 12.8.7, firmware interface 3.13.0 (**key every layout on the interface version, never
the arch**); 8 CSG × 8 CS; 128 work registers; 16 scoreboards; timestamp 1 GHz = CNTFRQ.

### 8.1 Bring-up order (a register read before its block is up is an SError: power cycle)

(read, drivers/gpu/mali, drivers/sky1-reset, driver.manifest; docs/boards/orangepi-6-plus)

1. Clocks `gpu_clk_core`, `gpu_clk_stacks` (SCMI 31, 32). The DSD power-domains entry is a DVFS domain: it powers
   nothing.
2. ACPI `_ON`.
3. Reset `gpu_reset` (RST0 line 9) **pulsed** 20 µs + 20 µs settle; release alone is not enough. Do not pulse the
   RCSU's reset after `_ON`: it undoes `_ON`'s writes and the next access is secure → SError.
4. Open the RCSU Q-channel gate (BAR0 +0x218 bit 0). Only RCSU +0x218 and +0x304 may be read.
5. Read GPU_ID (BAR1). Harvest: shaders = full mask (bits 0,2,4,6,8,10,16,18,20,22) & ~((RCSU[0x304] & 0x0FFFFFF0) >> 4).
6. Disable MCU (it may be running), soft reset (≤ 100 ms), re-mask interrupts, coherency (ACE-Lite + bit 5 if
   offered), SYSC_PBHA_OVERRIDE3 = 0x22000000, SYSC_ALLOC0-7, L2 slice 0 only, AS0, MCU.

Power off reverses it, through devmgr's supply graph (D170), 500 ms deadlines. DVFS: SCMI perf domain 0,
72-1000 MHz; firmware boots at 1000; no governor.

### 8.2 Firmware

- Image `arm/mali/arch12.8/mali_csffw.bin`: validate header and every section, reject whole; skip protected
  sections; keep initial bytes for reload. MCU VM 4 GiB with a 64 MiB window for interface sections; both suspend
  buffers per group; queue control area 8 KiB (output at +4 KiB).
- Boot: MCU_CONTROL auto; global interrupt bit 31 ≤ 1 s; discover and bounds-check slots; global config (cores,
  power-off timer, idle 800 µs, progress); ping ≤ 100 ms; watchdog ping every 12 s.
- **Power-off timer: never 10 ms.** With GLB_PWROFF_TIMER at 10 ms (the generic order's value) the firmware died
  (MCU_STATUS 3, no fault) or the soft reset failed about once in 19 start/stop passes. Use 30 minutes (219
  clean passes). Cause unknown; the firmware's own log (`CSFFW Oops!` strings) is in memory the driver never
  reads: reading it is the first follow-up (drivers/gpu/mali/lib/Control.swift; docs/boards/orangepi-6-plus/cts.md).
  Exactly one constant for this in the rewrite `[changed: F-graphics-21]`.
- Enable MCU_STATUS_CHANGED (GPU interrupt bit 19) and reset on fatal at once.
- **Lost doorbell:** a doorbell landing as the GPU goes idle is acked (GLB_DB_ACK) but never read. Before a
  STATUS_UPDATE, ack global events and ring-and-see a doorbell; re-ring any request unacked after 0.5 ms until
  100 ms, then reset. Normal ack 4-13 µs (drivers/gpu/mali/lib/Link.swift).

### 8.3 Coherency and memory

- The GPU does not snoop for the display despite `_CCA=1`: CPU mappings of GPU memory are write-combining;
  GPU-side mappings may be cacheable.
- Atomics, occlusion counters and workgroup memory need GPU-cacheable mappings; in WC memory atomics raise
  GPU_CACHEABILITY_FAULT or silently do nothing, and counters stay 0.
- A page committed after a Memory object became uncached was zeroed through the cached physmap and never cleaned:
  the kernel must clean on that path.
- The GPU has its own MMU and is trusted with all of memory (no SMMU in front) (D168).
- A vertex tiler shades four vertices at a time and overreads: keep a 12 KiB zero read-only guard before and
  after every mapping.
- BTI stream attachments are ≤ 2 MiB each, a fixed number per stream, shared by all contexts.

### 8.4 Shader ISA findings

- **A wait in an instruction's flow field takes effect after that instruction.** Protect a read by a wait on an
  earlier instruction (or a NOP). The wrong reading produced garbage that was sometimes right by timing
  (docs/gpu/valhall-board-findings.md). Validator and interpreter enforce it.
- A wait is never carried across a branch or another message; a join block's first instruction gets a NOP; a
  block's exits drain all slots.
- Flow values: none 0, wait masks 1..7, wait0126 8, wait 9, reconverge 10, waitResource 12, discard 13, end 15.
- Every conditional branch and every predecessor of a join carries reconverge, never the join. A back-edge copy
  block sits beside its latch.
- FAU limits: an instruction reads ≤ 2 distinct 32-bit words from FAU plus constants, user words from one 64-bit
  slot, never a user word with a special; one FAU page.
- Validator checklist: register class range; even pairs for 64-bit; staging ≥ 2 registers even-aligned ≤ r63;
  slots 0-2 (7 = barrier); ATEST/ZS_EMIT wait slot 6, BLEND/ST_TILE wait 6+7; read- and write-after-message need
  a wait; aliasing accesses wait; no read of a last-used register (read, graphics/compiler/valhall/Validator.swift).
- A texture handle is one value per warp: non-uniform indexing needs a loop over distinct values (WMASK = active
  lanes, verified).
- **Sampling's array-layer word is a float** (rounded to nearest even and clamped), not the uint the spec table
  says; a fetch's layer is an integer (docs cts.md).
- Fragment shaders with implicit LOD, explicit derivatives, CLPER or WMASK need the descriptor's "helper threads"
  bit, or quads shared by two triangles read level 0.
- A multisample fetch reads sampler 0: keep a sampler there.
- LOAD.i8 sign-extends. Past-end LEA_BUF addresses fault: bounds-check texel-buffer stores in the shader.
- RUN_COMPUTE_INDIRECT hangs: load the counts into the job-size registers and RUN_COMPUTE. Branch over zero-sized
  draws and dispatches.
- No float or 8/16-bit atomics in hardware: CAS loops (float add ~12× the integer cost). The loop is unbounded;
  the watchdog ends non-progress `[changed: F-graphics-52]`.
- No geometry, tessellation, clip/cull distance, barycentrics, float64.
- A vertex shader that writes memory is refused: IDVS runs it more than once and past the draw's count.
- sin/cos are wrong beyond ~411000 rad; 32-bit division needs a reciprocal nudged low plus correction. Reuse the
  measured ulp table (man/2/valhallbackend §Precision) as test tolerances.

### 8.5 Command stream, tiler, framebuffer

- **Never set empty-tile-read** (FBD word 12 bit 28): with CRC tables and sampling the fragment run never ends
  (progress timeout, unacknowledged TERMINATE, no MMU fault). CRC read/write and empty-tile write are fine.
- FINISH_FRAGMENT is per tiler context for > 8 layers: each waits only the fragment-run slot, never the slot it
  signals; one HEAP_OPERATION; finishing once leaks chunks.
- Scissor array (primitive flags bit 21) faults DATA_INVALID_FAULT on 12.8: one viewport.
- Linear plane row stride must be a multiple of 64, or the texture unit reads zeros.
- AFBC: 16-byte header per 16×16 superblock, sparse body at 128; never a transfer target. A CRC table's counter
  must be bumped by any write that does not check it.
- Tiler heap: one descriptor, written once and never rewritten (rewriting rewinds the allocation pointer over
  live memory → DATA_INVALID_FAULT 0x312 and device loss). Grows in 8 MiB chunks to 128.
- TILER_OOM: require frag ≤ tiling_done < tiling_start and a live slot in that VM's pool, else fatal without ack;
  grant if passes in flight ≤ target and chunks < max, else reply 0; reply in both registers, ack, toggle the CS
  bit in CSG_DB_REQ, ring. Chunk header 64 B (next VA | size in 4K in low 12 bits); heap context 32 B, L2-line
  stride, zeroed only by the host (drivers/gpu/mali/Service.swift).
- **Incremental render:** a pass that may outgrow the heap (≥ 4096 draws or indirect) splits into two queues; the
  fragment queue registers a tiler-OOM handler around its wait that runs a partial fragment pass, returns chunks,
  clears the polygon-list and completed words and patches the frame shaders to load. Not yet possible with
  resolve, checksums, views, > 8 layers or an unkept depth/stencil: those pass shapes are refused up front
  `[changed: F-graphics-53]`.
- Transfers are compute kernels. A whole-target clear is a pass (0.06 ms vs 0.8 ms). A copy kernel loops over
  rows in ≤ 128 workgroups: one thread per unit costs 17 ns to start against 0.7 ns to move, 20× slower.
- AFBC for images only drawn and sampled, and load/store ops deduced from use, were decisive for performance.

### 8.6 Unverified on hardware (probe list)

Staging registers overwritten before a message read them; a message waiting on its own slot (probe q5); inactive
CLPER source; discarded-lane in subgroup ops; the interpreter's sampler LOD and cube face model; wide texture
handles; storage images other than R32UI; R5G5B5A1/B5G5R5A1 render; an sRGB bit in the render-target descriptor.
Unexplained and unfixed: one whole-board hang at a shading scene start; an intermittent hang at PSCI reset.

## 9. Codecs

The original has **no decoders**: `codecs/` is a manifest index and matcher used only by the file manager, plus a
host-only JPEG decoder in `tools/npu` and a stored-block PNG writer in `shell/drive` (read)
`[changed: F-graphics-54]`. Everything in this section is new design **(inferred)**.

**Scope (first release, Q8):** PNG (all colour types and depths, Adam7), baseline and progressive JPEG, WAV
(PCM 8-32, float, extensible), FLAC (RFC 9639). DEFLATE is a shared library. Video codecs are hardware or
software devices behind the video class (drivers area), not this library. Colour: record gamma/sRGB/ICC, do not
convert; tag non-sRGB (D110).

**Contract**

```
probe(head bytes) -> {format, width, height, pixel format | rate, channels}   // no allocation
decode(input view, output buffer, limits) -> ok | notThisFormat | corrupt | unsupported | limit | truncated
audio: pull interface, frames into a caller buffer
```

- Input is untrusted: never trap, never read past the view; limits (width, height, pixels, bytes) are checked
  from the header before any allocation; truncated data is an error, never a silently partial success.
- The caller owns the output. An image type enforces `pixels = width × height × 4` (RGBA8, straight alpha).
- One decoder per format, one library; untrusted files are decoded only inside a confined translator process;
  host tools link the same library `[changed: F-graphics-58]`.

**Type detection** `[changed: F-graphics-56, -57]`: one typed table. All content signatures are tried first
(offset bounded to a 512-byte head); extensions (ASCII case-folded) only when nothing matches. A codec's manifest
exists only with its decoder; the build emits a typed constant table and rejects duplicate or overlapping entries.

**Tests:** format conformance suites (check licences), differential against host reference decoders (D89), fuzz,
one hostile file per limit and per past bug.

## 10. Open questions for the owner

| # | Question | Recommendation |
|---|---|---|
| Q1 | May implementers use the clean-room `specs/valhall` and `specs/panthor`? The design cannot be built without them or an equal | yes; copy them into the rewrite's inputs |
| Q2 | Cached readback memory with user-level cache maintenance, or uncached everywhere? | cached; confirm the kernel allows EL0 `dc civac` |
| Q3 | Keep the Venus backend? It is the only GPU test path without the board. It takes core-ABI shaders only, so the Vulkan layer is then testable only on the host interpreter and the board | keep, core-ABI only |
| Q4 | Drop the loader, ICD interface, raw Venus driver and Loinnir as a separate library? | yes |
| Q5 | First-release feature set | compute, draw, texture, blend, depth, MSAA, present; then the Vulkan layer; then the rest |
| Q6 | Keep GL ES (about 6k lines plus a GLSL compiler, built to compare against glmark2)? | defer; decide when a program needs it |
| Q7 | Compile cache per process or a system service? | per process first |
| Q8 | First codec set and default size limits | the set in §9; default 16384 px per side and 256 MiB of output, lowered or raised by the caller |
| Q9 | First-party shader language. Today GLSL 4.60 compiled on the host with `.spv` and arrays committed; D059's generated layouts were never built | keep GLSL on the host as a build step, no committed binaries; generate CPU and GPU layouts from one declaration (IDL) `[changed: F-graphics-32]` |
| Q10 | Memory accounting: client-allocated and imported (charged to the client) vs driver-allocated with quotas | client-allocated |
| Q11 | Shareable, revocation-safe virtio-gpu blob memory: does the kernel offer it? | required for Q3 to present without CPU copies |
