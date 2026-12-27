# Findings: drivers

Paths are relative to the original unless they start `docs/design`. "D/" = `drivers/`. Confidence: **verified** = both sides read (by the author or a delegated reader; most class-driver entries are the latter and were not re-read), **suspected** = rests on one side, hardware behaviour or inference. Nothing was built or run.

## A. Driver model

### F-drivers-01: design mistake: no DMA confinement
- What: devmgr drives no IOMMU; a PCI stream is physical addresses, a platform stream at best a window; `own-mmu` and `dma-bits 64` reach all of memory. D74 required a real IOMMU for every host and D146 had display scanout through the SMMU; both were lost with Athanor. `D/devmgr/Main.swift:300`, `D/devmgr/lib/Streams.swift`, man/8/devmgr BUGS; D/devmgr/devmgr.manifest.in still says it gets "the IOMMUs". See F-kernel-02.
- Consequence: every DMA driver (and every NPU client) is trusted with all memory.
- Fix: stream is an address space from day one; SMMUv3 backend early; identity mode listed as trusted.
- Owner: yes. Verified.
- Owner (decision 11, 2026-12-27): SMMUv3 is required in v1; drivers are confined, not listed as trusted. Masters with no SMMU in front are accepted as named `unconfined` exceptions (decision 27).

### F-drivers-02: design mistake: nothing orders power-down against a running consumer
- What: D169/D170 supply leases were built, then dropped: Athanor has no such operation (man/2/ath-lease; `D/devmgr/Power.swift` passes `NoSupplies()`). `power <sky1-audss> off` cuts the audio domain under a running hda, whose next access is fatal (board backlog, buses item 4).
- Consequence: an SError panics the machine.
- Fix: supplies bound to windows/lines/streams; devmgr refuses to cut a supply with a live claim.
- Owner: yes (kernel object or devmgr-only). Verified.

### F-drivers-03: design mistake: stopping the device is opt-in and silence means "stopped"
- What: a driver with no stop step "answers that it is stopped all the same, and is believed" (man/8/devmgr BUGS; `D/host/HostShutdown.swift`). nvme registers none (`NvmeDisk.shutDown` is called only by a test, `D/block/nvme/lib/Controller.swift:546`); no block, net, virtio-snd or input driver does; peripherals none.
- Consequence: NVMe unsafe shutdown; live DMA only for a platform device with no reset.
- Fix: `quiesce` is a mandatory framework method whose default is `running`.
- Owner: no. Verified.
- Verification (second reading, 2026-12-27): partly. Opt-in stopping confirmed (no NVMe shutdown notification). Live DMA on PCI is **refuted**: devmgr turns bus mastering off and resets where it can. The remaining hole is a platform device with no reset that answers "stopped"; none was shown. Severity lower.

### F-drivers-04: design mistake: device quietness is inferred from text and exit codes
- What: kept DMA memory is released when the next host is "ready" and its `status` text lacks the substring `FAILED` (`D/devmgr/lib/Streams.swift` `failed`, `D/devmgr/Main.swift:228-237,363`); exit 0 means "no memory in use" (man/6/driver). A crashed or restarted driver is never told to stop.
- Consequence: a status line or a sloppy driver frees memory a device still writes; a device that never gets a healthy successor keeps memory for ever.
- Fix: typed `quiet`/`health` calls; devmgr resets or unmaps itself wherever it can.
- Owner: no. Verified.

### F-drivers-05: bug: panic, watchdog and devmgr death stop no device
- What: man/8/devmgr BUGS; D196's kernel replay list (the fix that made panic warm boot work on the board) exists under Athanor only as an unused `lib/quiesce` (see F-kernel-16).
- Consequence: the next kernel is reset ~20 ms after entry, or its memory is overwritten (GPU MCU survives reset).
- Fix: panic quiesce list in the kernel from the first version of warm boot.
- Owner: no. Verified.

### F-drivers-06: dead or unfinished: no device removal or arrival model
- What: PCI and ACPI are enumerated once; only USB handles unplug; k1-pcie brings a port up once; SD insert/remove is only logged (`D/block/sdhci`); virtio-gpu driver end kills clients' mappings (man/3/virtio-gpu BUGS).
- Consequence: each class invents removal or has none.
- Fix: `removed()` in the framework, subtree removal by bus, `gone` to clients; test per class.
- Owner: no. Verified.

### F-drivers-07: bug: consumers start after their provider failed
- What: `D/devmgr/Main.swift:504` logs "failed: bound without it" and starts the consumer; `D/devmgr/lib/Schedule.swift`. Provider cycles are broken by picking a first (`D/devmgr/lib/Links.swift`).
- Consequence: driver touches registers of an unpowered or unclocked block.
- Fix: consumer waits in `waiting(provider)`; a cycle is a reported error.
- Owner: no. Verified.

### F-drivers-08: design mistake: the root-lease holder does everything and its fault resets the machine
- What: devmgr holds the root lease and also runs the AML interpreter over physical memory, CPU performance and thermal text, power transitions, firmware file trees, framebuffer export (`D/devmgr/Main.swift`); at its fault the machine resets (man/8/devmgr). About 750 lines of one `main`.
- Consequence: an AML or parsing bug is a machine reset.
- Fix: keep the root holder to grants and lifecycle; move table interpretation and text reporting behind it into a restartable part where the lease model allows.
- Owner: yes. Verified (split feasibility suspected).

### F-drivers-09: design mistake: device publication is timed
- What: devmgr serves its tree after all hosts answer or after 10 s; a slower driver has no `dev/` name and "a service that has already looked for it may have given up" (man/8/devmgr BUGS; `Main.swift:286,579`). Name numbering waits for earlier hosts of the family.
- Consequence: boot races.
- Fix: serve at once; `events` stream and waiting directory reads.
- Owner: no. Verified.

### F-drivers-10: design mistake: names by enumeration order
- What: `sdN0`, `ether0`, `display0` numbered by bus order; NVMe device names swap between boots on the board (R:697-698).
- Consequence: configuration points at the wrong device.
- Fix: identity (GUID, MAC, bus path) for anything persistent.
- Owner: yes (persistent ordinals or paths only). Verified.

### F-drivers-11: design mistake: board facts and machine configuration live in driver records
- What: `D/audio/hda/driver.manifest:19` carries a Sky1 `dma-window` in the record that also matches any HDA; mali's `coherence`, `power-clocks`, `power-resets`; sky1-audss's `power-write`; nvme's `write-partition` GUIDs (one machine's disk) compiled into the boot image (man/6/driver).
- Consequence: a second board needs a second driver record or wrong values.
- Fix: platform record keyed (board, device) with sources; partition grants at run time.
- Owner: no. Verified.

### F-drivers-12: two mechanisms: three power bring-up paths, no reference counts
- What: drivers walking DT links; devmgr `power-up graph` (`D/devmgr/lib/PowerOrder.swift`); drivers calling `/dev/scmi` and `/dev/acpi` themselves (cdns-i2c, cdns-gpio). `off` is sent unconditionally; regulator-fixed ignores always-on; sky1-audss forgets who wanted a gate after restart.
- Consequence: one device's off kills another; restart glitches.
- Fix: counted claims from one provider framework.
- Owner: no. Verified.

### F-drivers-13: design mistake: a provider link grants the whole provider
- What: a consumer mounts the provider's tree and writes text `ctl` lines naming any id, pin, address or chip select; consumers parse global `status` text (man/3/linlon BUGS; `D/host/Providers.swift`, `D/devmgr/Main.swift:405-415`). D167 protects pages, not what is behind them.
- Consequence: any consumer can reset or unclock any device.
- Fix: per-link typed capability.
- Owner: no. Verified.

### F-drivers-14: language workaround: positional and overloaded grant encoding
- What: BAR index plus `--bar=INDEX:ROLE` argv ("a missing I/O range would shift the indices", `D/devmgr/host/Grants.swift`); notice handles under PCI-config type numbers 0x8000/0x8001 (`D/host/Notice.swift`); window VMO named `m<base>:<size>` (D170 as built).
- Consequence: fragile, unchecked.
- Fix: one typed, named grant table.
- Owner: no. Verified.

### F-drivers-15: doc drift / unfinished: devicetree support is not there
- What: D/README and D154 say devmgr reads the tree; the current `D/devmgr/Main.swift` reads none (man/8/devmgr BUGS agrees); `treeGrants`, `bus/dt` and twelve K1 drivers are unlinked (docs/unported.md); also `drivers/README` still describes IOMMU-era devmgr.
- Consequence: a third bus source and provider dialect carried unbuilt.
- Fix: one device record that a DT source could fill; no DT or K1 code in the first rewrite.
- Owner: yes. Verified.

### F-drivers-16: design mistake: all DMA memory is one contiguous run from a small shared pool
- What: `PinnedMemory` demands consecutive device addresses (`D/host/DMA.swift:67-71`); the pool is at most 128 MiB, shared, fragments, and is not reserved per reach (man/2/ath-mem, man/3/pci BUGS, man/3/vpu, zhouyi).
- Consequence: late `noMemory`; windows like HDA's 2 MiB may be taken.
- Fix: scatter/gather default; per-device reservation at bind for contiguous needs.
- Owner: no. Verified.

### F-drivers-17: contradiction: DMA coherence
- What: `_CCA` is taken as truth unless a driver record overrides, though wrong on the board; man/3/pci BUGS says a non-coherent device can be given no memory while `D/host/DMA.swift` gives uncached memory; Mali parses firmware cache modes and ignores them (`D/gpu/mali/Device.swift:265`, `Main.swift:124`).
- Consequence: silent corruption or dead code contracts.
- Fix: one coherence property per stream with a recorded source.
- Owner: no. Verified.

### F-drivers-18: design mistake: interrupt resources too small
- What: one MSI vector per PCI function; a wired line cannot be shared between two programs, the second gets none (man/3/pci BUGS; `D/devmgr/pci/BusManager.swift` `give`); `_PRT` routing only on the first root bus (`D/devmgr/Main.swift` `route`); no interrupt remapping (man/2/ath-lease).
- Consequence: devices silently without interrupts; no multiqueue.
- Fix: N vectors; kernel demux of shared lines; route every root bridge.
- Owner: no. Verified.

### F-drivers-19: two mechanisms: interrupt loss and link polling handled per driver
- What: 50 ms "lossy" poll in the shared thread (`D/host/Device.swift` `InterruptThread`), own link watchers in virtio-net, k1-emac (MDIO poll stalls RX), rge (`D/net`). Polls cost 17,000 wakeups/min until partly removed (roadmap).
- Consequence: idle power and latency.
- Fix: deadline timer only while work is outstanding; link policy in the net class.
- Owner: no. Verified.

### F-drivers-20: unfinished: PCI resource hygiene
- What: memory decode enabled by devmgr, bus master by each driver as `0x6` or `0x4` by hand; a driver can move its own BARs; sub-page BARs expose neighbours (man/3/pci BUGS; `D/virtio/lib/PCI.swift:95`).
- Fix: config space mediated (owned fields only writable via the framework); one `enable()`.
- Owner: no. Verified.

## B. Lifetimes, failure, completion

### F-drivers-21: bug: video and accel sessions outlive their client
- What: sessions, rings, firmware slots and budget leak until the host exits; `closeAll` has no caller (`D/video/lib/VideoDevice.swift:112,216`, `D/accel/lib/AccelDevice.swift:59,153`). Display and GPU tie lifetime to the channel.
- Consequence: four dead clients exhaust the VPU.
- Fix: session = channel. Owner: no. Verified.

### F-drivers-22: bug: failure reported as completion
- What: GPU signals raised on fault, reset, loss, refused post, and on close before groups stop (`D/gpu/mali/Service.swift:461,847,1165,1267`); VPU/NPU return buffers though the engine did not stop (`D/video/lib/VideoSession.swift:356-365,726`, `D/accel/lib/Session.swift:622`); virtio-gpu raises fences on error responses (`D/display/virtio-gpu/Context3D.swift:87-97`).
- Consequence: consumers read garbage; devices write memory already reused.
- Fix: one fence with an error state; never release on an unconfirmed stop.
- Owner: no. Verified.

### F-drivers-23: design mistake: no common device-failure recovery
- What: only NVMe resets its controller. xHCI/EHCI controller errors are never re-initialised; rge system errors and a stuck TX ring unnoticed; virtio-blk, virtio-snd, k1-emac count or log.
- Consequence: a wedged device stays wedged until someone restarts the driver.
- Fix: `resetting` state in the class framework with a retry cap.
- Owner: no. Verified.

### F-drivers-24: design mistake: long waits on the only dispatcher or under the device lock
- What: linlon mode set and latches, virtio-gpu 1 s requests, video start/flush 2 s, NPU job/close 5 s, GPU reset under the server lock, I2C and reset sleeps, USB storage on the bus thread (`D/display/linlon/Main.swift:268`, `D/gpu/mali/ServiceIPC.swift:105`, freeze.md).
- Consequence: one stalled request stalls every client, including `abort`.
- Fix: one asynchronous device-owner loop. Owner: no. Verified.

### F-drivers-25: bug: block deadlines that reset nothing
- What: virtio-blk and the USB stick's `reset` only log (`D/block/virtio-blk/lib/Disk.swift:139`, `D/usb/xhci/Main.swift:213`) while `D/block/lib/File.swift:279` assumes the deadline ends the request. virtio-blk submit failure never completes the request (`Disk.swift:180`, unreachable if slot math holds).
- Consequence: a client hangs for ever.
- Fix: `reset()` contract requires completion; one completion path. Owner: no. Verified.

### F-drivers-26: two mechanisms: request queueing copied per block driver
- What: splitting, slots, waiting list and request refcount in nvme, virtio-blk and sdhci separately.
- Consequence: F-drivers-25 bugs diverge. Fix: library helper. Owner: no. Verified.

### F-drivers-27: bug: virtio kick without barrier
- What: virtio-blk and virtio-snd write the notify register with a plain volatile store after the avail index (`D/block/virtio-blk/lib/Disk.swift:183`, `D/audio/virtio-snd/lib/Engine.swift:266`); others use a helper that fences.
- Consequence: lost kick on arm64/rv64. Fix: `kick()` owns the barrier. Owner: no. Code verified, effect suspected.

### F-drivers-28: contradiction: virtio `ACCESS_PLATFORM` policy
- What: blk, net, snd refuse a device without it (after DRIVER_OK and posting buffers); input and console accept (`D/virtio`, D/README).
- Fix: decide in `negotiate`, before DRIVER_OK. Owner: no. Verified.

### F-drivers-29: bug: multicast and promiscuous never reach the NIC
- What: ether ctl accepts `promiscuous` and `addmulti` but the NIC interface has no filter hook; k1 zeroes the hash, rge takes all multicast and no foreign unicast (`D/net/lib/Ether.swift:17,243-252`; man/3/ether promises promiscuous).
- Consequence: IPv6 ND and mDNS dropped on K1; promiscuous is a lie. Fix: `setFilter`. Owner: no. Verified.

### F-drivers-30: design mistake: net class gaps
- What: transmit failure returns success, no completion or backpressure (`Ether.swift:279`); fallback MAC is a constant in virtio-net, random in k1; `connect` with the current type fails `exists` (suspected).
- Fix: class owns backpressure and MAC policy. Owner: no. Verified.

### F-drivers-31: design mistake: USB is synchronous on one thread
- What: stick I/O, probe and recovery run on the bus thread (5 s, 20 s for flush; D189 assumed ms); no control OUT data; one disk per controller, a refused second stick is never retried (`D/usb/bus/Bus.swift:217`, `D/usb/xhci/Main.swift:238-254`).
- Consequence: a bad stick freezes keyboard and hubs.
- Fix: asynchronous transfers; a unit per device. Owner: no. Verified.

### F-drivers-32: bug: stuck keys
- What: virtio-input loses held-key state if it dies or a kbin write fails (`D/input/virtio-input/Main.swift:49`).
- Fix: the input service releases a source's keys when its channel closes. Owner: no. Verified.

### F-drivers-33: contradiction: audio "lateness is silence"
- What: HDA ignores `hand` and free-runs the buffer; silence is written only when a period is handed, and never for a leased stream (`D/audio/hda/lib/Engine.swift:232`, `D/audio/lib/Stream.swift:153`), against D180. Periods counted `(now-last) mod n` lose whole laps (`Engine.swift:278`).
- Consequence: stale audio replays; position drifts.
- Fix: driver zeroes consumed periods; position from the DMA position. Owner: no. Verified.

### F-drivers-34: bug: audio error handling and validation
- What: virtio-snd ignores per-transfer status, takes any completion as the control answer, reuses a timed-out request's buffer (`Engine.swift:175,263,286`); `stream.failure` unused; ctl accepts periods HDA later refuses (`Unit.swift:40` vs `Engine.swift:199`); `finished()` stops the device under the stream lock; board pin verbs chosen by "platform device + ALC269" (`D/audio/hda/Main.swift:86`).
- Fix: stream `failed` state; validate from capabilities; async stop; board-keyed verbs. Owner: no. Verified.

### F-drivers-35: doc drift: audio design
- What: docs/audio.md still specifies the device timeline D181 removed and a DMA pool from `RSVL` that the hda record says takes no DMA.
- Fix: design from D181 and code (done in docs/design/drivers.md). Owner: no. Verified.

### F-drivers-36: two mechanisms: removable media
- What: `SdUnit` supports media change (`D/block/lib/Sd.swift:136`) but sdhci does not use it and skips an empty slot; no medium is `invalid` for I/O and `io` for flush.
- Fix: one path, `noMedium`. Owner: no. Verified.

### F-drivers-37: design mistake: display calls mean different things per backend
- What: `show`/`flush`/`show(0)`/empty damage differ between virtio-gpu and linlon; `attach` is always `unavailable` yet in the IDL and D146 §3.
- Fix: `present` and `blank` only. Owner: no. Verified.

### F-drivers-38: bug: the screen can stay dark
- What: monitor lost during a mode set is not restored at return; a failed retrain is tried once; a link lost before dptx listens is never trained (board backlog, display 1-3); a restarted dptx is never told to start again (`D/display/linlon/Main.swift` follower, suspected); link claim is made by sending an invalid zero `start` (`:134-139`).
- Fix: link keeps desired state and re-applies it; explicit claim. Owner: no. Verified except the restart case.

### F-drivers-39: design mistake: unbounded pinned memory and claim on failure
- What: a failed set/present still claims the output; image cap is per connection; GPU has no per-client quotas (one client takes all 256 contexts, roadmap; man/3/mali BUGS).
- Fix: budgets per client and device; claim on success. Owner: no. Verified.

### F-drivers-40: contradiction: GPU fault scope and halted state
- What: docs say a fault ends its group; code marks the context lost (`D/gpu/lib/CSF.swift:14`, `D/gpu/mali/Service.swift:1375`). After `ctl halt`, `reset()` returns true without rebooting: submits accepted, fences never signal (`D/gpu/mali/Backend.swift:567`). No reset cap or guilty attribution (`lib/Scheduler.swift:983`); MCU page fault only logged.
- Fix: context-lost, `halted = lost`, capped resets. Owner: yes (scope). Verified.

### F-drivers-41: bug: GPU completion objects writable by the client
- What: kernel sync objects mapped RW into the user VM (`D/gpu/mali/Backend.swift:502`).
- Consequence: forged completions. Fix: validate against issued sequence or map read-only. Owner: no. Mapping verified, exploit suspected.

### F-drivers-42: design mistake: Sky1 quirks inside the generic GPU driver
- What: harvest register, power-up, coherence hardcoded (`lib/Control.swift`, `Device.swift`).
- Fix: platform record plus generic CSF core. Owner: no. Verified.

### F-drivers-43: two mechanisms: video and accel session libraries
- What: `D/video/lib` and `D/accel/lib` duplicate session, ring, pool and accounting (~300+ lines, admitted in D208, already diverged); two VPU boot paths; `serve` boilerplate in 19 mains.
- Fix: one port kit. Owner: no. Verified.

### F-drivers-44: bug: class contracts not honoured
- What: video refuses a slot with an event and no completion; capability lists advertise unsupported codecs; budgets released while memory is stuck or never written; NPU serves though its bring-up job failed; encoder `tooSmall` code differs from the engine's (`D/video/lib/VideoSession.swift:543`, `Catalog.swift:47`, `D/accel/zhouyi/Main.swift:119`, `Model.swift:98`).
- Fix: every submit completes once; truthful caps and accounting. Owner: no. Verified.

## C. Specific bugs and hardware

### F-drivers-45: bug: K1 thermal sensor disabled after restart
- What: `v | (1<<5) - 1` parses as `(v|32)-1` (`D/thermal/k1-tsensor/lib`, ~:45); the test passes by coincidence.
- Fix: test register values from a non-reset start. Owner: no. Verified.
- Verification (second reading, 2026-12-27): arithmetic confirmed; occurrence unproven. One sensor is disabled per re-enable, only if the register survives a host restart.

### F-drivers-46: bug: ACPI properties never reach drivers
- What: devmgr serves no `/dev/acpi/properties` though cdns-i2c, spi, gpio and rts5453 read it (`D/devmgr/ACPIFiles.swift`); buses run at defaults; cdns-gpio wants a clock name the tables leave empty, so its clock is never enabled (board backlog, buses 1-2).
- Fix: typed properties in the device record; optional names. Owner: no. Verified.

### F-drivers-47: bug: provider restarts strand or corrupt consumers
- What: rx8900 and rts5453 never reopen their bus; rts5453 goes deaf when GPIO events end; k1-syscon's TWSI8 shadow restarts at 0 so a lone deassert gates the PMIC's bus; sky1-audss forgets wanted gates.
- Fix: framework reattaches claims; providers rebuild from the claim table and hardware. Owner: no. Verified.

### F-drivers-48: two mechanisms: two GPIO command dialects and two I2C behaviours
- What: regulator-fixed sends a 4-word command cdns-gpio rejects; cdns-i2c silently truncates a 10-bit address that k1-i2c refuses; no pin claims or unwatch; AIB unlock and the access it opens happen in different processes.
- Fix: one typed interface per kind; the syscon performs protected accesses. Owner: no. Verified.

### F-drivers-49: dead: SCMI SMC agent path
- What: unused `firmware` agent code in scmi while devmgr powers the GPU domain over SMC; man/3/scmi and support.tsv disagree with it; response token unchecked and no read barrier (need suspected).
- Fix: one transport interface, implement what is used. Owner: no. Verified (dead code).

### F-drivers-50: bug: VPU firmware goes silent in ~1-2 % of runs
- What: man/3/vpu BUGS, known issue 14; doorbell and schedule writes follow `dmb`, not `dsb` (`D/video/vpu/Device.swift:27,85`).
- Fix: `kick()` with completing barrier; stress test. Owner: no. Suspected cause.

### F-drivers-51: design mistake: tests do not compile what ships
- What: `D/host/{Device,DMA,Notice}.swift` are built by no host test; tests build the parallel `D/host/croi` (freeze.md:70). Nothing merged since 2026-12-26 has run on the board; no boot checks an IOMMU, panic quiesce or a killed DMA driver on the current kernel (unported.md).
- Fix: one driver-support library with a model backend behind capabilities; fault-injection boot. Owner: no. Verified.

### F-drivers-52: two mechanisms: two USB host stacks
- What: EHCI (K1 only) has no bulk, wake or storage; the bus library stubs them.
- Fix: xHCI only. Owner: yes. Verified.

### F-drivers-53: doc drift (fix by regenerating pages from the design)
- man/6/firmware and man/3/intro say Athanor has no devmgr / only PCI drivers; man/3/sky1-audss says the RCSU words are not written (they are); sky1-reset and rx8900 pages say not run on the board (they have); man/8/reboot says platform devices are not stopped, devmgr(8) says they are; support.tsv says rge without microcode; board notes disagree on whether firmware leaves the display SMMU on, and the NIC revision; linlon/dptx manifests say flip-only and watch-only; D173 says TILER_OOM is never acknowledged; man/3/mali says the compositor has no priority.
- Consequence: a reimplementer trusts a wrong page. Owner: no. Verified (by the delegated reader).

## Owner decisions (summary)
IOMMU in v1 (01); supply leases in the kernel (02); split devmgr (08); device naming (10); DT/K1 and EHCI in or out (15, 52); GPU fault scope (40); NPU/VPU trust policy without SMMU (01); where NVMe partition write grants come from (11); whether driver changes need a board run.

## Not covered
- Not read by anyone: most driver tests; ACPI interpreter internals (`D/bus/acpi/lib/{Interpreter,Loader,Namespace}`), `D/bus/pci`, `D/bus/dt` internals; `D/devmgr/host/{Machine,Hosted,IOMMUs,PanicList,Quarantine,Supplies}` beyond names and partial reads; video stream writers (h264/hevc/vp9), NPU graph compiler, Venus and CSF register layouts, EDID parser, GPT parser.
- Board notebook: gl.md, cts.md and most of vk.md by heading/grep only; other boards' notebooks skimmed.
- chinese-wall hardware specs (off limits). No GPL source.
- Class-driver and board facts came from delegated readers and were not re-verified against hardware or, mostly, against the code a second time.
