# Drivers: the driver model, the device classes and the hardware facts

Sources are paths in the original (`/Users/jkane/Projects/OS/VectraOS`). `[changed: F-drivers-NN]` marks a departure; see `docs/extraction/findings/drivers.md`. "(inf)" is inferred, "unverified" was not checked, "proposed" is this document's design. Nothing was built or run. No GPL source was read.

Neighbouring documents: `system.md` (IPC, Node, launcher, restart policy, reconnection), `storage.md` §4.9 (block contract), `platform.md` (boot, BootInfo, firmware packages, panic record). The kernel objects this document needs are listed in §3.12.

## 1. Purpose and scope

A driver is one unprivileged program, one per device (or per controller), given exactly that device's registers, interrupts and DMA authority. A device manager (`devmgr`) discovers devices, binds drivers, orders power and dependencies, and takes devices back. A driver fault costs that device, not the machine.

In: discovery (ACPI, PCI; devicetree as a later source), matching, grants, DMA, interrupts, providers (power, clock, reset, pins, buses), lifecycle (bind, stop, restart, removal, shutdown, panic), and the classes block, net, USB, input, audio, display, video, accel, GPU (device side), small buses and sensors.

Machines, ACPI only: the Orange Pi 6 Plus first, and QEMU arm64 and amd64 for tests (amd64 is kept working from the start to keep the per-arch seams honest). **RC1** is the board with every base component but the GPU, NPU and VPU drivers, which follow it ([scope](../architecture/scope.md)).

Out of the first system (keep the door open, write no code): video, accel and camera (decision 7); devicetree and the SpacemiT K1 drivers [changed: F-drivers-15]; EHCI [changed: F-drivers-52]; NVIDIA (D206, never built); Wi-Fi, Bluetooth, camera, serial class beyond a console, TPM; PCI hotplug of real slots; runtime suspend; system sleep.

Test hardware: Orange Pi 6 Plus (CIX Sky1). QEMU virtio, NVMe, xHCI and HDA models for tests.

## 2. Concepts and invariants

### 2.1 Terms

| Term | Meaning |
|---|---|
| device record | one bus-independent description of a device: identity, resources, links, facts, parent. Produced by a bus source (ACPI, PCI, later DT) |
| driver record | static data shipped with a driver: match rules and what the driver needs |
| platform record | data keyed on a board/SoC: facts firmware gets wrong or omits (coherence, DMA reach, power sequence, quirks) [changed: F-drivers-11]. The few facts the kernel needs before user space travel in BootInfo ([platform §3.3](platform.md)) |
| grant | the set of kernel objects one driver instance holds for one device, described by a typed, named table |
| stream | a device's I/O address space behind an IOMMU ([kernel §3.7](kernel.md)) |
| provider | a driver that owns a shared block (clocks, resets, pins, GPIO, a bus, a PHY, SCMI) and serves claims on it |
| link | consumer → provider edge with a specifier (which clock, which reset, which line) |
| session | a client's use of a class device, bound to one session ([system §3.3](system.md): what this page calls a channel) |
| instance | one run of a driver host; numbered by a generation |

### 2.2 Invariants

| # | Invariant |
|---|---|
| I1 | A driver reaches nothing it was not granted: no other device's page, port, interrupt, requester id. Checked by a `confined` self-test per bus kind |
| I2 | One owner per 4 KiB register page (D167). A second user goes through the owner |
| I3 | A page is pinned for a device from attach until the device is **known** not to use it. "Known" = IOMMU mapping removed and invalidated, or device reset confirmed, or power confirmed off. Never a timeout, never the death of the driver |
| I12 | Every bus master is behind an IOMMU stream and reaches only what is attached. A master with no unit in front is named `unconfined` (decision 27), never silently trusted |
| I4 | A register window is usable only while every supply it depends on is live; ending a supply removes the window first (D169) [changed: F-drivers-02] |
| I5 | No completion, fence or buffer return reports success unless the device finished the work. Failure is a state, visible to every waiter [changed: F-drivers-22] |
| I6 | Every session resource dies with its channel; the driver's death is observable by every client [changed: F-drivers-21] |
| I7 | Every blocking wait on hardware has a deadline and a named recovery; no unbounded poll |
| I8 | A driver's main loop never sleeps on hardware while it holds up other clients' requests, `abort`, or interrupts [changed: F-drivers-24] |
| I9 | Firmware-enabled state is inherited: read state before writing; do not touch a register of an unpowered block |
| I10 | Device-written data (ids, lengths, offsets, ring indices) is untrusted: bounds-check against the driver's own records |
| I11 | A driver is told to stop before it is ended whenever anything can tell it; if it cannot confirm, the device counts as running [changed: F-drivers-03] |

### 2.3 Ownership

| Thing | Shape |
|---|---|
| grant | one owner; closing it releases every handle |
| register window | `Registers` owns the mapping; views of it are not kept past a supply release |
| DMA buffer handed to hardware | a loan: retired only by a completion, a queue reset or device reset (I3). The driver library tracks loans and asserts on a leak or reuse |
| register access | only through the driver-support module and the device's register file; review and a build check that no other file includes them |
| clock, random, spawn | passed in as interfaces, so the same driver runs over a model device in host tests (one code path, no `#if` forks) [changed: F-drivers-51] |
| interrupt-path code | does not allocate; a debug build asserts it |

### 2.4 Lock order and threads

One **device-owner thread** per driver instance owns the hardware and all driver state; it waits on one wait-set (interrupts, client channels, provider events, stop notice, timers). Other threads only submit work to it. This replaces per-driver mixes of interrupt threads, dispatcher threads and locks [changed: F-drivers-24]. A second thread is allowed only where a device needs a bounded-latency path (audio), with a single-producer queue between them. devmgr: one thread owns the device table; a driver start or a power transition never blocks it (inf: the original had to spawn a thread because its tree thread could not wait, `drivers/devmgr/Power.swift`).

## 3. Interfaces

### 3.1 Device record

| Field | Source | Notes |
|---|---|---|
| id (stable) | PCI segment:bus:dev.fn; ACPI path; DT node path | used for service name and persistent naming |
| ids | PCI vendor:device, class.sub.progif; ACPI HID + CIDs; DT compatibles | match input |
| parent | bus topology | removal is by subtree |
| registers[] | BAR / `_CRS` / `reg`, each with a **name** | CPU physical; PCI BARs translated through the root bridge (`_TRA`) |
| interrupts[] | MSI/MSI-X capability, `_PRT`, `_CRS`, `interrupts` | trigger and polarity |
| dma | requester/stream id, address width, window (cpu base, size, bus base), coherent, source of each | §3.4 |
| links[] | kind, name, provider id, specifier cells | §3.6 |
| properties | `_DSD` / node properties, typed | the original never served ACPI properties [changed: F-drivers-46] |
| present | `_STA`, config-space answer | |

The bus source is the only code that knows firmware formats. Drivers never parse tables or text dumps of them.

### 3.2 Driver record and matching

Format: one directive per line, unknown directive fatal with `file:line` (keep, `drivers/devmgr/lib/Index.swift`).

| Directive | Meaning |
|---|---|
| `driver NAME`, `class C`, `describe TEXT` | |
| `match pci V:D \| pci-class CC.SS[.PP] \| acpi HID \| acpi-compatible CID \| dt COMPAT` | |
| `fallback` | loses to any other match |
| `dma-bits N` | the device's own address width |
| `own-mmu` | translates through driver-written tables, so no IOMMU confines it; reported `unconfined` (D168; decision 27) |
| `firmware PATH` | only these files are visible to the host (D164, keep) |
| `priority N` | real-time class |
| `needs <link kind> <name>` | proposed: a missing link fails binding instead of failing at run time |

Match order (keep): exact id → compatible (device's order) → class with progif → class → fallback. First level with any match decides; two drivers there bind neither and `status` says so. The build refuses two records sharing a rule.

`leave NAME` + `match` + `reason` records devices left alone (D171, keep); board checks fail on a device covered by neither or both.

Not in the driver record [changed: F-drivers-11]: `dma-window`, `coherence`, `power-write`, `reset-pulse`, `power-clocks/resets`, `write-partition`, `show-partition`. The first six go to the platform record (keyed board + device id, each with a `source` text, D168/D182); partition write grants are machine configuration given by the storage service at run time.

### 3.3 The grant

One startup table, entries `(kind, name, index, handle)`:

| kind | object | names |
|---|---|---|
| mmio | window over one register range | `regs`, `bar0`.., `config`, or the link's role (`shmem`, `mbox`, `phy`) |
| irq | line | `vec0`.., or firmware's name |
| stream | DMA stream | one |
| provider | a claim capability (§3.6) | the link's name |
| node | read-only trees: `firmware/`, `properties` | |
| control | stop notice + acknowledgement channel | |

[changed: F-drivers-14] replaces positional BAR indices, `--bar=INDEX:ROLE` arguments, notice handles hidden under unused PCI-config type numbers, and window names that encode base and size.

devmgr makes each instance's grant from a lease that covers **exactly** those resources (kernel requirement, §3.12) and ends the lease when the instance ends.

### 3.4 DMA

Required in v1 and in Orange Pi 6 Plus bring-up: SMMUv3 confines every driver
behind it ([kernel §3.7](kernel.md) has the unit's design and what is unknown
about the board). The named masters with no unit in front use the same calls
and get physical addresses, pinned but unconfined (decision 27).

`Stream` operations (kernel): `reach(window)` (narrow only, only while nothing
attached), `attach(memory, range, direction) -> segments[(device address,
length)]`, `detach` (invalidates), fault notices, and contiguous allocation
inside the reach.

| Rule | |
|---|---|
| Device address is whatever attach returns; no driver computes an offset (D182, keep) | |
| Behind a unit the stream is an address space: unattached addresses fault. A driver is not trusted with memory it was not given | [changed: F-drivers-01] |
| `direction` is read, write or both; scan-out and sampling are attached read-only, so granting them needs only read rights; a write attach needs read and write rights | |
| Buffers are scatter/gather lists by default. A contiguous request is explicit, sized at bind, and only for hardware that needs it | [changed: F-drivers-16] |
| Coherence is a property of the stream; the allocator returns memory that suits it (cached, or uncached + barrier rules). Uncached memory needs no stream. No lock or atomic may live in uncached memory; no syscall buffer either | |
| Coherence source: platform record over `_CCA` over default; `status` names the source (`_CCA` alone is wrong on the Sky1) | [changed: F-drivers-17] |
| Barrier before publishing to a device, store barrier completing before the doorbell: one `kick()` primitive owns both | [changed: F-drivers-27] |
| Attached pages are charged to a budget, with no fixed record limit | [changed: F-drivers-39] |
| A fault is delivered to the stream's holder; the class framework treats it as a device failure (§3.7) | |
| devmgr creates each stream from its own lease and keeps a handle. On instance end it is frozen (mapped, pinned) until I3 is satisfied: reset by devmgr, power cut confirmed, or release to abort. A second stream for the requester only after the first is released | [changed: F-drivers-04] |

**Bridge windows** (M6; [M06-1](../milestones/lld/M06-1-acpi-aml.md) §4.3). A
segment's host bridge windows are in AML. Where they are read in full, devmgr
excludes them, every BAR and bridge window it enumerated, and config space; the
rest below 4 GiB is usable. Where they are not, it excludes every bus address
below 4 GiB and every BAR and bridge window above it (owner, 2026-12-31): safe
on any machine. A host bridge is present if an MCFG allocation names its bus,
whatever `_STA` says.

**What a grant may hold** (M4). A memory BAR is granted only if its pages hold
nothing of another function or of config space, every bridge above forwards
them, and its size can be believed. The pages of the MSI-X table and pending
bits stay with devmgr, which writes the table, and only in a BAR that passes
those tests. Config space is granted read-only. If any function found could not
be recorded, nothing is granted. A BAR of a
root-bus function must lie in a window of its host bridge; where the windows
are not known it is taken at its word.

### 3.5 Interrupts

- Message interrupts preferred; vectors as many as the class wants (multiqueue) [changed: F-drivers-18]. The kernel does not mask message vectors: ack **before** reading device state (MSI); for wired lines clear the cause, then ack.
- A wired line is masked by the kernel from arrival to ack; bind after the device is quiet and ack once to clear a leftover.
- A shared wired line is demultiplexed by the kernel (decision 21): every holder is notified, and the line is unmasked when all have acked (the original gave the second driver nothing) [changed: F-drivers-18].
- No periodic "lossy interrupt" polling in the framework. A driver that needs a watchdog timer arms one with a deadline while work is outstanding [changed: F-drivers-19].
- Interrupt delivery is one wait-set key on the owner thread; `revoked` means the device was taken.

### 3.6 Providers: power, clock, reset, pins, GPIO, buses, PHY

One mechanism replaces the original's three bring-up paths (DT links walked by the driver, devmgr's `power-up graph`, driver-run SCMI/AML) [changed: F-drivers-12].

A link yields a **claim capability** for exactly one thing (one clock, one reset line, one GPIO pin, one I2C address, one SPI chip select, one PHY port), typed per kind [changed: F-drivers-13]:

| Kind | Operations | Errors |
|---|---|---|
| power domain / supply / clock gate | `enable() -> Lease`; drop = disable request. Provider counts holders; off only at zero; always-on stays | unavailable, busy |
| clock rate | `rate`, `setRate` (only if sole holder) | range, busy |
| reset | `assert`, `deassert`, `pulse(us)` = hold, release, wait | |
| pin state / GPIO | `set`, `get`, `direction`, `watch -> events`; released claim restores safe state | busy |
| i2c | `transfer(write ≤256, read ≤256)` (address fixed by the claim) | noDevice, nak, busError, arbitrationLost, timedOut, tooLong |
| spi | `transfer(speed, mode, bits, ≤4096)` | as above, one error set for all controllers |
| phy | `powerOn(mode)`, `powerOff`, `setRate` | |

- Claims are held by the consumer's channel: they are released when the consumer dies (the provider restores counts). A provider restart is visible to consumers as `gone`; the framework reopens and re-asserts the claim set, or the consumer exits [changed: F-drivers-47].
- A provider restart must not glitch outputs: it reads hardware state and rebuilds its counts from devmgr's claim table, not from zero [changed: F-drivers-47].
- In M4 (`lib/claim`) there are power, clock and reset claims: a session on a badge of the provider's endpoint whose cookie names the kind and the thing. No provider is built yet, so devmgr mints none and grants carry no `provider` entry; the first provider adds both. Pins, buses and PHYs get their operations with their providers.
- Power-up of a device is data: `[domain…, clock…, supply…, reset…]` from links plus the platform record's order, filter and pulse width, run by devmgr before the driver starts. Power-down is the reverse, after supplies end.

### 3.7 Driver lifecycle contract

Every driver implements, by the framework (not by opting in) [changed: F-drivers-03]:

| Entry | Contract |
|---|---|
| `probe(grant) -> Device \| Failed(reason) \| Absent` | quiet/reset the device first (it may be running from firmware or a previous instance), then report `quiet` as a typed call. No status-text sniffing, no exit-code meaning [changed: F-drivers-04] |
| `serve(session)` | class interface |
| `quiesce(deadline) -> stopped \| running` | stop DMA, interrupts, on-device firmware; default is `running` |
| `removed()` | hardware gone: touch no register, fail everything with `gone`, release |
| `health` | `ok \| degraded(why) \| failed(why)`, pushed to devmgr |

Stop steps run last-added first and have their own deadlines; they must not call back into devmgr (keep, `drivers/host/HostShutdown.swift`).

In M4 the framework (`lib/drvhost`) gives a driver these: its probe, its class's operations, its `quiesce`, and a deadline for what is at the device. A request overdue (block: 30 s + 1 s/MiB; a frame to send: 5 s) or a stream fault resets the device and fails what it had (`timed_out`, `io`); the third reset in 60 s ends the driver. devmgr pings a ready driver every 2 s and ends one that leaves three unanswered, or is not ready in 10 s. `quiesce` is asked before a restart, with 2 s to answer. A driver reports failure by ending; the pushed `health` value and `removed()` come with the first bus that can use them (§4.4). Built of removal: devmgr ends the instance without touching the device and keeps its stream unless a unit is in front or the bus says it cannot master; no bus reports one yet, so only a debug `ctl unplug` does. `events` is a text of the last 64, read again rather than waited on, and `trust` lists unconfined devices; `ctl`'s `unbind`, `bind`, `quiesce` and `power` are not built.

devmgr registers for each bound function, in the kernel's panic list, clearing its bus-master bit (kernel §3.7).

Not yet bounded in M4: a client may ask devmgr for any number of connections to a device, each a badge charged to devmgr, and its sessions share the 4 places of a driver. A limit per opener comes with the namespace's knowledge of who opens.

**Device failure** (hang, controller error, all-ones reads): the class framework moves to `resetting`: fail or hold outstanding requests, reset the device (queue, function-level, provider reset), re-initialise, resume. Three resets in 60 s (proposed) → `failed`, everything `io`, stream frozen until I3 [changed: F-drivers-23].

### 3.8 devmgr's tree

| File | Content |
|---|---|
| `status` | one line per device: id, ids, class, service, state, dma (`confined by X` / `window …` / `all of memory`), coherence + source, supplies, kept memory |
| `events` | stream of `added/bound/failed/removed` with generation [changed: F-drivers-09] |
| `ctl` | `quiesce`, `power DEVICE on\|off`, `restart SERVICE`, `unbind/bind` |
| `dev/<class>/<name>`, `drivers/<service>/` | class devices; each host's own tree |
| `trust` | devices whose DMA nothing confines (D168) |

Device names: class + stable identity (bus path) with a small ordinal, assigned in bus-path order at each boot (§7); consumers that care which disk or NIC use GUID/label/MAC, never the ordinal. A name appears when the device is ready; clients wait on the directory [changed: F-drivers-09, -10].

### 3.9 Class sessions (common to all classes)

One "port kit": `open -> Session` (channel), `buffer(size) -> (Memory, id)` (host-allocated or client-attached), submission/completion ring pair (the one slot header of the system layer, per-class payloads), timeline (a kernel Counter), `abort`, per-client and device-wide budgets charged and released truthfully. Used by block, video, accel, camera, display present; D207/D208 had two near-copies [changed: F-drivers-43].

| Rule | |
|---|---|
| Every submit completes exactly once, with status; refused slots complete with an error | [changed: F-drivers-44] |
| Completion errors: `invalid, unsupported, io, timedOut, aborted, gone, lost` | |
| A buffer is the device's from submit to completion; it is returned only after the engine is confirmed stopped | [changed: F-drivers-22] |
| Channel close = stop its work, confirm, free; if stop is not confirmed, the memory moves to the frozen set | [changed: F-drivers-21] |
| `capabilities` lists only what is implemented | [changed: F-drivers-44] |

### 3.10 Classes

#### Block (contract: `storage.md` §4.9)
`Disk { name, sectors, sectorSize(512|4096, honoured), readOnly, start(read|write, sector, buffers, done), flush(done), discard, reset() }`.
- `done` exactly once. Flush covers writes already answered (keep). Deadline 30 s + 1 s/MiB outstanding, then `reset()`, which **must** stop the queue at the device and then fail or reissue [changed: F-drivers-25].
- One library helper owns slots, splitting, waiting requests, refcounts, cancel and reset; drivers supply `issue` and `reap` [changed: F-drivers-26].
- Media: `change(medium?)` for every removable path (SD, USB); I/O on none = `noMedium` [changed: F-drivers-36].
- Write safety on a shared disk (keep): one submit-point gate judged from the command actually issued (`drivers/block/nvme/lib/Gate.swift`); a writable partition only if both GPT copies are good, equal and stable on re-read (`Writable.swift`). Which partitions (decisions 37, 38): the ESP is configured nowhere, it is the boot partition BootInfo names; the volume is added by GUID and type in the node files, and the driver still checks both.

#### Net
`NIC { mac, link{up,mbps}+events, setFilter(promiscuous, multicast list), rxBuffers/txBuffers, start, stop }` [changed: F-drivers-29]. Frames 60..1514 (jumbo out). Transmit has completion and backpressure; a drop is counted and documented, not reported as sent [changed: F-drivers-30]. Link watching and fallback MAC (random, locally administered) live in the class, not the driver. One receive queue per vector. The stack above owns conversations (ether files).

A posted receive cannot always be withdrawn from a device (virtio's cannot without resetting the queue), and a session that ends must not wait for a frame. Such a driver gives the device its own buffers and copies each frame to the sessions waiting for one; a frame nobody waits for is dropped and counted. In M4 the contract is receive and transmit on a port session, with the MAC address, longest frame and link state read once; link events and filters come with the network stack.

#### USB
`xhci` host + one bus library (hubs, enumeration, HID, mass storage), in the host's process.
- Transfers are asynchronous (submit/complete) for control, interrupt, bulk; control OUT data stages supported [changed: F-drivers-31].
- Error recovery clears halt/toggle on **both** host and device (inf, unverified).
- Removal: subtree `removed()`; held keys/buttons released; pending requests `gone`.
- Controller error (HSE/HCE): full reset and re-enumerate [changed: F-drivers-23].
- One disk unit per storage device, not one per controller.

#### Input
Driver → input service: HID usage press/release and pointer records (keep D83), over a per-source channel; the service releases everything a source holds when its channel closes [changed: F-drivers-32]. LEDs go back down the same channel.

#### Audio (D179–D181, D219)
- Stream = one cyclic buffer in hardware layout, ≤256 KiB. The driver publishes period constraints and a default (8 periods of 1024 frames, lead 2); the mixer asks for 256 × 8 and accepts what `prepare` returns.
- Operations: `capabilities` (includes period alignment constraints), `prepare(format, period) -> buffer`, `lend() -> Memory`, `clock() -> Counter`, `start`, `stop` (asynchronous; completes when periods are returned), amplifiers/level.
- **The driver zeroes each period after the device consumes it**, so lateness by class or lessee is silence, never a replay [changed: F-drivers-33].
- Position comes from the device's DMA position (or time), not from `(now − last) mod periods`, so a late service cannot lose a lap.
- Device error or unchecked status → stream `failed`, visible in `status` [changed: F-drivers-34].
- Separate paths for playback and capture; no shared blocking dispatcher.

#### Display (D120, D146, D184, D214)
| Call | Semantics |
|---|---|
| `outputs`, `edid`, `modes` | |
| `setMode(output, mode)` | typed errors `noSink, tooFast, invalid, trainingFailed, unavailable`; claim taken only on success |
| `makeImage(format,w,h) -> (Memory, image)` | driver allocates; global budget |
| `present(output, image, damage) -> latched` | the only way to show; returns when latched |
| `blank(output)` | |
| `latched`, `outputsChanged` | |

One semantics on every backend (virtio does transfer+scanout+flush inside `present`) [changed: F-drivers-37]. No `attach`. An image is freed only once the engine cannot read it. A failed latch puts the output in `lost`, and recovery re-programs it.

The transmitter/link driver is separate (`display.link`: `sink, edid, capacity, claim, stop, start(timing), sinkChanged`). The link keeps the **desired** timing: after hotplug, lost link, or a restart of either side it re-establishes it; `claim` is explicit [changed: F-drivers-38].

#### Video and accel (D207, D208), not in v1
Port kit plus: video `codec, format, size, option, start, stop, flush, reuse`; accel `load(model Memory), unload, abort`. Each `start` makes a fresh firmware-session object; `stopped` is a flag set before the firmware is asked; a flush or stop timeout fails the session. Resolution change: `sequence` event → `reuse`, or flush + new pool.

#### GPU, device side (D121, D173)
**After RC1** (decision 29), as are video and accel. The interface is
[graphics §4.2](graphics.md). It follows the port kit's session, quota and
teardown rules but not its SQ/CQ, and there is no driver `buffer` call: clients
bring memory. The GPU translates through its own MMU, so no IOMMU confines it
(decision 27; after RC1 the kernel is to own its page tables).
- One device-owner thread owns reset; stop = device `lost`, never "reset succeeded" [changed: F-drivers-40].
- A group fault loses that group; an MMU fault loses every group of the address space; the core maps either to a sticky device `lost`.
- A fence is a kernel Counter with its sticky status; it never succeeds on fault, reset, refusal or close [changed: F-drivers-22].
- Completion objects the kernel driver trusts are not writable by the client, or are validated against issued sequence numbers [changed: F-drivers-41].
- Reset: cap and back off; ban the context that caused two resets; skip per-group suspends when firmware is dead.
- Generic CSF core + a platform record for Sky1 power, harvest and coherence [changed: F-drivers-42]. Per-client limits on pinned memory, heaps, groups and contexts.

### 3.11 Small devices
Thermal, RTC, PMIC, Type-C: typed interfaces (`temperature`, `time get/set`, `regulator`, `plug events`), not `ctl`/`status` text parsed by other programs.

### 3.12 What the kernel must provide

| Need | Why |
|---|---|
| A lease = explicit resource set (MMIO ranges, ports, lines, requester ids, vector budget); derive takes a subset (see F-kernel-01) | I1 |
| Stream as an address space with an SMMUv3 backend: direction, invalidate, fault notices, IORT reserved ranges, ITS device isolation, freeze and release to abort ([kernel §3.7](kernel.md), F-kernel-02) | I3, I12 |
| Supply ordering (D169): no kernel supply object (decision 21); devmgr derives one register lease per (instance, supply set) and ends it before cutting a supply | I4 |
| A Trap function mask on a lease set, so clock, reset, capacity and power functions go to different holders | narrowing |
| Lease end severs every derived window and line everywhere; stream lease separate (keep) | restart |
| Shared wired line demux | §3.5 |
| Panic quiesce list: bounded WRITE/UPDATE/POLL ops registered by devmgr per device, replayed with no allocation or lock (D196) | §4.6, [changed: F-drivers-05] |
| Firmware reserved regions (IORT RMR) identity-mapped before a unit is enabled; never an invalid stream entry while claiming | scanout survives |
| Counter as the timeline (GPU, audio, display) | I5 |

**What M4 built, and what waits.**

| Piece | State |
|---|---|
| block helper (slots, waiting, deadline, reset, cap) | `lib/drvclass`, used by virtio-blk and virtio-net; class constants in `drvclass/block.h` and `net.h` |
| stream faults | the framework binds a Signal with `stream_notify`, as well as looking at each interrupt; no boot test makes a fault with no interrupt |
| vectors | one MSI-X vector a device; more, plain MSI and wired lines come with the first device that needs them (M6, M7) |
| ordered shutdown (§4.5) | M5, with warm boot, its first caller |
| `needs`, `own-mmu`, `dma-bits` below 64 | a record that has one is refused until something acts on it |
| `waiting(provider)` | with the first provider (M6) |
| coherence | the Stream's `coherent` bit; no source, override or `status` field until a board needs one (M6) |
| devmgr's death | the launcher resets the machine by a Trap it keeps; the quiesce list runs first |
| orphaned quiesce sets | a set whose holder only closed the window stays through a later revocation of its lease; only a holder with `MANAGE` on a window (devmgr) can make one |

## 4. Behaviour

### 4.1 Boot

1. Get the lease root and firmware tables. 2. Load ACPI namespace (interpreter tolerates missing references); enumerate PCI over MCFG, never reading an undecoded bus. 3. Build device records, apply platform record. 4. Set up IOMMUs, honouring RMRs; bind no driver to a master behind a unit that failed. 5. Bus mastering off on every function not inherited (framebuffer's kept). 6. Match; order by links (providers first; a cycle is an error reported, not broken by guessing). 7. Start every ready host without waiting for others. 8. Publish the tree **at once**; devices appear as they become ready [changed: F-drivers-09].

### 4.2 Binding state machine

```
unbound ─match→ waiting(providers) ─ready→ powering ─ok→ probing ─ready→ running
   ambiguous          │ provider failed        │ fail          │ fail
                      └────────────────────────┴──→ failed ←───┘
running ─fault/exit→ severing → freezing(stream) → restarting (≤5 in 30 s, backoff) → probing | failed
running ─stop/power off→ quiescing → severing → off
any ─device gone→ removing → removed
```

A consumer whose provider failed is **not** started; it is `waiting(provider)` and starts if the provider recovers [changed: F-drivers-07].

### 4.3 Instance end (crash, hang, restart)

| Step | Action |
|---|---|
| 1 | End the register/interrupt lease: all windows unmapped, lines released. The dead driver can no longer reach the device |
| 2 | PCI: interrupts and bus master off; read command register (flushes posted writes); wait Transactions Pending ≤250 ms; function-level reset if present (100 ms settle, ≤1 s to answer); restore saved header, PCIe controls, LTR, L1SS; command = INTx off (`drivers/devmgr/pci/FunctionStop.swift`, keep) |
| 3 | Platform: pulse resets, or cut supplies (own-MMU masters with firmware are not stopped by a reset) |
| 4 | Stream: if step 2/3 confirmed → end it. Else release it to abort (invalidated) once the reset has been tried; it stays frozen until then |
| 5 | Sessions: channels closed; clients see `gone`, reattach (`system.md` §5.1) and rebuild state |

A hung driver is detected by class deadlines and a devmgr health ping (proposed); then it is ended as above.

### 4.4 Removal (unplug)

Buses that can report removal (USB, SD, DisplayPort sink, later PCIe slots) remove the subtree: `removed()` to each driver, clients get `gone`, stream freed only after the bus confirms the device cannot master. All-ones reads are treated as removal by the framework. A bus driver that restarts removes and re-adds its children [changed: F-drivers-06].

### 4.5 Shutdown, reboot, warm boot, power off

Order (keep, `drivers/devmgr/lib/Quiesce.swift`): (1) stop binding; ask every host to `quiesce` at once, 2 s shared; (2) end those hosts; (3) bus mastering off on every PCI function but bridges, 500 ms shared for pending; (4) reset platform devices; cut power of own-MMU masters that did not confirm; (5) then providers, 500 ms; (6) report devices that may still write. Warm boot is refused if any remain; reboot only if one needs a power cut; power off proceeds. Services that hold disks flush before step 1 (`system.md` §7.3).

### 4.6 Panic, watchdog, devmgr failure

- Kernel replays the panic quiesce list (devmgr registers: bus-master-off for every PCI function; platform devices' halt writes while powered; removes a set before power goes) [changed: F-drivers-05]. Measured: 5.75 ms for 8 sets on the board (D196). Bus mastering left on was what killed the next kernel.
- devmgr holds the lease root and the streams; its death resets the machine (accepted). Keep it small: the AML interpreter is its own program, `acpi`, with no hardware access in M6 ([M06-1](../milestones/lld/M06-1-acpi-aml.md)); thermal/CPU performance text and framebuffer export move out of the root holder where possible [changed: F-drivers-08].

### 4.7 Power off/on of one device

`ctl power D off`: refuse if a running dependent holds a claim [changed: F-drivers-02]; quiesce; end host; end supplies (500 ms; the kernel unmaps at the deadline); providers cut in reverse order (500 ms each, else `stuck`). `on`: up sequence, new supplies and windows, new instance.

## 5. Budgets

| Budget | Value | From | Check |
|---|---|---|---|
| quiesce, all drivers together / providers | 2 s / 500 ms | code | boot test with a driver that never answers |
| supply end; provider cut confirm | 500 ms each | D169/D170 | model + board test (GPU off/on, id re-read) |
| FLR: pending wait; answer after reset | 250 ms; 1 s | code | host test over a model config space |
| block request deadline | 30 s + 1 s/MiB | `drivers/block/lib/Deadline.swift` | model device that never completes: request must finish |
| restart storm | 5 in 30 s | supervision library | crash-loop test |
| panic quiesce replay | ≤8 ops × 128 sets, polls ≤20 ms total | D196 | checked at registration |
| interrupt wakeups, idle desktop | a count per 60 s (original: 3,670 after removing 50 ms polls, from 20,899) | roadmap | measured in a hardware session |
| boot: devmgr never delays the tree | 0 s wait (was 10 s patience) | proposed | boot test with a silent driver |
| IOMMU | a provoked DMA outside an attach, and a write to a read-only one, both fault and are reported | decision 11 | QEMU arm64 `iommu=smmuv3`; board test on the PCIe unit |
| every class | restart, unplug, hang, DMA-after-death scenarios over a model device | proposed | host tests; a fault-injection boot |

No budget blocks a merge before RC1 stabilisation (decision 14); they report. Hardware timings are judged only on the board. Every board test or measurement has a person present (decision 24) and is batched ([remote loop §3.1](../architecture/remote-loop.md)). Host tests must compile the same driver-support code that ships [changed: F-drivers-51].

## 6. Hardware facts worth keeping

Read from the original's code, pages and board notebook; not re-measured. Facts that came only from the Croi-era kernel may not have been re-run on the current one.

### 6.1 Firmware and platform (CIX Sky1, `docs/boards/orangepi-6-plus/README.md` = R)

| Fact | Source |
|---|---|
| ACPI only, no SPCR; console from DBG2, PL011 at 0x40d0000 | R:67-83 |
| DSDT names nonexistent `I2C0.UXC0-3` | R:79-81 |
| Never read a PCI bus no MCFG allocation decodes: the read never completes | man/8/devmgr |
| `_STA` lies (GPU power resource says on while `_ON` not run): run `_ON` at first use | R:413-417 |
| `_CCA` wrong for the GPU (says coherent); display, video, xHCI, NPU say 0 | R:195-232 |
| `_DSD power-domains {SCMI.DVFS, n}` is a performance domain, not power domain n | R:1567-1573 |
| AML's own SCMI agent answers NOT_FOUND for every clock: use mailbox 6 (but thermal `_TMP` goes through it) | R:148-168 |
| Two SMMUv3: PCIe 0x0B010000 (left on), display 0x0B1B0000 (off); requester ids map 1:1; RMR = GOP framebuffer 0x84800000, 8 MiB; size the display stream table by named-component ids too | R:388-402 |
| PCIe SMMU: `dsb` to device memory before moving the command producer index | R:403-405 |
| GIC-700 ITS not coherent; erratum 2941627; SPI block 30 unimplemented | R:87-97 |
| SBSA watchdog refreshes only by writing WOR | R:113-116 |
| PSCI SYSTEM_RESET hangs about 1 in 35-46 (also under FreeBSD); unfixed. Wait for all cores off first | R:455-519 |
| Device DMA memory must be Normal (never Device): NPU ran 10× slower | R:123-127 |

### 6.2 PCIe, NVMe, SD, network, USB

| Device | Fact | Source |
|---|---|---|
| NVMe | relaxed ordering off behind the Sky1 SMMU; re-enable bus master after warm boot; Identify vendor ≠ PCI vendor proves DMA never landed; disable before configure | drivers/block/nvme/Main.swift:39-48 |
| SDHCI (not in RC1, decision 41) | check R1 on data command and CMD13 after writes; ignore OUT_OF_RANGE at last sector; UHS off (CMD11 wedges the card until power loss); MSI ack before status read, INTx after; byte addressing on SDSC; K1 forces card clock for 1.8 V, tunes to middle of longest CMD19 window | drivers/block/sdhci/lib/Host.swift, Main.swift:63,207 |
| RTL8126 | RXDV gate around reset; advertise 1 G by default (2.5/5 G offer = 16 s link); keep a warm-boot link (saves ~3 s); load Realtek MAC/PHY code only if version differs; microcode needed on rev _2 | drivers/net/rge/lib/Chip.swift:148-503 |
| K1 EMAC | stop firmware DMA first; 10 ms each side of soft reset; PHY link bit latches low (read twice) | drivers/net/k1-emac |
| xHCI | 32-bit capability reads; 1 ms after HCRST; ERSTBA last; re-check ring after clearing EHB; first TRB cycle bit last with barriers; toggle restart by drop+add endpoint; 64 KiB-aligned bulk buffers; hot-reset USB3 ports; take over from firmware | drivers/usb/xhci/lib |
| USB | 100 ms debounce, 10 ms after SET_ADDRESS; tolerate senseless CSW residue; unsupported SYNCHRONIZE CACHE = no cache; TUR patience for spin-up; parse HID report descriptors (mice lie about boot protocol); ignore roll-over reports | drivers/usb |
| DWC3 | never suspend PHYs; assert resets 2 ms | drivers/usb/lib/DWC3.swift:83 |
| virtio | keep the driver's own chain records so device-written ids cannot free descriptors | drivers/virtio/lib/Queue.swift:142 |
| Sky1 board | microSD slot is a USB card reader that vanishes after warm boot until reinserted, so it is served by USB storage and RC1 needs no SDHCI driver (decision 41) | man/3/xhci |

### 6.3 HD Audio (Sky1 IPbloq)

DMA works only from the 2 MiB carve-out at 0xD0C00000 (bus 0x40C00000), not the documented 2 GiB window; cause unknown. Audio NoC: bus = CPU − 0x90000000. Word-only registers with W1C masking; poll RIRB (its status bit will not clear); immediate-command fallback; clear SSYNC before RUN; 100 µs stream reset; barrier before handing each write-combining period (else buzzing); power = six SCMI parents, ACLK `_ON`, S5 reset 31, then RCSU words 0x07000034=0x20000000, 0x07001000=0x80000078; CRU reads 0 before that. ALC269 board pin verbs are board data, keyed on the board [changed: F-drivers-34]. (`drivers/audio/hda`, `clock/sky1-audss`)

### 6.4 Linlon-D6 display engine and DisplayPort (`drivers/display/linlon`, `dptx`)

| Fact |
|---|
| Reading any register of an unpowered engine stops the machine: require power state exactly "on" |
| The engine never snoops: uncached contiguous images, barrier before pointing a layer at one |
| Accessing a non-existent input id faults; each block type has a fixed count. A refused write shows only after the store: read GCU status after each step |
| Clear stale CVAL raw status before CONFIG_VALID; confirm latch by raw status/IRQ, 100 ms |
| Teardown needs **two** latches (layers/inputs/scalers off, then IPS+timing), then GCU inactive |
| Mode set: stream stop → path off → timing off → pixel clock off/rate/on (read back) → pulse ip_reset 1 ms → GCU active, IRQ mask, layer alpha map → layer→CU→IPS→timing → latch → stream start. Same timing: change only the path, one latch. ±0.5 % clock accepted |
| Sync polarity is inverted relative to the sink's; keep firmware's prefetch/prog lines |
| SMMU ids for engine n: 6n, +1, +3, +4, +5 (+2 AFBC). Claiming must never leave an invalid stream entry (D146) |
| dptx shares the engine's power domain with no `_PR` of its own: check engine power first; enable PHY pclk before mapping (a gated read hangs); require AUX divider ≥10 |
| Interrupt cause is (presumed) clear-on-read; discard firmware's pending cause before unmasking |
| AUX: retry ≥3 on timeout or short reply (1.1a), retry DEFER with delay; restart an EDID block rather than re-reading a chunk; first DPCD read ≤500 ms after plug |
| PS185 (HDMI bridge) drops HPD and the link when the monitor goes: check lanes on every HPD event |
| Training: D0 + 4 ms; wait from DPCD 0x00E; TPS4>3>2; drive level 0 = firmware's per-lane registers |
| Rate change only in DP-only lane map 0x51D9; fixed PLL sequence; wait PHY_STATUS ≤100 ms. 5 % link margin; write TU 64 first |

### 6.5 Mali-G720 (CSF) on Sky1 (`drivers/gpu/mali`)

| Fact |
|---|
| Any GPU read before full power-up = SError needing a power cycle. In RCSU only 0x218 and 0x304 may be read |
| Order: clocks `gpu_clk_core`,`gpu_clk_stacks` → `_ON` (always, whatever `_STA`) → pulse **only** `gpu_reset` 20 µs (pulsing the RCSU reset undoes `_ON`) → RCSU 0x218 bit 0 → first read |
| Harvest mask: cores = ~((RCSU304 & 0x0FFFFFF0) >> 4) & 0x00550555, applied before any use |
| Not coherent: GPU memory uncached; barrier before GPU-visible writes, `dsb` before doorbells |
| MCU off (≤100 ms) before soft reset. Before L2: ACE-Lite coherency, PBHA override, ALLOC0-7; power L2 slice 0 only |
| 10 ms shader idle power-off kills the MCU about once per 20 runs: use 30 min; reset on MCU_STATUS 3; cause unknown |
| A doorbell rung as global IDLE rises drops the request: ack events first; re-ring every 0.5 ms only while DB_ACK==DB_REQ; 100 ms = reset |
| No CSG/CS input writes while START/RESUME unacked; ack CS IRQ before reading its words; TILER_OOM stays unacked until replied |
| Submit: ring → barrier → EXTRACT → INSERT → doorbell. AS edit: LOCK (≥32 KiB, aligned) → edit → barrier → flush → UNLOCK |
| MMU_IRQ[31:16] is command-done, not fault; 4K/2M only; atomics need cacheable mappings; enable MCU_STATUS_CHANGED or MCU death is silent |
| MCU keeps running through a warm reset: halt, disable, soft reset before reboot or power cut (an SError if already unpowered) |

### 6.6 VPU (Mali-V) and NPU (Zhouyi X2)

| Fact |
|---|
| VPU: pulse only vpu_reset; set RCSU 0x21C bit 0 before reading ID; core mask from STRAP_PIN2; memory repair never reports PASS yet cores run |
| VPU attach: alloc check, alloc, TERMINATE, wait, CTRL, MMU_CTRL, flush, attributes, IRQ=0, doorbell, barrier, schedule |
| VPU: never skip an unreadable message (re-read); return notice may precede its descriptor; flush session TLB before replying to alloc/resize and before freeing pages; verifying checksums on "sum0010" firmware hung |
| VPU: silent firmware about 1-2 % of runs; re-kick with backoff. Suspected cause: `dmb` where `dsb` is needed before doorbell |
| Encoder: HEVC tile word 1\|1<<16 (spec wrong); EOS = empty bitstream buffer |
| NPU: require power "on"; soft reset = write 1, 50 µs, read 2; destroy pool zeroes addresses first; ack fault then done; poll every 2 ms too; the unit writes into task TCBs, so rewrite the chain before every run; 32-bit offsets from 0x80000000, < 2 GiB, contiguous; DMA window 0x80000000+2 GiB |

### 6.7 Small blocks

| Block | Fact |
|---|---|
| sky1-reset | active-low, irregular map; RMW one bit |
| SCMI | wait free → header → status=0 → barrier → doorbell +0x80 → ≤100 ms; map to page end (CPPC fast channels); read barrier and token check (the original omits them, unverified need) |
| cdns-i2c | TIME_OUT=0xFF; HOLD across write-then-read; re-arm long reads before the counter hits 0; NACK with 0 moved = noDevice; SCL = f/(22(A+1)(B+1)); reject addresses > 0x7F |
| cdns-spi | keep depth−1 in flight; set mode/clock with no chip select, flush, then select |
| cdns-gpio | program all three trigger registers; value → OE → bypass → direction; mask a level line when it fires; GPI0-3 share a reset (never pulse on restart); clock name is empty in tables |
| RTS5453 | ack then read then ack HPD; two chips share a level-low line; may answer `80 5f` for ever, so bound retries |
| RX8900 | VLF set = no time; hold RESET across the 7-register write; clear RESET at start |

### 6.8 SpacemiT K1 (keep only as notes)

DMA not coherent; DMA 31-bit on PCIe, storage/USB below 2 GiB; touching a block held in reset stalls the hart; TWSI8 gate register reads 0 (shadow it; never touch its gate alone: it is the PMIC's bus); AIB unlock (0xBABA, 0xEB10) opens exactly one access, so the same process must do it; PLL1 status reads 0 while running; never retune PLLs (D162); SBI SRST hangs (use the SoC watchdog); U-Boot leaves 60 s watchdogs running; PLIC ignores completion of a disabled source; combo PHY calibrates only after releasing PCIe0 hold-phy; PERST 100 ms; thermal °C = raw − 278. (`drivers/clock/k1-syscon`, `bus/k1-pcie`, `phy`, `pinctrl`, `gpio`, `i2c/k1-i2c`, `thermal`)

## 7. Open questions for the owner

1. NVMe writes on a disk shared with another OS: keep the partition whitelist, from where is it configured? Decided (37, 38): keep it; the ESP comes from BootInfo, the volume from the node files (§3.10).
2. Persistent device ordinals: where stored, or pure bus-path names? Decided
   for now: not stored; devmgr numbers each class in bus-path order at boot
   (M9 may make them persistent).

Settled: supply leases (decision 21); masters with no IOMMU in front (27); GPU
fault scope ([graphics §4.2](graphics.md): a group fault loses the group, an MMU
fault every group of the address space); a driver change may merge without a
board run (14), which is owed and recorded before a release (15). IOMMU scope is
decision 11; devicetree, K1 and EHCI follow decision 1.
