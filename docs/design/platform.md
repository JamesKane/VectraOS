# Platform: boot, install and update, build, test

Sources are paths in the original (`/Users/jkane/Projects/OS/VectraOS`). `[changed: F-platform-NN]` marks a departure; see `docs/extraction/findings/platform.md`. "Proposed" is this document's design, not something the original did. Nothing was built or run for this extraction.

## 1. Purpose and scope

In: the UEFI loader, the boot stage in each slot and what it hands the kernel; the ESP layout, A/B slots, trial boots, update and install; boot-time records (panic); device firmware packages; shared boot-time libraries; the build, the `vx` tool, testing, the budget table, ports.

Out: the ring and page tables; the kernel after entry; drivers; file systems (only what FAT32 use on the ESP requires); services.

Deferred (keep the door open, write no code): devicetree boot, the K1 and EHCI [changed: F-platform-15], an on-device installer [changed: F-platform-08], a second userland tier and C/C++ programs [changed: F-platform-27], Secure Boot and image signing, network boot, swarm features. There is no C or C++ only because Vulkan is delayed; this is revisited when Vulkan returns. Updating a running machine over a remote session is in ([remote loop](../architecture/remote-loop.md)).

**Machines.** ACPI only. The first release candidate (RC1) is the Orange Pi 6 Plus (CIX Sky1, arm64) with every base component and no GPU, NPU or VPU driver; the desktop renders on the CPU and the display engine is in ([scope](../architecture/scope.md)). Milestones are defined around RC1, and RC1 is judged on the board; QEMU is the test tool. amd64 (baseline Ivy Bridge) in QEMU is required from the start, built and tested continuously, to keep architecture-neutral code and the per-arch boundary honest; no amd64 feature or hardware is an RC1 criterion. arm64 is `armv8.2-a+fp16+dotprod+rcpc`. rv64 keeps its `Machine` slot (RVA22, AIA, ACPI) and joins CI after the others pass.

**No versioning before a feature freeze.** Until a release candidate's feature freeze, no format or protocol version is enforced (the version fields in the manifest, slot record and BootInfo are format markers, not compatibility promises) and there are no compatibility checks, interface baselines or ceilings held only to keep a shape still. Everything is built together. Decoders still check bounds and types, and the build stamp and the interface hashes ([system §11.4](system.md)) stay: they stop mismatched builds from corrupting memory.

## 2. Concepts and invariants

| Term | Meaning |
|---|---|
| ESP | FAT32 partition with the loader, both slots, the node files and the trusted store |
| slot | a whole system: `boot.efi`, `kernel`, `bootfs`, `cmdline`, `manifest` |
| loader | the small fixed UEFI program on the ESP: picks a slot, verifies it, starts its boot stage (§4.1) |
| boot stage | `boot.efi`, carried in each slot: builds BootInfo, loads the kernel, leaves firmware |
| record | which slot starts, trial state, last good |
| BootInfo | the one typed record the boot stage gives the kernel |
| trial | a new slot that has `tries` starts to be committed |
| supervisor | the launcher, in its role of watching the boot set and the remote set ([system §7.3](system.md)) |
| remote set | what must run to hold a remote session (§7.1) |

Invariants:

1. There is always one complete, verified, committed slot on the ESP once installed. Update writes only the other one.
2. A trial start is counted (record written and flushed) before the trial is read. If it cannot be counted, it is not started.
3. A slot is valid only if its `manifest` verifies. The manifest is written last.
4. The record is changed only after what it points at is complete.
5. Loader and boot stage allocate nothing they cannot list to the kernel; after `ExitBootServices` nothing calls firmware boot or variable services. The OS calls no UEFI runtime service except reset.
6. Every firmware-supplied table is untrusted input: bounds-checked, length-capped, loops bounded.
7. The boot stage claims the kernel's region before any other allocation of its own; the loader keeps its buffers out of the way (§4.1).
8. One definition of BootInfo; boot stage and kernel compile the same module, from the same slot [changed: F-platform-11].

Limits (proposed unless noted):

| Limit | Value | Was |
|---|---|---|
| cores | 256, excess reported; one constant in the boot module | 16, silent [changed: F-platform-14] |
| command line | 3839 bytes; one constant in the boot module, used by boot stage, kernel and warm boot | 3839 (code) |
| kernel layout | 8 MiB, 2 MiB aligned, within one GiB (code) | same |
| PCI ECAM allocations | 64 (code) | same |
| IORT root-complex mappings | 128 (code) | same |
| slot payload (kernel+bootfs) | ≤ 96 MiB (build budget) [changed: F-platform-09] | none (145 MB bootfs seen) |
| trial tries | 1-9, default 3 (code) | same |

## 3. Interfaces

### 3.1 ESP layout

```
\EFI\vectra\BOOT<ARCH>.EFI     loader (BOOTAA64 / BOOTX64 / BOOTRISCV64)
\vectra\node\                  node key, trusted keys, network settings, volume partition GUID and type (unencrypted, decision 25)
\vectra\store\                 grants, lock flag, install records (launcher only, decision 13)
\EFI\BOOT\BOOT<ARCH>.EFI       same, only on an ESP the installer or vx created
\vectra\a\{boot.efi,kernel.elf,bootfs.img,cmdline,manifest}
\vectra\b\{boot.efi,kernel.elf,bootfs.img,cmdline,manifest}
```

The slot record is not on the ESP: it has a partition of its own on the same disk (§3.2).

`vectra`, port numbers and magic numbers are listed in [names](../architecture/names.md). Original: slot A at `\croi\`, slot B at `\croi\b\`, one `\croi\slot` (`boot/Loader/Slots.swift`). Symmetric directories and two records are [changed: F-platform-04, -29].

Every file here that the OS writes is made with the disk at its largest size and overwritten in place (decided 2026-12-31): the OS never writes a FAT or a directory, but for one block in `update-loader`. A file's length comes from inside it, so the loader reads the manifest by its own size field and each slot file by the manifest's size ([M05-3](../milestones/lld/M05-3-esp-update-trial.md) §3.6). Node and store files are two copies with a sequence number and CRC.

`manifest` (proposed, [changed: F-platform-05]): magic, version field, arch, build number, commit id, then for each file its size and SHA-256, then CRC-32 of the manifest. A file not matching makes the slot invalid. Bytes, little-endian, fixed here because the loader is rarely replaced (`lib/slot`):

| Offset | Manifest |
|---|---|
| 0 | magic `VXMF`, version u16 = 1, arch u16 (1 arm64, 2 amd64) |
| 8 | size u32 of the whole manifest, file count u32 (≤ 16) |
| 16 | build number u64, commit id as 40 bytes of text |
| 64 | per file 64 bytes: name (24, NUL-padded), size u64, SHA-256 |
| end | CRC-32 (IEEE) of everything before it |

### 3.2 Slot record

The two copies are the first block of a GPT partition of type `00CFD01E-5B09-4E7E-B234-E29CF89B1319` (at least 1 MiB) and the block 512 KiB into it, on the disk the ESP is on. They are read and written by block, not through a filesystem, so writing one touches nothing else: a record kept as a FAT file had the firmware rewrite the `\vectra` and root directories, which every boot needs ([decision](boot-layout-options.md)). A disk without the partition has no record (§4.2).

Little-endian, fixed size, one sector write. 32 bytes at the start of a zeroed 512-byte sector: magic `VXSL`, version u16 = 1, size u16 = 32, `seq` u64, then one byte each of `active`, `good`, `state` (0 committed, 1 trial, 2 failed), `tries`, `spare`, `mode` (0 confirmed, 1 auto, 2 manual), `other` u16 (0xFFFF none), u32 zero, CRC-32 (IEEE) of the 28 bytes before it. Fields kept from `lib/bootslot/BootSlot/BootSlot.swift`: magic `VXSL`, version, `active`, `good`, `state` (`committed` | `trial` | `failed`), `tries`, `spare` (the non-good slot holds the previous system, whole), CRC-32. Added: `seq: u64`, `mode` (`confirmed` | `auto` | `manual`, §4.2), `other` (a UEFI `Boot####` number to start once, or none, §4.1). Removed: `booted` (BootInfo carries it) [changed: F-platform-07].

Read: decode both copies; take the valid one with the higher `seq`. Write: to the other copy with `seq+1`, then flush. [changed: F-platform-04]

The decision functions are pure (bytes in, decision and record out), one module used by the loader and `update`, and tested on the host with every start sequence (the original does this; keep it).

Operations and refusals:

| Operation | Effect | Refused when |
|---|---|---|
| `inactive` | the slot an update writes = not the running one | running slot is an uncommitted trial (`trialRunning`) |
| `writing` | `spare = false` before touching the other slot | |
| `stage(tries, mode)` | `active` = written slot, `state = trial` | tries outside 1-9 (`badTries`) |
| `commit` | `good = active`, `committed`, `spare = true` | no record; not a trial; running slot is not `active` (`notRunning`) |
| `rollback` | staged trial: cancel. Running trial: `failed`, good next. Else: switch to the spare (reversible) | no spare (`noSpare`) |
| `other(N)` | the next start goes once to UEFI entry `Boot####` N | no such entry, where the OS can tell; else the loader reports it |

### 3.3 BootInfo (replaces `kernel/kernel/include/handoff.h`)

The only definition of the record the boot stage gives the kernel ([kernel §3.12](kernel.md) says where it goes). A C struct of fixed-width fields: magic, version field, byte size, arch, build stamp. Offsets checked with `static_assert` and `offsetof`. Arrays are (physical address, count) pairs in boot-claimed memory.

| Group | Fields |
|---|---|
| memory | sorted, non-overlapping ranges `{base, size, kind}`; kinds: free, reserved, acpiReclaim, acpiNvs, firmwareRuntime, mmio, persistent, unusable, kernel, bootfs. Boot-services, loader and boot-stage memory are reported free. Adjacent same kind merged |
| images | bootfs address and size; command line (NUL-terminated, trailing blanks dropped); the node files from `\vectra\node\`, packed, address and size. They include the GUID and type of the volume partition (decisions 37, 38) |
| firmware | ACPI RSDP; ECAM allocations (MCFG); framebuffer {base, size, width, height, stride, format RGBX/BGRX} |
| IOMMU | the IORT table; SMMU unit bases; firmware reserved memory ranges (RMR). SMMUv3 is required ([kernel §3.7](kernel.md)); ranges of memory the last kernel kept for a unit, never allocated (M04-2 §4.8) |
| console | {kind: ns16550Pio, ns16550Mmio, pl011, none; base; stride; access width} from DBG2 then SPCR on every arch [changed: F-platform-13] |
| time | counter frequency; firmware UTC seconds and the counter at that read |
| entropy | 0 or 32 bytes from `EFI_RNG_PROTOCOL`; kernel wipes after use |
| boot | slot, `trial: Bool`, boot partition GUID, loader build id, warm-boot count |
| board | the platform-record facts the kernel needs before user space, compiled into the boot stage and keyed on the board: contiguous pool size, IOMMU units left enabled by firmware that may be taken over ([drivers](drivers.md) owns the rest of the record) |
| arm64 | PSCI conduit (hvc/smc), MPIDRs (boot core first, masked `0xff00ffffff`), GICD, GICR, ITS, IORT requester-id→DeviceID mappings, SBSA watchdog {control, refresh, WOR} |
| amd64 | APIC ids (boot first), LAPIC base, PM1a port and S5 value |
| rv64 (when it joins) | hart ids and interrupt-file index, APLIC base, IMSIC base and stride, identity/source counts, Sstc and Svpbmt on every hart |

Devices beyond what the kernel needs before user space are found by the bus manager from the RSDP, not at boot [changed: F-platform-12]. The structure that crosses the jump holds only integers. The kernel passes userboot a read-only page with the user-visible facts: slot, trial, boot partition GUID, warm-boot count, console.

Boot stage and kernel travel together in a slot, so a change to this record needs no new loader and keeps fallback (decision 32). A kernel given a record whose size or stamp it does not expect stops, and the trial falls back. The kernel also passes userboot the node files as a read-only Memory.

Entry ABI: kernel is an ELF static PIE (`R_*_RELATIVE` only) loaded at the chosen base; entered identity-mapped, interrupts masked. arm64: MMU, caches and WXN off at firmware's EL. amd64: firmware's identity tables stay on. rv64: translation off.

### 3.4 Panic record

One sectioned record written by the kernel on panic and read by the next boot [changed: F-platform-16]. Its layout and place are defined only in [kernel §4.5](kernel.md). It survives only if reset keeps RAM and placement repeats; on the Orange Pi RAM reads zero after a reset, so the serial console is the panic channel there ([remote loop §6](../architecture/remote-loop.md)).

### 3.5 Update

The `esp` service does it: the protocol, the order of writes and what a cut leaves are in [M05-3](../milestones/lld/M05-3-esp-update-trial.md).

`update [--tries N] [--mode confirmed|auto|manual] boot=F kernel=F bootfs=F cmdline=F` | `--commit` | `--rollback` | `--status` | `--other N`; the loader is replaced only by the separate `update-loader F`, and `update` refuses it [changed: F-platform-03, -06]. The ESP is served by one service, found by the GUID in BootInfo, mounted only for holders of that right; the launcher alone is given `\vectra\store\`. That service and the NVMe driver are in bootfs, so updating needs no volume.

Errors: no room for a slot (install prevented this; fail, write nothing), source short or empty, read-back mismatch, trial running, no ESP.

Over a remote session ([services §3.3](services.md)): `vx update NODE` builds, pushes the files into memory on the node with length and SHA-256 checked, runs `update` there, reboots, reconnects and commits (`mode=auto`: waits for the node's own commit; `mode=manual`: leaves the trial to `vx commit`). `--stage` stops after `update`.

### 3.6 Install

`vx disk` on the host writes a GPT image or removable disk: the ESP (sized for two slots + loader + 16 MiB) and the encrypted system volume. The ESP also holds, outside that volume, the small trusted store (grants, the lock flag, install records; writable only by the launcher) and the node files, the node key among them (§3.1). The image also holds the record partition (§3.2), which any installer creates. Booting it is the installation; only first install and recovery need a host OS. [changed: F-platform-08]

Kept rules for a later on-device installer (`system/install/lib/Plan.swift`, D185, D192): works only in free space; never moves, resizes or reads another system's partition; writes the backup GPT first and keeps foreign entries byte for byte; plan is a pure function of (partition table, answers), host-tested; zeroes first and last MiB of a new volume partition; asks before writing unless `--yes`; refuses an ESP without room for two slots. A UEFI boot entry can only be made by the loader or a host OS (the OS has no variable services, D187): reuse an existing entry for the same path, never reorder others.

### 3.7 Device firmware packages (D164; keep)

`firmware/packages/NAME.pkg`: `package`, `arch`, `licence`, `source`, `url?`, `file PATH SHA256 SIZE [from PATH]`. Blobs are never committed; `vx firmware fetch` fills a cache and verifies hashes; a package whose licence the owner has not accepted fails. Images include cached files; the device manager gives a driver only the files its record names. A missing file means the driver reports `no firmware`, not a build failure. Keep sample data (the NPU model in `npu-samples.pkg`) out of this mechanism. Current content: Mali-G720 CSF firmware (Arm licence), Mali-V codec images (CIX, no stated licence, accepted by owner 2026-11-20; used once a video driver exists). The GPU and video packages are not part of RC1. One compiled-in blob: RTL8126_2 microcode (BSD-2-Clause, FreeBSD `if_rge_microcode.h`); without it a gigabit link took 16 s.

### 3.8 Shared boot-time libraries

| Original | Keep as | Users |
|---|---|---|
| `lib/bootslot` | slot module (§3.2) | loader, update |
| `lib/bootentry` | UEFI load option and device path builder, no allocation | loader (later installer) |
| `lib/kernelplace` | placement rule | boot stage |
| `lib/elf` | one ELF64 parser: PT_LOAD sorted, no W+X, relative relocations only | boot stage, program loader |
| `lib/acpi` | one ACPI table module [changed: F-platform-12] | boot stage, kernel, bus driver |
| `lib/handoff` + `handoff.h` | BootInfo module | boot stage, kernel, warm boot |
| `lib/crashlog` | panic record | kernel, reader |
| `lib/fmt`, `lib/rt` | keep the job, rewrite: part of our C runtime, `memcpy/memmove/memset/memcmp` included | |
| `lib/fdt`, `lib/dtacpi` | defer [changed: F-platform-15] | |
| `lib/quiesce` | the kernel's panic and warm-boot quiesce list, `quiesce_register` ([kernel §3.7](kernel.md)) | devmgr, kernel |
| `lib/check` | exhaustive interleaving model checker: keep the idea (§4.6) | tests |

## 4. Behaviour

### 4.1 Boot sequence: loader, then boot stage

(From `boot/Loader/AthanorProfile.swift`, split by decision 32 before the first board deploy.)

**The loader** is small, rarely replaced, and knows only the record (§3.2), the manifest (§3.1) and the handover below. It parses no ACPI and no ELF and knows nothing of BootInfo.

1. Disable the UEFI boot watchdog (5 min default).
2. Open the boot volume; find the record partition in the disk's GPT (the backup only if the primary is damaged, and only a table that lists the partition the loader was started from); read the record. If `other` is set: write the record with it cleared, set `BootNext` to that entry, reset. If the record cannot be written, ignore the request.
3. Choose the slot and count the try (§4.2).
4. Read every file the manifest lists into memory and check size and SHA-256; read `\vectra\node\`. Buffers come from the high end of the largest free range, so they are not where the placement rule looks first. A slot that fails is handled as in §4.2.
5. Set the UEFI watchdog (60 s, proposed), load `boot.efi` from the buffer (`LoadImage`) and start it, passing the handover as its load options. If it returns, the loader starts the other slot (a trial is marked `failed` and the good one is started); if it hangs, the watchdog resets and the try is already counted. Whether the Sky1 firmware honours this watchdog is unverified.

**Handover** (loader to boot stage): magic, byte size, arch, slot, trial flag, boot partition GUID, loader build id, and a table of `{name, address, size}` for the verified slot files and the node files. A slot can add a file without a new loader, though not by `update`: its file must be made with the disk ([M05-3](../milestones/lld/M05-3-esp-update-trial.md)). The bytes verified are the bytes used: the boot stage reads no files.

**The boot stage** is an ordinary UEFI application, built with the kernel it boots:

1. Check the CPU baseline; refuse, naming the missing feature.
2. Claim the kernel region. Rule: lowest free place ≥ 4 GiB and < 128 GiB (user addresses start there); else highest below, within: arm64 1-4 GiB (GiB 0 mapped as devices), amd64 16 MiB-2 GiB (AP start low; GiB 2-3 uncached), rv64 2 MiB-4 GiB. 2 MiB aligned, not crossing a GiB.
3. Load kernel segments, relocate; place bootfs, cmdline and node files.
4. Build BootInfo from the handover, ACPI, GOP, RNG, RTC.
5. `GetMemoryMap`, `ExitBootServices`; on `EFI_INVALID_PARAMETER` retry once.
6. Write ranges (a frame buffer in RAM is reserved); clean data cache for image, BootInfo, bootfs; jump. The jump's own code is cleaned to the point of coherency, turns the MMU and caches off, and then, if GTDT names a watchdog, arms it (§4.5).

Before `ExitBootServices`, any failure returns to the loader (or, from the loader, to firmware) with a message: the boot stage's own panics included, which free the kernel region and end the stage. After it there is only the raw UART.

Replacing the loader (`update-loader`) is needed only to change the record, the manifest or the handover, or to fix the loader itself.

### 4.2 Slot state machine

| State at start | The loader does |
|---|---|
| no valid record | boot the valid slot with the higher build number, not a trial |
| committed / failed | boot `active`; if its manifest fails or its boot stage returns, boot the other if valid, mark `failed` |
| trial, tries > 0, slot valid | `tries -= 1`, write, boot `active` as trial |
| trial, tries > 0, record unwritable | boot `good` |
| trial, tries = 0 or slot invalid | `active = good`, `failed`, `spare = false`, boot `good` |

The fallback is taken even where the record does not call the other slot good (`spare = false`: a rejected trial, or a slot being written that still verifies), because it is better than not starting; the loader says so. It is recorded, so one failure demotes a committed slot until `update` or a rollback. A kernel that fails after `ExitBootServices` does not return: a committed slot is tried again at every reset.

A trial is committed only by proof that it can be reached [changed: F-platform-01]. Its mode is in the slot record:

| Mode | Used for | Commits when | Deadline |
|---|---|---|---|
| confirmed (default for a pushed update, decision 26) | the remote loop | the host reconnects to the trial system and sends `commit` | 120 s (proposed) |
| auto | a machine with no one pushing | the supervisor sees every service of the boot set started and the remote set listening with an address | 120 s (proposed) |
| manual | a person judging by hand | `commit` | none |

While a boot is unconfirmed (a trial not yet committed, or a warm boot):

- A panic resets the machine [changed: F-platform-02].
- The watchdog is refreshed only while the supervisor's heartbeat arrives (§4.5).
- The supervisor reboots a trial that is not committed by its deadline.

A warm boot is never committed: it is gone at the next reset. To keep what it proved, push the same files with `update`. A hang before the kernel's timer works is recovered only by a hardware watchdog; amd64 and rv64 have none here, and `update --status` says so. A service failing after commit is not detected (accepted).

### 4.3 Power cut during update

| Cut during | Result |
|---|---|
| writing inactive slot | record unchanged; `spare=false`; running system boots |
| writing record | older copy still valid; nothing else is written |
| loader replacement (`update-loader` only) | the one unprotected window; fallback path copy where present |

Data on the system volume is not part of rollback.

### 4.4 Warm boot (D101)

The running OS replaces its kernel and bootfs without firmware, keeping the panic region and incrementing the warm-boot count. It is the fast path of the remote loop and writes nothing to disk. No boot stage runs: the running system builds BootInfo with the module its own slot was built with. The new kernel carries its BootInfo stamp in an ELF note; if it differs, warm boot is refused before anything is stopped, and the change goes by `update`, whose slot brings its own boot stage.

Order: check the images and ask every driver to quiesce first; stop the remote set last. A refusal restarts what was stopped, or resets; it never leaves a running system without a session [changed: F-platform-30]. The kernel then replays the quiesce list, sets the IOMMU units to abort and jumps ([kernel §4.5](kernel.md)); the new kernel takes the units over.

### 4.5 Watchdog

SBSA from GTDT; where GTDT names none, none is used. The offset register is 32 bits, so a stage is 15 s or what fits: at the Sky1's 1 GHz counter, 4.29 s, and reset comes after two, about 8.6 s after the last restart. The boot stage arms it (the offset, then WCS.EN) after `ExitBootServices`, in the jump into the kernel (§4.1); the kernel arms it again before every warm-boot jump. The kernel restarts it by writing the offset: at the points its own boot passes, and from then on from one CPU, at most once a second, only while every other CPU is making progress. While a boot is unconfirmed it also needs the supervisor's heartbeat: until the first, it is refreshed while the kernel's uptime is under 21 s, so that a boot that sends none is reset by about 30 s; after it, only while a heartbeat younger than 5 s arrives, so reset follows the last by at most about 14 s. The supervisor sends the heartbeat only while every member of the remote set answers its own [changed: F-platform-32]: every 2 s it calls each member and sends one if all are running and answered within the last 5 s (values proposed; `lib/super`). Once armed it stays armed: a kernel that halts, as a confirmed boot's panic does, is reset too.

### 4.6 Testing strategy

Until RC1 stabilisation only a broken build (amd64 or arm64) blocks a merge. Tests, checks and budgets are written to be quick and runnable on demand, and report. From stabilisation the gates of decision 42 apply: both architectures build, host unit and QEMU boot tests, the remote-loop fault list and the versioning checks; budgets, size and lint only report, and a board run is owed per release, never per merge.

| Layer | What | Rule |
|---|---|---|
| host unit | every pure module (plans, parsers, state machines) built for the host | default for new logic; `vx test` |
| kernel host tests | kernel core against a fake machine interface (as `kernel/kernel/tests`) | keep |
| model check | exhaustive interleavings of the real code through a checked-memory type (ring, DMA lifetimes, leases, kernel object lifetimes); mutations prove the checker can fail | keep |
| parser fuzz | ELF, ACPI, records, FAT: mutated input, no trap, bounded | proposed |
| boot tests | QEMU (arm64 and amd64), UEFI loader, the shipped kernel and image; tests chosen by command line | one harness [changed: F-platform-20, -21] |
| update/install | multi-boot on one disk image: commit, rollback, failed trial, cut record (port `check-slots.sh`'s five boots) | keep the scenario |
| remote loop | the fault list of [remote loop §8](../architecture/remote-loop.md) | QEMU, unattended; `vx` runs it before pushing a remote-set change, skippable |
| board | `vx board test` through a remote session; watchdog reset, warm boot with real devices, panic record survival | a person is present for every hardware run (decision 24), so board steps are batched ([remote loop §3.1](../architecture/remote-loop.md)); results recorded per commit [changed: F-platform-28]; host-OS boots are recorded with their reason |
| mutation | a named edit removes a safeguard; the suite must fail (`vx mutate`, D165) | keep for safety checks only |

Verdict protocol: each check prints one structured line (name, pass/fail/skip with reason); the run ends with an explicit end marker; a panic, a missing end marker or silence past the limit fails. No assertion on elapsed time under emulation; flakes are quarantined with a reason [changed: F-platform-24]. A skip is listed, and an expected-to-run check that skips fails the run.

Affected-test selection comes from the package graph [changed: F-platform-25]. Full run before closing a milestone (D88, keep).

Every negative control the original has (a boot that must fail, `athanor-boot-control`) is a cheap way to show the harness can fail; keep one per harness feature.

## 5. Budgets

This is the only budget table: other pages name rows and give no limits. One row per budget: name, unit, limit, target, tolerance, noise floor, platform, image, measuring test. A row with no test or no figure is reported [changed: F-platform-22]. Judge as `tools/bench/lib/Judge.swift`: worse than the median of the last 5 recorded runs by more than both tolerance and floor, or past the limit; record only from a clean tree; accepting a regression is explicit. History: TSV `date, commit, name, value` per machine. Performance is judged on hardware only, on release builds [changed: F-platform-23]. No row blocks a merge, before RC1 stabilisation or after it (decision 42).

Limits are targets until first recorded; most were never met or are unmeasured on the current kernel.

| Row | Limit |
|---|---|
| `boot.loader`, `boot.console`, `boot.userboot`, `boot.desktop` | report (Sky1 history 0.22 s); kernel→console 100 ms; entry→userboot 100 ms; boot→desktop and panel 3 s |
| `remote.warmboot_to_session`, `remote.reset_to_session`, `remote.push` | 5 s on the board; report; report MB/s |
| `remote.host_os_boots` | 0 per ordinary change, counted in the run record |
| `kernel.null_call`, `kernel.ipc_rtt`, `kernel.cross_core_wake` | 100 ns, 1 µs, 2 µs (predecessor arm64 limits 155 ns, 2.45 µs) |
| `kernel.irq_to_driver`, `kernel.rt_wake_p99` | 5 µs, 100 µs |
| `kernel.masked_max` | 5 ms of instructions under QEMU `-icount`, with the tables filled (`vx boot --slots`, "bounded work") |
| `ring.rtt_spinning`, `ring.throughput` | 300 ns and 0 doorbells; 100 M slots/s |
| `lock.uncontended_calls`, `ns.clone_calls` | 0 |
| `sys.spawn_to_main`, `app.first_frame` | 200 µs static (dynamic: report); 50 ms |
| `sys.copy_64m`, `gate.tread_4k` | 256 ms (target 64 ms); 50 µs |
| `sys.open_read_close` | set at first measurement |
| `dl.bind_toolkit`, `dl.private_per_process` | 3 ms; report |
| `idle.wakeups` | 0 over 60 s, excluding network traffic (kernel: 500 ms window) |
| `drivers.irq_wakeups` | count per 60 s on an idle desktop, report |
| `desktop.rss`, `services.rss` | 256 MiB 45 s after start (106 MB measured); 32 MiB, page cache excluded |
| `fs.read_4k`, `fs.refault_4k`, `fs.live_update` | 5 µs, 100 µs, 1 ms |
| `fs.commit_64_p99`, `fs.readers_4_x100`, `fs.list_100k` | 20 ms, 1.51×, 100 ms |
| `fs.seq_read_64m`, `fs.fsync_p99` | unset |
| `crypto.aes_xts_4k` | 10 µs |
| `net.stream_calls`, `net.copies`, `gate.throughput` | 0 calls per chunk with a ring; 1 copy each way; line rate (proposed) |
| `audio.late`, `crash.record_time`, `time.read_unblocked` | 0 in 60 s; 1 s; a time read never waits for the RTC |
| `term.key_present`, `term.key_glass` | <1 ms; ≤2 frames |
| `compose.cpu_1080p` (12 image windows) | <4 ms |
| `wm.mode_switch` (20 windows), `theme.switch`, `layout.replace` | ≤2 frames; ≤2 frames; 0 missed frames |
| `app.sdk_calls`, `theme.findings` | ≤12 for a minimal app; 0 |
| `compose.gpu_1080p`, `compose.gpu_4k` (after RC1) | 2 ms; 1.5 ms (report only on the Orange Pi: the clear alone is 1.30 ms) |
| `gpu.mali.beside_copy_*` (after RC1) | 3000 µs image, 3500 µs copy + pass |
| `gpu.mali.empty_job`, `gpu.mali.gpu_boot`, `gpu.mali.frame_*`, `gpu.mali.shader_compile`, `gpu.mali.compose_4k`, `gpu.mali.compose_under_load`, `gpu.mali.draw_record` (after RC1; [graphics §7](graphics.md)) | report |
| `game.frame_error`, `editor.steady` (later) | p99 ≤1 ms; 0 drops, 0 allocations in layout and paint |
| `size.slot_payload`, `size.kernel` | 96 MiB; 800 KiB arm64/amd64 (222-312 KB measured) |
| `test.arch_run` | ≤5 min on a quiet dev machine |

Not carried: retain/release symbol checks, self-test-symbol check beyond one "release has no tests" check, per-library line ceilings, a ceiling on the number of kernel calls (nothing is held still before a freeze).

## 6. Hardware facts worth keeping

| Fact | Source |
|---|---|
| Sky1 names its console in DBG2, not SPCR; read DBG2 first | `boot/Loader/Acpi.swift` |
| Sky1 SBSA watchdog: the refresh frame does not work; refresh by rewriting WOR | `kernel/kernel/src/Platform.swift`, D69 |
| SBSA WOR is 32 bits at revision 0, 48 from revision 1 (W_IIDR at control+0xFCC, bits 16-19); reset comes at the second timeout | `AthanorProfile.swift` |
| arm64 handover: mask DAIF; clear SCTLR M, C, I, WXN at the current EL; TLBI; DSB; `ic iallu`; jump with x0 = 0; clean everything read with caches off to PoC first | `boot/arch/arm64/enter_flat.S`, loader |
| Panic record writes must be cache-cleaned or a board reset drops them; QEMU does not show this | `PanicRecord.swift` |
| Sky1 reset reruns firmware and RAM reads zero | `man/7/panic` |
| Sky1 lists 2 GiB of its RAM at 512 GiB, past the direct map's 256 GiB: the boot stage marks it unusable | board, 2027-01-01 |
| The generic counter may keep running across reset, so firmware time is right only after power-on | `docs/performance.md` |
| amd64 TSC rate without CPUID: minimum of ten 2 ms firmware stalls (SMM only lengthens) | `AthanorProfile.swift` |
| ACPI power-off on PCs: PM1a port from FADT, SLP_TYPa from DSDT `_S5_`, SLP_EN bit 13 | `Acpi.swift` |
| FADT ARM flags bit 1: PSCI uses HVC, else SMC | `AthanorProfile.swift` |
| UEFI calls are Microsoft x64 ABI on amd64 (`__attribute__((ms_abi))` or a Windows target; no shim) | `boot/include/efi.h` |
| SpacemiT K1: access to a clock-gated block stalls the CPU; its U-Boot gives devicetree only and keeps MACs in an I2C EEPROM | `BoardEeprom.swift`, D154 |
| Firmware may lack a removable-path or variable guarantee: the other OS stays the board's default boot entry until the base image holds a session, then VectraOS becomes it (decision 23) | D187, D192 |
| Kernel function alignment changes hot-path timing by several percent on A720 (32-byte vs 64 measured); re-measure with the new compiler | `kernel/tools/build-kernel.sh` |
| QEMU: virtio devices need `iommu_platform=on,disable-legacy=on`, and arm64 `iommu=smmuv3` to run behind the SMMU; edk2 arm64 waits 5 s without `-boot menu=on,splash-time=0`; a reset with `-no-reboot` ends QEMU, so a panic must not count as clean exit; rv64 flash images must be 32 MiB | `kernel/tools/check-boot-uefi.sh`, `tools/qemu.sh` |
| macOS `ar` writes empty archives from ELF objects; use the LLVM one | `tools/toolchain/README.md` |

## 7. Build and tools

### 7.1 Shape

One driver, `vx`, written in C; it calls the compiler and linker and does images, disks, QEMU, board and judging itself. Modules and their dependencies are declared once, in a description `vx` reads (targets, features, panic behaviour) [changed: F-platform-18, -19]. Release = same build with the `debug` feature off; no second set of sources. A clean checkout needs the pinned Clang and lld, QEMU and edk2 firmware; nothing else.

Services and programs are dynamic ([system §11](system.md)). The loader, boot stage, kernel, userboot, bootfs and the remote set are static (the last three stand alone beside the system image, system §11.1).

**The remote set** is one named list: kernel, userboot, supervisor, devmgr, the NIC drivers (every one: an image with no such card runs none), `net`, `factotum`, `gate` with its session service, the log and `/proc`, in bootfs. The build fails for a pushable image that lacks it [changed: F-platform-31]; the list is `lib/remoteset`, which `vx` also asks before it sends a boot image. It depends on nothing outside itself: no volume, passphrase, compositor, GPU, shell, settings or swarm. A check over the package graph shows this. The update path (NVMe driver, ESP service) is in bootfs too, though a session holds without it.

| `vx` command | Keep | Note |
|---|---|---|
| `build`, `test [--changed]`, `boot`, `ci` | yes | |
| `disk`, `fat`, `fsck`, image formats (bootfs, ELF→PE if the toolchain cannot emit PE) | yes | |
| `update`, `install` (app onto a node), `push`, `session`, `remote boot/test` | yes | one link protocol ([services §3.3](services.md)); a push is a consistent set from one build |
| `bench`, `loc`, `mutate`, `man --check`, `hardware`, `firmware`, `trace` | yes, when their subject exists | |
| `elf2efi`, `library-note`, `abi-stamp` | only if needed | `abi-stamp` idea (a program refuses a kernel from a different build) is worth keeping: it is the build stamp, not versioning |
| `icount` | defer | |
| `rc-oracle`, `acpi` corpus, `dtc`, `shaders`, `npu`, `theme`, `mathgen` | owned by their areas; not part of the core tool | |

**`vx`'s language** (decision 46): C23, so the wire and handshake code exists once.

### 7.2 Keep / drop

| Keep | Drop |
|---|---|
| one front door | CMake, Ninja presets, SwiftPM, swiftly |
| pure planners with host tests | `build-user.sh`, `build-kernel*.sh`, hand-written module tables |
| model checker and mutation proof | 48 `check-*.sh`, `qemu.sh`, per-test image variants |
| negative controls | console-grep verdicts beyond panic detection |
| budgets with history | budgets without checks, debug-build benching |
| firmware packages with hashes and licences | tier 1, `tools/toolchain` patches, the second binding path in `Ld` |
| hardware support list with evidence per row (D66) | `risk.tsv` as hand map, `IMPORTS.tsv` |
| manual checked in CI (owned elsewhere) | `CheckNoArc`, `CheckNoPlaceholder`, `CheckNoEndlessDestroy`, `rv64-swiftc.sh`, `bridge.c` [changed: F-platform-26] |
| no third-party code on the device (D4) | ports of GPL/LGPL benchmarks as release gates |

### 7.3 Language and toolchain

**C23** (decision 46), with assembly and compiler attributes where the standard has no way to say it. [M00-1](../milestones/lld/M00-1-targets-and-output.md)
has the exact flags and image forms; in short:

| Item | Choice |
|---|---|
| compiler and linker | Clang and `ld.lld`, pinned version; `-std=c23`, `-ffreestanding` for kernel and boot; `lld-link` PE32+ output for the loader and boot stage |
| arm64 kernel and loader | `-mgeneral-regs-only` |
| warnings | `-Wall -Wextra -Werror` for our own code |
| stack | `-fstack-clash-protection`, `-Wframe-larger-than` |
| hardening | `-ftrivial-auto-var-init=zero`; UBSan bounds and overflow traps in the kernel; `<stdckdint.h>` for sizes from untrusted input |
| host tests | the same module built for the host with AddressSanitizer and UndefinedBehaviorSanitizer |
| libraries | our own C runtime, strings, containers and formatting: no third-party code on the device (D4) |

C checks neither ownership nor bounds. Where these pages give an object one owner or a limited lifetime, the rule holds by API shape (opaque types, `[[nodiscard]]`, the cleanup attribute), a debug-build check and a test, not by the compiler.

### 7.4 Ports and toolchain

The original's ports (glmark2 GPL-3.0, vkmark LGPL-2.1, Vulkan CTS) are C++ and need a patched toolchain; sources are fetched, only patches in tree. There are none while Vulkan is delayed. When Vulkan returns, C++ is revisited. Performance comparisons with other OSes (`tools/peer-bench`, D127) need only a portable C row file built for the peers.

## 8. Open questions for the owner

1. Slot payload limit 96 MiB, and programs on the volume rather than in bootfs?
2. Is a trial commit deadline of 120 s acceptable, and does a warm boot need one of its own?
3. Language of `vx`. Decided (46): C23.
