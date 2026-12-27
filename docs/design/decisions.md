# Decisions and principles to carry forward

## 1. Purpose and scope

This page says which rules and decisions of the original VectraOS bind the rewrite. It is not a subsystem design; the subsystem pages say how.
The reasons behind the changes are in [../extraction/findings/decisions.md](../extraction/findings/decisions.md) (`F-decisions-NN`).

The rewrite drops all binary, source, wire and disk compatibility, so any decision that exists to keep an ABI, a baseline or an imported donor tree alive is dropped.
External standards (hardware, UEFI, PCI, USB, TCP/IP, Vulkan, GLES, FAT32, TLS) still bind.

Source limits: the principles and every decision file (D1 to D248; **D197 and D245 do not exist**) were surveyed. D1 to D173 and D175 to D185 were read in full or nearly so; D174 and D186 to D248 by their decision sections, not their "as built" notes. A mark is a judgement on the decision, not a check of its code.

## 2. Principles worth carrying forward

Eighteen, from the original's twenty-nine. "Check" is how the rewrite would hold itself to the rule; a rule with none is a wish.

| # | Principle | From | Check |
|---|---|---|---|
| P1 | **One mechanism per job.** No shims or portability layers. Adding one removes another. A second copy of a *rule* counts too (one rule, one spelling). | 1, review.md | review |
| P2 | **Every layer and component pays rent**, and the system fits one head: line counts published, ceilings that only fall. | 2, 3 | size check |
| P3 | **The kernel is a setup engine.** Bulk data never passes through it. The call list is small, published and capped. | 4, D227 | call count |
| P4 | **Two planes: typed calls for control, shared-memory rings for bulk.** Services are browsable as a namespace; a ring is never the only way to reach one. `[changed: F-decisions-03]` | 5 | per service |
| P5 | **One format per boundary, defined once**: one ring layout, one wire format, one text-record syntax. An exception is a listed, named exception. `[changed: F-decisions-06, -07]` | 6, 7 | lint: one definition each |
| P6 | **One buffer currency:** memory + format + timeline. The timeline is one object, defined before any device class. `[changed: F-decisions-08]` | 8 | class reviews |
| P7 | **One way to wait on many things**, and it covers every source, calls in flight included. `[changed: F-decisions-02]` | 9 | ABI review |
| P8 | **Time is an absolute deadline plus leeway.** | 10 | ABI has no relative sleep |
| P9 | **Scheduling is said in the form the kernel implements.** Keep "intent, not priority" only if the kernel does it; decide before the ABI. `[changed: F-decisions-01]` | 11 | owner |
| P10 | **Batch by default on hot paths.** | 12 | call ABI review |
| P11 | **A budget is a running check or it is not a budget.** Two kinds: *gates* (deterministic: counts, sizes, traced events; block merge) and *reports* (board timing; block a release, not a merge). Never loosened in the change that would fail it. `[changed: F-decisions-10]` | 13, 15 | CI |
| P12 | **The measuring tool explains:** budgets read from trace events, so the kernel has trace events from the first version. | 14 | boot test |
| P13 | **Add with the first user; remove with the last.** No field, call, primitive or capability query without a user, and no compatibility promise before a release. Replaces principle 16. `[changed: F-decisions-17]` | D136, D137, D138, D89 | unused-symbol check |
| P14 | **Files carry typed attributes and queries are live; the system shows what it is doing.** | 18, 19 | |
| P15 | **The app owns its loop; APIs grow from real programs; a minimal app is at most 12 calls.** Debugging and reload are OS services. | 20 to 23 | minimal-app test |
| P16 | **One front door** for build, boot, test, bench and trace. | 25 | |
| P17 | **Capabilities, not ambient authority.** Authority is an entrance you were given (D240). DMA is confined by an IOMMU or listed as trusted. | 26, D167, D168 | board check |
| P18 | **Local first; the device runs only our code**, save listed, hash-pinned firmware. Clean room: no GPL source. | 27, 28, D164 | firmware list |

Dropped or folded:

| Original | Verdict | Why |
|---|---|---|
| 3 | folded into P2 | same test |
| 15 | folded into P11 | |
| 16 v1 is permanent | dropped | no users, no release; it froze a dead method (D240) |
| 17 errors are values | dropped as a principle | a language property; Vestra decides the spelling |
| 24 apps are single files | dropped | D188 made an app a directory, D124 made it depend on system libraries |
| 29 Swift first, C23 where necessary | replaced | Vestra; C and assembly only where Vestra cannot express it, each file saying why |

Process rules to add (none was a principle; each cost time):

| Rule | From |
|---|---|
| A decision that states a fact (a flag, a limit, a baseline) lands with the check that reads it. | F-decisions-13 |
| Status is `proposed`, `accepted`, `built` or `superseded by N`; nothing is built while `proposed`. History goes elsewhere, not appended to the decision. | F-decisions-18 |
| A check that flakes is made deterministic or its budget is deleted with it, openly. | F-decisions-11 |
| Every shipped source file is compiled by at least one test or boot. | F-decisions-12 |
| Each arch's suite has a time cap (the original: 5 min); run what a change risks, the whole suite at a milestone (D88). | D88 |

## 3. Decisions

Marks: **keep** (carry as is, in intent) · **change** (keep the aim, alter the design) · **drop** (do not carry; includes process or one-off records) · **superseded** (the original replaced it) · **Swift-only** (exists because of Swift or its toolchain).
"Defer" work is marked drop with "later" in the reason.

### 3.1 Founding (D1 to D19)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 1 | Embedded Swift first, C23 | Swift-only | Vestra replaces it; keep only "each C file says why" |
| 2 | Lift croi and slim it | superseded | D228; cost weeks of trimming a kernel then deleted |
| 3 | Node locally, 9P at the edge | change | 9P2000, not .L (D78, D150); IPC designed from the kernel's call shape |
| 4 | Third-party code only on host | keep | P18 |
| 5 | First board Q8B | superseded | D69 |
| 6 | One wire format | keep | cancel and epitaph wait for a user (D137) |
| 7 | Wasm as a process | superseded | D176 |
| 8 | One file system, Taisce | keep | FAT32 read/write beside it (D132) |
| 9 | tile and space workspaces | keep | D116 |
| 10 | Performance contracts | change | split gates from reports (P11) |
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
| 27 | cut display timelines | change | one timeline object for display, audio, GPU, video (F-decisions-08) |
| 28 to 34, 36, 37 | cut or merge debug, interrupt, event, port, handle, info and vmo calls | superseded | Croi ABI |
| 35 | one test call | drop | tests use a debug build and ordinary authority |
| 38 | debuglog is a read-only ring | keep | kernel as a producer of the one ring; Athanor's log ring differs |
| 39 to 42 | array forms of calls | change | decide batching per hot call in the new ABI; Athanor lost it |
| 43 | the one ring and its model checker | keep | and make the IPC event ring use it |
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
| 55 | Vulkan underneath, Loinnir on top | superseded | D174 answered it |
| 56 | GPU memory by intent | keep | |
| 57 | VRAM in memory budgets | drop | open, no discrete GPU; later |
| 58 | one sync mechanism, hazards tracked | keep | barriers name stages only |
| 59 | shader layouts from the IDL | keep | |
| 60 | GPU debugging is validation + trace | keep | |
| 61 | Venus ring is an exception | keep | a listed exception (P5) |
| 62 | GPU floor and driver order | change | Mali is built; order the rest when the hardware exists |
| 63 | Mac Pro D700s | drop | never built; later |
| 64 | Node batch on a current node | change | keep compound ops if the call shape needs them |
| 65 | start is processargs | keep | |
| 66 | hardware support levels with checks | keep | one table, fewer levels |
| 67 | Node bulk: SQ/CQ + data memory | change | one of too many read paths (F-decisions-04) |
| 68 | capacity and topology scheduling | change | with D235; decide with the scheduler model |
| 69 | Orange Pi 6 Plus first | keep | the only proven board |
| 70 | oracle tests against 9front | keep | |
| 71 | programs from the namespace | keep | |
| 72 | exit strings | change | keep exit strings; drop the separate status page if a call carries them |
| 73 | wstat | keep | |
| 74 | drivers with real IOMMUs | change | Athanor has no IOMMU: a requirement, not an assumption (F-decisions-05) |
| 75 | rio window, cpu, factotum | keep | renamed `terminal` (D217) |
| 76 | disk and desktop before boards | drop | milestone order of the original |
| 77 | cpu as the bring-up link | keep | |
| 78 | 9P2000 core | keep | |
| 79 | Plan 9 /net, /proc, ctl files | keep | |
| 80 | POSIX in tier 1 only | change | one native runtime; POSIX only for named ports, outside the base |
| 81 | /env | keep | |
| 82 | device directories + one ring for bulk | keep | the template for every class |

### 3.4 Services and desktop (D83 to D106)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 83 | kbdfs, HID usages | keep | |
| 84 | a read may wait | change | with D93, D94: one held-call rule, designed into IPC |
| 85 | plumber | keep | |
| 86 | the manual is the documentation | change | keep; one record syntax with D109 (F-decisions-07) |
| 87 | notes | keep | |
| 88 | test what a change risks | keep | and design tests to be fast |
| 89 | crypto lifted whole, oracle-checked | change | only primitives with users (D138); keep the oracle |
| 90 | the Ghost | drop | proposed, unbuilt; later |
| 91 | themes are data | keep | |
| 92 | hot reload, plug-ins are processes | change | owner 2026-12-27: in-process reload and modules (system §11); a separate process is a host's choice, not a rule |
| 93, 94 | ring read and stream write wait | change | fold into D84's one rule |
| 95 | native applications list | drop | wish list; later |
| 96 | Studio | drop | later |
| 97 | console shell is rc | keep | |
| 98 | a doorbell lends a profile | change | decide with the scheduler model (F-decisions-01) |
| 99 | memory pressure ends services in bands | keep | |
| 100 | mounts reconnect through the launcher | keep | |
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
| 113 | settings are attributed files | keep | |
| 114 | Deskbar wakes on change | keep | a wait-set user, not a thread per source |
| 115 | Settings app | keep | |
| 116 | workspaces, shortcuts | keep | keys per D229 |
| 117 | notices | keep | |
| 118 | lock screen | keep | |
| 119 | themes whole | keep | |
| 120 | outputs under devmgr | keep | scale per D203 |
| 121 | GPU stack from todhchai | superseded | by D174 for the design; Venus stays as the QEMU path |
| 122 | guide, the manual viewer | keep | |
| 123 | V5 budgets | drop | re-measure |
| 124 | shared libraries for tier 1 | change | owner 2026-12-27: keep shared libraries; one in-process loader, interface hashes (system §11) |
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
| 137 | no cancel/epitaph until used | keep | but design cancellation before asynchronous servers |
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
| 152 | swarm roles and discovery | keep | |
| 153 | snapshots, send/receive, AES-XTS | keep | |
| 154 | devicetree via the loader and devmgr | keep | |
| 155 | rv64 floor RV64GC+Zba+Zbb | change | decided, build still says rva22u64; set the floor when a board needs it |
| 156, 157 | PCIe hosts; vendor nodes | keep | hardware |
| 158 | I2C devices are linked devices | keep | |
| 159 | ring bench publishes every 64 | keep | |
| 160, 161 | devicetree thermals and CPU steps | keep | |
| 162 | K1 PLL read only | keep | hardware |
| 163 | ACPI links like devicetree's | keep | one link graph for both |
| 164 | firmware packages | keep | |
| 165 | `vx mutate` | keep | suites must be fast enough to mutate |
| 166 | model-check DMA lifetimes | keep | check lifetime logic as shipped, on the new objects |
| 167 | one owner a register page | keep | |
| 168 | coherence has a source; trust list | keep | |
| 169 | supply leases | change | Athanor's leases replace the object; keep "end revokes before cut" |
| 170 | devmgr orders supplies | keep | |
| 171 | whole-machine checks | keep | |
| 172 | count `unsafe` in drivers | change | Vestra's unsafe marking and capability rows; keep "only falls" |
| 173 | mali runs command streams | keep | hardware facts in the GPU page |
| 174 | core GPU interface, one compiler, Vulkan layer | change | keep the shape; decide how much feature set v1 has (F-decisions-21) |
| 175 | agents beside the user | drop | unbuilt but capture (D210); later |
| 176 | no Wasm | keep | |
| 177 | use-case comparison | change | later; its method (attribute before fixing, close a gap as a budget) is worth keeping |
| 178 | no BSD sockets | keep | |
| 179 | one audio graph | keep | |
| 180 | device audio buffer is not a ring | keep | a listed exception (P5) |
| 181 | audio clock is a counter | change | the one timeline (P6); deadline profile was lost on Athanor |
| 182 | DMA reach on the stream | keep | |
| 183 | GLES over the core | change | scope: ship only if the owner wants GL in v1 |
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
| 191 | crash records | change | debugger and crash hold belong in the kernel ABI design |
| 192 | installer | keep | |
| 193 | UIGPU | keep | one renderer interface, CPU as reference |
| 194 | restart/shutdown; key repeat; layouts | keep | with D225 |
| 195 | hot reload of installed apps | change | launcher serves `apps/<name>/{lib,hot}`; system §11.7, §11.11 |
| 196 | panic quiesce list | change | keep the need; a panic path designed with warm boot |
| 198 | GPU priority | keep | its right-to-ask half is superseded by D240 |
| 199, 200 | Haiku window frame, shadows | keep | theme parts |
| 201 | narrow system grants | superseded | no system resource on Athanor; keep "one right per range" |
| 202 | installed system updates its ESP | change | only the A/B path (D204) |
| 203 | per-output UI scale | keep | logical units from the start |
| 204 | A/B slots, trial boots | keep | design in from the first installer |
| 205 | Vulkan CTS report | drop | later |
| 206 | NVIDIA as a GSP client | drop | unbuilt; later |
| 207 | video class | keep | the class shape; written after the timeline exists |
| 208 | accelerator class | keep | same |
| 209 | log levels, self-tests out of release | keep | from the first line of code |
| 210 | screen capture | keep | |
| 211 | About app | drop | ordinary app; later |
| 212 | SPI devices | keep | |
| 213 | event readers say what they read | change | IPC gives bounded queues and back-pressure to every server |
| 214 | vblanks from latches | keep | |
| 215 | idle budget excludes network traffic | keep | state budgets so this is not a loosening |
| 216 | no demand governor yet | keep | |
| 217 | `terminal`, not `rio` | keep | |
| 218 | Inspector groups by manifest | change | join on domain ids; jobs no longer exist |
| 219 | audio stream formats, resampler | keep | |
| 220 | reply takes next request (rejected) | drop | the new call ABI has reply-and-receive |
| 221 | address-space lock is a mutex | change | long work under a lock must be preemptible in the new kernel from the start |
| 222, 223 | palette themes, theme packages | keep | one roles version |
| 224 to 226 | alert order, restart closes windows, questions wait | keep | UI guide rules |

### 3.8 Athanor and the interface guide (D227 to D248)

| D | Subject | Mark | Reason |
|---|---|---|---|
| 227 | call ceiling, 38 | keep | pick the rewrite's own number |
| 228 | the kernel is Athanor | keep | but the kernel ABI is fixed before the userland is written (F-decisions-14) |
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

| Budget | Limit (original) | Check |
|---|---|---|
| Suite per arch on a quiet Mac | under 5 min (arm64 255 s, amd64 284 s at e914fe98) | time the run; fail the step |
| Model check | 30 s (D166) | same |
| Mutation run | 5 min (D165) | same |
| Kernel calls | 38 (D227) | count from the ABI header |

## 5. Open questions for the owner

1. Scheduling model: fixed priority with budgets (what Athanor does) or intents with deadlines and lending (principles 10, 11; D98, D181)?
2. IOMMU in the kernel's first version, or a listed trusted-DMA system?
3. Decided 2026-12-27 by the owner: not static only. Shared libraries and hot reload stay (D92, D124, D195).
4. Which budgets block a merge, and is a board run required before merge?
5. v1 graphics: core + Vulkan layer only, or GLES, Venus and the CTS too?
6. v1 boards: Orange Pi 6 Plus only? rv64 and the K1 drivers, devicetree and amd64 hardware later?
7. v1 scope: which of the desktop's daily-use features are in the first cut?
