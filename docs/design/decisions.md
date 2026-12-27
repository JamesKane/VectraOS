# Decisions and principles to carry forward

## 1. Purpose and scope

This page says which rules and decisions of the original VectraOS bind the rewrite. It is not a subsystem design; the subsystem pages say how.
The reasons behind the changes are in [../extraction/findings/decisions.md](../extraction/findings/decisions.md) (`F-decisions-NN`).

The rewrite drops all binary, source, wire and disk compatibility, so any decision that exists to keep an ABI, a baseline or an imported donor tree alive is dropped.
External standards (hardware, UEFI, PCI, USB, TCP/IP, Vulkan, GLES, FAT32, TLS) still bind.

**Releases.** The first release candidate, RC1, is the Orange Pi 6 Plus with every base component except the GPU,
NPU and VPU ([scope](../architecture/scope.md)). QEMU is a test tool. amd64 in QEMU is required from the start;
nothing amd64-specific is an RC1 criterion. "v1" below is the first version as a whole.

Source limits: the principles and every decision file (D1 to D248; **D197 and D245 do not exist**) were surveyed. D1 to D173 and D175 to D185 were read in full or nearly so; D174 and D186 to D248 by their decision sections, not their "as built" notes. A mark is a judgement on the decision, not a check of its code.

## 2. Principles worth carrying forward

Nineteen: eighteen from the original's twenty-nine, and one on versioning. "Check" is how the rewrite would hold itself to the rule; a rule with none is a wish.

| # | Principle | From | Check |
|---|---|---|---|
| P1 | **One mechanism per job.** No shims or portability layers. Adding one removes another. A second copy of a *rule* counts too (one rule, one spelling). | 1, review.md | review |
| P2 | **Every layer and component pays rent**, and the system fits one head: line counts published; ceilings that only fall report and gate nothing (decision 42: size only reports). | 2, 3 | size report |
| P3 | **The kernel is a setup engine.** Bulk data never passes through it. The call list is small and published; its ceiling is set at the freeze (P19), and from RC1 stabilisation it is checked with the versioning checks (decision 42). | 4, D227 | call count, reported |
| P4 | **Two planes: typed calls for control, shared-memory rings for bulk.** Services are browsable as a namespace; a ring is never the only way to reach one. `[changed: F-decisions-03]` | 5 | per service |
| P5 | **One format per boundary, defined once**: one ring layout, one wire format, one text-record syntax. An exception is a listed, named exception. `[changed: F-decisions-06, -07]` | 6, 7 | lint: one definition each |
| P6 | **One buffer currency:** memory + format + timeline. The timeline is one object, the kernel Counter (kernel §3.6). `[changed: F-decisions-08]` | 8 | class reviews |
| P7 | **One way to wait on many things**, and it covers every source: calls in flight (`call_start`) and timelines included. `[changed: F-decisions-02]` | 9 | ABI review |
| P8 | **Time is an absolute deadline plus leeway**, on every wait. | 10 | ABI has no relative sleep |
| P9 | **Scheduling is fixed priority with budget and period**, and is said that way: no intents and no deadline class. `[changed: F-decisions-01]` | D228 | ABI review |
| P10 | **Batch by default on hot paths.** | 12 | call ABI review |
| P11 | **A budget is a running check or it is not a budget.** It runs and reports. Until RC1 stabilisation none blocks a merge: only a broken build does (decision 14). At stabilisation budgets still only report (decision 42); a limit is never loosened in the change that would fail it. `[changed: F-decisions-10]` | 13, 15 | reported run |
| P12 | **The measuring tool explains:** budgets read from trace events, so the kernel has trace events from the first version. | 14 | boot test |
| P13 | **Add with the first user; remove with the last.** No field, call, primitive or capability query without a user, and no compatibility promise before a release. Replaces principle 16. `[changed: F-decisions-17]` | D136, D137, D138, D89 | unused-symbol report |
| P14 | **Files carry typed attributes and queries are live; the system shows what it is doing.** | 18, 19 | |
| P15 | **The app owns its loop; APIs grow from real programs; a minimal app is at most 12 calls.** Debugging and reload are OS services. | 20 to 23 | minimal-app test |
| P16 | **One front door** for build, boot, test, bench and trace. | 25 | |
| P17 | **Capabilities, not ambient authority.** Authority is an entrance you were given (D240). DMA is confined by an IOMMU (SMMUv3 on arm64, from v1); a device that cannot be is shown `unconfined`, never counted as confined. | 26, D167, D74 | fault tests in QEMU; board check |
| P18 | **Local first; the device runs only our code**, save listed, hash-pinned firmware. Clean room: no GPL source. | 27, 28, D164 | firmware list |
| P19 | **No versioning before a release candidate's feature freeze.** Until then anything may change and is rebuilt together: no protocol version numbers enforced, interface baselines, compatibility checks, append-only ordinals, on-disk version or feature checks, or ceilings that only hold a shape stable. | owner, decision 30 | review; the freeze list below |

Dropped or folded:

| Original | Verdict | Why |
|---|---|---|
| 3 | folded into P2 | same test |
| 11 Intent, not priority | dropped | scheduling is fixed priority with budgets (P9) |
| 15 | folded into P11 | |
| 16 v1 is permanent | dropped | no users, no release; it froze a dead method (D240) |
| 17 errors are values | dropped as a principle | a language property; Vestra decides the spelling |
| 24 apps are single files | dropped | D188 made an app a directory, D124 made it depend on system libraries |
| 29 Swift first, C23 where necessary | replaced | Vestra; C and assembly only where Vestra cannot express it, each file saying why. No C or C++ programs in v1, only because Vulkan is delayed |

Process rules to add (most cost the original time):

| Rule | From |
|---|---|
| A decision that states a fact (a flag, a limit, a baseline) lands with the check that reads it. | F-decisions-13 |
| Status is `proposed`, `accepted`, `built` or `superseded by N`; nothing is built while `proposed`. History goes elsewhere, not appended to the decision. | F-decisions-18 |
| A check that flakes is made deterministic or its budget is deleted with it, openly. | F-decisions-11 |
| Every shipped source file is compiled by at least one test or boot. | F-decisions-12 |
| Each arch's suite has a time target (the original: 5 min), reported; run what a change risks, the whole suite at a milestone (D88). | D88 |
| **Until RC1 stabilisation only a broken build blocks a merge**, on arm64 or amd64. No budget, count, size, ceiling, timing, lint, man-page check or test result does; they may run and report, and a board run that has not happened blocks nothing. Tests are still written, quick and runnable on demand. From stabilisation these gate (decision 42): both architectures build; host unit and QEMU boot tests; the remote-loop fault list; versioning checks. Budgets, size and lint only report. A board run is owed per release, never per merge. | decision 14 |
| arm64 and amd64 are built from the start and tested continuously: architecture-neutral code and the per-arch boundary (kernel, boot, IOMMU interface, which must fit VT-d and AMD-Vi) must hold. | decision 31 |
| Nothing is versioned before the release candidate's feature freeze (P19). The freeze switches on the list below. | decision 30 |

**Switched on at the freeze:** protocol version numbers and their negotiation; interface baselines and
compatibility checks; append-only ordinals; the kernel call-count ceiling and other interface ceilings; on-disk
format version and feature checks. From the freeze on-disk formats change only behind a version or feature
flag: later builds must read an RC1 volume and trusted store (decision 43).

**Not versioning, so in force from the start** (they stop mismatched builds corrupting memory or data): the
loader's compiler-generated interface hashes (system §11), the build stamp, the on-disk format stamp, bounds
and type validation of everything decoded, and checksums.

## 3. Decisions

Marks: **keep** (carry as is, in intent) · **change** (keep the aim, alter the design) · **drop** (do not carry; includes process or one-off records) · **superseded** (the original replaced it) · **Swift-only** (exists because of Swift or its toolchain).
"Defer" work is marked drop with "later" in the reason. Work that is kept but follows RC1 says "after RC1".

### 3.1 Founding (D1 to D19)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 1 | Embedded Swift first, C23 | Swift-only | Vestra replaces it; keep only "each C file says why" |
| 2 | Lift croi and slim it | superseded | D228; cost weeks of trimming a kernel then deleted |
| 3 | Node locally, 9P at the edge | change | 9P2000, not .L (D78, D150); IPC designed from the kernel's call shape |
| 4 | Third-party code only on host | keep | P18 |
| 5 | First board Q8B | superseded | D69 |
| 6 | One wire format | keep | cancel is a kernel notice, not a wire message; no epitaph until it has a user (D137) |
| 7 | Wasm as a process | superseded | D176 |
| 8 | One file system, Taisce | keep | FAT32 read/write beside it (D132) |
| 9 | tile and space workspaces | keep | D116 |
| 10 | Performance contracts | change | gates are told from reports (P11); nothing but a broken build gates before RC1 stabilisation |
| 11 | One front door `vx` | keep | P16 |
| 12 | Names | drop | the rewrite picks its own |
| 13 | SwiftPM for tools, CMake for images | Swift-only | one build tool in the rewrite |
| 14 | No Python in the build | keep | host tools in Vestra |
| 15 | Bring-up over SSH | superseded | D77 |
| 16 | Milestones in order | keep | as amended by D76 |
| 17 | Boot budget history from V2 | drop | new history |
| 18 | Control plane on channels, batched | superseded | Athanor has no channels; keep the batching aim |
| 19 | Ports become rings | superseded | no ports on Athanor |

### 3.2 The Croi trim and early userland (D20 to D54)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 20 to 23 | cut object_bind, FIFOs, sockets, streams, _etc forms, events, thread waits | superseded | a new ABI starts without them; lesson: add with first user |
| 24 | Platinum Indigo look | change | the look stays; frame is D199, themes D222/D223 |
| 25, 26 | cut sleeps, timers, clocks | keep | the intent (deadlines, time page) holds; the list itself is moot |
| 27 | cut display timelines | change | one timeline for display, audio, GPU, video: the kernel Counter (kernel §3.6) |
| 28 to 34, 36, 37 | cut or merge debug, interrupt, event, port, handle, info and vmo calls | superseded | Croi ABI |
| 35 | one test call | drop | tests use a debug build and ordinary authority |
| 38 | debuglog is a read-only ring | keep | the kernel is a producer of the one ring (kernel §3.8) |
| 39 to 42 | array forms of calls | change | decide batching per hot call in the new ABI; Athanor lost it |
| 43 | the one ring and its model checker | keep | session events use it too, in fixed slots |
| 44 | ports as rings | superseded | no ports |
| 45 | one ABI: lifted code uses our headers | drop | nothing is lifted |
| 46 | byte streams on the ring | keep | a named mode of the one ring |
| 47 | tier 1 toolchain | Swift-only | Vestra has one tier, or its own |
| 48 | UTC in a shared page | keep | |
| 49 | one user runtime | keep | |
| 50 | trace rings on the one ring | keep | rebuild it: Athanor has no kernel trace |
| 51 to 53 | arch baselines (rv64, amd64, arm64) | change | keep a stated floor per arch, checked against the build flags; rv64 floor is D155 |
| 54 | wire format unions | keep | design handles-in-unions from the start |

### 3.3 GPU proposals, desktop base (D55 to D82)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 55 | Vulkan underneath, Loinnir on top | superseded | D174 answered it; the Vulkan layer is deferred with Vulkan |
| 56 | GPU memory by intent | keep | |
| 57 | VRAM in memory budgets | drop | later; open, no discrete GPU |
| 58 | one sync mechanism, hazards tracked | keep | barriers name stages only |
| 59 | shader layouts from the IDL | keep | |
| 60 | GPU debugging is validation + trace | keep | |
| 61 | Venus ring is an exception | drop | later; goes with Venus |
| 62 | GPU floor and driver order | change | Mali after RC1; order the rest when the hardware exists |
| 63 | Mac Pro D700s | drop | never built; later |
| 64 | Node batch on a current node | change | keep compound ops if the call shape needs them |
| 65 | start is processargs | keep | |
| 66 | hardware support levels with checks | keep | one table, fewer levels |
| 67 | Node bulk: SQ/CQ + data memory | change | one SQ/CQ slot header, defined once, with per-protocol payloads |
| 68 | capacity and topology scheduling | change | with D235, under fixed priority with budgets |
| 69 | Orange Pi 6 Plus first | keep | the only proven board |
| 70 | oracle tests against 9front | keep | |
| 71 | programs from the namespace | keep | |
| 72 | exit strings | change | the exit message stays in a status page written by the runtime; no kernel exit string |
| 73 | wstat | keep | |
| 74 | drivers with real IOMMUs | keep | SMMUv3 is required in v1 and in Orange Pi 6 Plus bring-up (kernel §3.7) |
| 75 | rio window, cpu, factotum | keep | renamed `terminal` (D217) |
| 76 | disk and desktop before boards | drop | milestone order of the original |
| 77 | cpu as the bring-up link | keep | |
| 78 | 9P2000 core | keep | |
| 79 | Plan 9 /net, /proc, ctl files | keep | |
| 80 | POSIX in tier 1 only | drop | later; no C or C++ programs in v1, only because Vulkan is delayed: revisit when Vulkan returns |
| 81 | /env | keep | |
| 82 | device directories + one ring for bulk | keep | the template for every class |

### 3.4 Services and desktop (D83 to D106)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 83 | kbdfs, HID usages | change | one input service; it serves `cons`, `kbd` and `mouse` as text views, HID usages kept |
| 84 | a read may wait | change | a held call is a pending call that can be waited on and cancelled (`call_start`) |
| 85 | plumber | keep | |
| 86 | the manual is the documentation | change | keep; one record syntax with D109 (F-decisions-07) |
| 87 | notes | keep | |
| 88 | test what a change risks | keep | and design tests to be fast |
| 89 | crypto lifted whole, oracle-checked | change | only primitives with users (D138); keep the oracle |
| 90 | the Ghost | drop | proposed, unbuilt; later |
| 91 | themes are data | keep | |
| 92 | hot reload, plug-ins are processes | change | in-process reload of `loadable` images with no state of their own and of shared libraries by generation (decision 2; system §11.8, §11.11); no migration; a separate process is a host's choice, not a rule |
| 93, 94 | ring read and stream write wait | change | fold into D84's one rule |
| 95 | native applications list | drop | wish list; later |
| 96 | Studio | drop | later |
| 97 | console shell is rc | keep | |
| 98 | a doorbell lends a profile | drop | no profiles to lend; scheduling is fixed priority with budgets, and a call donates the caller's priority |
| 99 | memory pressure ends services in bands | keep | no kill bands (decision 20) |
| 100 | mounts reconnect through the launcher | change | a client reconnects to the service's durable endpoint; the launcher mints badges |
| 101 | warm boot | keep | |
| 102 | proc serves the kernel trace | keep | needs kernel trace |
| 103 | file data on the channel's ring | change | one read path (F-decisions-04) |
| 104 | terminal serves its /net | keep | |
| 105 | Taisce on the block class | keep | |
| 106 | one sd library | keep | |

### 3.5 Desktop, GPU and board (D107 to D147)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 107 | V5 scope | drop | milestone plan |
| 108 | theme layers | keep | |
| 109 | theme files are ndb | change | see D86 |
| 110 | sRGB storage, linear blending | keep | |
| 111 | trusted prompt | keep | as amended by D224, D226 |
| 112 | clipboard | keep | |
| 113 | settings are attributed files | keep | but grants, the lock flag and install records live in a small trusted store outside the encrypted volume, writable only by the launcher (decision 13) |
| 114 | Deskbar wakes on change | keep | a wait-set user, not a thread per source |
| 115 | Settings app | keep | |
| 116 | workspaces, shortcuts | keep | keys per D229 |
| 117 | notices | drop | later; notices are not in the first program list |
| 118 | lock screen | keep | |
| 119 | themes whole | keep | |
| 120 | outputs under devmgr | keep | scale per D203 |
| 121 | GPU stack from todhchai | superseded | by D174 for the design; Venus is deferred, so QEMU renders on the CPU |
| 122 | guide, the manual viewer | drop | later; the guide is not in the first program list |
| 123 | V5 budgets | drop | re-measure |
| 124 | shared libraries for tier 1 | change | shared libraries stay and reload under running programs; one in-process loader, interface hashes (system §11) |
| 125 | production boot unless told | change | self-tests are not in the production build at all (D209) |
| 126 | board rules keyed on firmware identity | keep | |
| 127 | compare with Linux and FreeBSD | change | as D177, after the base exists |
| 128 | CPU features and dispatch | keep | tables, one choice at start |
| 129 | span kernels | keep | |
| 130 | CPPC power and thermals | keep | with D215, D216 |
| 131 | one file cache in pager memory | keep | make it the *only* cache and read path |
| 132 | FAT32 read/write | keep | design is D186 |
| 133 | themes and fonts on the volume | keep | |
| 134 | terminal throughput; encoded scrollback | keep | |
| 135 | forwarded batch doesn't block the tree | change | servers are asynchronous from the start |
| 136 | info answers current layout only | keep | P13 |
| 137 | no cancel/epitaph until used | keep | cancellation is the kernel's `CALL_GONE` notice; no wire cancel |
| 138 | primitives only with a user | keep | P13 |
| 139 | synchronous wake rejected | drop | keep as a measured note |
| 140 | Taisce nodes are pages | keep | |
| 141 | openAhead | change | fold into the one read path |
| 142 | read-only opens are fids | change | cheap opens designed in, one kind of open |
| 143 | dirent and inode cache | keep | |
| 144 | namespace handed down without waiting | change | a namespace is one object to pass, not N clones |
| 145 | FDIO reads the mapping | change | fold into the one read path |
| 146 | scan-out through the SMMU | keep | hardware |
| 147 | desk follows output size | keep | |

### 3.6 Edge, devices and checks (D148 to D185)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 148 | V7 scope | drop | milestone plan |
| 149 | LAN budgets | drop | re-measure |
| 150 | no 9P2000.L | keep | |
| 151 | 9P2000.vx extensions | keep | each with its first user |
| 152 | swarm roles and discovery | drop | later; swarm membership is deferred |
| 153 | snapshots, send/receive, AES-XTS | change | snapshots and AES-XTS kept; send/receive later, with the subvolume format ready for it |
| 154 | devicetree via the loader and devmgr | drop | later; ACPI only |
| 155 | rv64 floor RV64GC+Zba+Zbb | change | later with rv64, which is not in CI until arm64 and amd64 pass; set the floor when a board needs it |
| 156, 157 | PCIe hosts; vendor nodes | keep | hardware |
| 158 | I2C devices are linked devices | drop | later, with devicetree |
| 159 | ring bench publishes every 64 | keep | |
| 160, 161 | devicetree thermals and CPU steps | drop | later; devicetree |
| 162 | K1 PLL read only | drop | later; K1 |
| 163 | ACPI links like devicetree's | drop | later; devicetree links |
| 164 | firmware packages | keep | |
| 165 | `vx mutate` | keep | suites must be fast enough to mutate |
| 166 | model-check DMA lifetimes | keep | check lifetime logic as shipped, on the new objects |
| 167 | one owner a register page | keep | |
| 168 | coherence has a source; trust list | change | an IOMMU confines drivers, so there is no trust list in its place; a master with none in front is shown `unconfined` (decision 27) |
| 169 | supply leases | change | leases replace the object; keep "end revokes before cut" (no kernel supply object: decision 21) |
| 170 | devmgr orders supplies | keep | |
| 171 | whole-machine checks | keep | |
| 172 | count `unsafe` in drivers | change | Vestra's unsafe marking and capability rows; the count is reported, and "only falls" does not gate (decision 42: size only reports) |
| 173 | mali runs command streams | keep | after RC1; hardware facts in the GPU page |
| 174 | core GPU interface, one compiler, Vulkan layer | change | keep the shape: core and Mali, after RC1; the Vulkan layer is deferred |
| 175 | agents beside the user | drop | unbuilt but capture (D210); later |
| 176 | no Wasm | keep | |
| 177 | use-case comparison | change | later; its method (attribute before fixing, close a gap as a budget) is worth keeping |
| 178 | no BSD sockets | keep | |
| 179 | one audio graph | keep | |
| 180 | device audio buffer is not a ring | keep | a listed exception (P5) |
| 181 | audio clock is a counter | change | the audio clock is a Counter; high fixed priority with a period budget, no deadline profile |
| 182 | DMA reach on the stream | keep | |
| 183 | GLES over the core | drop | later; GL ES is deferred |
| 184 | FIFO or mailbox | keep | |
| 185 | partition table edited on disk, then reread | keep | |

### 3.7 Installed system and daily use (D186 to D226)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 186 | FAT32 library and service | keep | |
| 187 | loader makes the boot entry on request | keep | |
| 188 | programs from the volume | keep | one program store, not bootfs and volume with two rule sets |
| 189 | USB stick as sd unit | keep | |
| 190 | TLS as a client library | keep | |
| 191 | crash records | change | the launcher handles every domain's faults and writes the records; no crash hold in v1 |
| 192 | installer | drop | later; `vx disk` makes disks on a host, and updating a running machine over a session is in |
| 193 | UIGPU | keep | one renderer interface, CPU as reference |
| 194 | restart/shutdown; key repeat; layouts | keep | with D225 |
| 195 | hot reload of installed apps | change | launcher serves `apps/<name>/{lib,hot}`; system §11.7, §11.11 |
| 196 | panic quiesce list | keep | kernel `quiesce_register`: bounded WRITE/UPDATE/POLL, at most 8 ops × 128 sets, replayed at panic and before warm boot |
| 198 | GPU priority | keep | its right-to-ask half is superseded by D240 |
| 199, 200 | Haiku window frame, shadows | keep | theme parts |
| 201 | narrow system grants | superseded | no system resource on Athanor; keep "one right per range" |
| 202 | installed system updates its ESP | change | only the A/B path (D204), driven over a remote session |
| 203 | per-output UI scale | keep | logical units from the start |
| 204 | A/B slots, trial boots | keep | design in from the first image |
| 205 | Vulkan CTS report | drop | later; goes with the Vulkan layer |
| 206 | NVIDIA as a GSP client | drop | unbuilt; later |
| 207 | video class | drop | later; the class shape on the Counter |
| 208 | accelerator class | drop | later; same |
| 209 | log levels, self-tests out of release | keep | from the first line of code |
| 210 | screen capture | drop | later; capture is not in the first program list |
| 211 | About app | drop | ordinary app; later |
| 212 | SPI devices | keep | |
| 213 | event readers say what they read | change | IPC gives bounded queues and back-pressure to every server |
| 214 | vblanks from latches | keep | |
| 215 | idle budget excludes network traffic | keep | state budgets so this is not a loosening |
| 216 | no demand governor yet | keep | |
| 217 | `terminal`, not `rio` | keep | |
| 218 | Inspector groups by manifest | drop | later; the Inspector is not in the first program list |
| 219 | audio stream formats, resampler | keep | |
| 220 | reply takes next request (rejected) | drop | the new call ABI has reply-and-receive |
| 221 | address-space lock is a mutex | change | long work under a lock must be preemptible in the new kernel from the start |
| 222, 223 | palette themes, theme packages | change | palette themes and packages kept; no roles version is enforced before the freeze |
| 224 to 226 | alert order, restart closes windows, questions wait | keep | UI guide rules |

### 3.8 Athanor and the interface guide (D227 to D248)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 227 | call ceiling, 38 | change | the count is published from the start; the ceiling is set at the freeze |
| 228 | the kernel is Athanor | change | Athanor is the model for the rewrite's kernel; its ABI is designed, with every area's needs, before userland, and frozen only at the release-candidate freeze (F-decisions-14) |
| 229 | commands on Alt | keep | |
| 230, 231 | window menu; menu bar's place | keep | |
| 232 | per-domain CPU time and pages | keep | accounting in v1 |
| 233, 234 | tiling; undo for files | keep | |
| 235 | fastest free core | keep | |
| 236 to 239 | Trash, Help, keyboard reach | keep | |
| 240 | priority is an entrance | keep | the pattern for all driver-checked rights |
| 241 to 244 | field menu, column sizes and choice, Deskbar corners and pins | keep | UI guide |
| 246 to 248 | focus handed over, Deskbar on an edge, fullscreen covers panels | keep | UI guide |

## 4. Interfaces, behaviour, budgets, hardware

These belong to the subsystem pages. Cross-cutting budgets of the process itself:

| Budget (reported, not gating: P11) | Limit (original) | Check |
|---|---|---|
| Suite per arch on a quiet Mac | under 5 min (arm64 255 s, amd64 284 s at e914fe98) | time the run; report |
| Model check | 30 s (D166) | same |
| Mutation run | 5 min (D165) | same |
| Kernel calls | original 38 (D227); ceiling set at the freeze | count from the ABI header, reported |

## 5. Owner decisions that bear on this page

All are in [open-decisions.md](../architecture/open-decisions.md)'s Decided table; none is open. Here: 15 (a
board run is owed and recorded before a release), 19 (the linking-model exception), 20 (`fs` owns the page
cache, no kill bands), 21 (no supply object), 24 (every hardware test has a person in the loop) and 27 (the
named `unconfined` masters).
