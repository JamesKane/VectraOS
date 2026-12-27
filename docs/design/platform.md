# Platform: boot, install and update, build, test

Sources are paths in the original (`/Users/jkane/Projects/OS/VectraOS`). `[changed: F-platform-NN]` marks a departure; see `docs/extraction/findings/platform.md`. "Proposed" is this document's design, not something the original did. Nothing was built or run for this extraction.

## 1. Purpose and scope

In: the UEFI loader and what it hands the kernel; the ESP layout, A/B slots, trial boots, update and install; boot-time records (panic); device firmware packages; shared boot-time libraries; the build, the `vx` tool, testing, benchmarks, size budgets, ports.

Out: the ring and page tables; the kernel after entry; drivers; file systems (only what FAT32 use on the ESP requires); services.

Out of the first system (keep the door open, write no code): devicetree boot [changed: F-platform-15], on-device installer [changed: F-platform-08], a second userland tier, C/C++ ports [changed: F-platform-27], Secure Boot and image signing, network boot.

Arches: amd64 (baseline Ivy Bridge), arm64 (`armv8.2-a+fp16+dotprod+rcpc`), rv64 (RVA22, AIA, ACPI; QEMU only). Only test hardware: Orange Pi 6 Plus (CIX Sky1, arm64).

## 2. Concepts and invariants

| Term | Meaning |
|---|---|
| ESP | FAT32 partition with the loader and both slots |
| slot | a whole system: `kernel`, `bootfs`, `cmdline`, `manifest` |
| record | which slot starts, trial state, last good |
| BootInfo | the one typed record the loader gives the kernel |
| trial | a new slot that has `tries` starts to be committed |

Invariants:

1. There is always one complete, verified, committed slot on the ESP once installed. Update writes only the other one.
2. A trial start is counted (record written and flushed) before the trial is read. If it cannot be counted, it is not started.
3. A slot is valid only if its `manifest` verifies. The manifest is written last.
4. The record is changed only after what it points at is complete.
5. The loader allocates nothing it cannot list to the kernel; after `ExitBootServices` nothing calls firmware boot or variable services. The OS calls no UEFI runtime service except reset.
6. Every firmware-supplied table is untrusted input: bounds-checked, length-capped, loops bounded.
7. The loader claims the kernel's region before any other allocation.
8. One producer of BootInfo definition; loader and kernel compile the same module [changed: F-platform-11].

Limits (proposed unless noted):

| Limit | Value | Was |
|---|---|---|
| cores | 256, excess reported | 16, silent [changed: F-platform-14] |
| command line | 3839 bytes (code) | same |
| kernel layout | 8 MiB, 2 MiB aligned, within one GiB (code) | same |
| PCI ECAM allocations | 64 (code) | same |
| IORT root-complex mappings | 128 (code) | same |
| slot payload (kernel+bootfs) | ≤ 96 MiB (build budget) [changed: F-platform-09] | none (145 MB bootfs seen) |
| trial tries | 1-9, default 3 (code) | same |

## 3. Interfaces

### 3.1 ESP layout

```
\EFI\vectra\BOOT<ARCH>.EFI     loader (BOOTAA64 / BOOTX64 / BOOTRISCV64)
\EFI\BOOT\BOOT<ARCH>.EFI       same, only on an ESP the installer or vx created
\vectra\a\{kernel.elf,bootfs.img,cmdline,manifest}
\vectra\b\{kernel.elf,bootfs.img,cmdline,manifest}
\vectra\record.0  \vectra\record.1
```

Original: slot A at `\croi\`, slot B at `\croi\b\`, one `\croi\slot` (`boot/Loader/Slots.swift`). Symmetric directories and two records are [changed: F-platform-04, -29].

`manifest` (proposed, [changed: F-platform-05]): magic, version, arch, build number, commit id, then for each file its size and SHA-256, then CRC-32 of the manifest. A file not matching makes the slot invalid.

### 3.2 Slot record

Little-endian, fixed size, one sector write. Fields kept from `lib/bootslot/BootSlot/BootSlot.swift`: magic `VXSL`, version, `active`, `good`, `state` (`committed` | `trial` | `failed`), `tries`, `spare` (the non-good slot holds the previous system, whole), CRC-32. Added: `seq: u64`. Removed: `booted` (BootInfo carries it) [changed: F-platform-07].

Read: decode both copies; take the valid one with the higher `seq`. Write: to the other copy with `seq+1`, then flush. [changed: F-platform-04]

The decision functions are pure (bytes in, decision and record out), one module used by the loader and `update`, and tested on the host with every start sequence (the original does this; keep it).

Operations and refusals:

| Operation | Effect | Refused when |
|---|---|---|
| `inactive` | the slot an update writes = not the running one | running slot is an uncommitted trial (`trialRunning`) |
| `writing` | `spare = false` before touching the other slot | |
| `stage(tries)` | `active` = written slot, `state = trial` | tries outside 1-9 (`badTries`) |
| `commit` | `good = active`, `committed`, `spare = true` | no record; not a trial; running slot is not `active` (`notRunning`) |
| `rollback` | staged trial: cancel. Running trial: `failed`, good next. Else: switch to the spare (reversible) | no spare (`noSpare`) |

### 3.3 BootInfo (replaces `kernel/kernel/include/handoff.h`)

`@repr(C)` record: magic, version, byte size, arch. Offsets asserted at `comptime`. Arrays are (physical address, count) pairs in loader-claimed memory.

| Group | Fields |
|---|---|
| memory | sorted, non-overlapping ranges `{base, size, kind}`; kinds: free, reserved, acpiReclaim, acpiNvs, firmwareRuntime, mmio, persistent, unusable, kernel, bootfs. Boot-services and loader memory are reported free. Adjacent same kind merged |
| images | bootfs address and size; command line (NUL-terminated, trailing blanks dropped) |
| firmware | ACPI RSDP; ECAM allocations; framebuffer {base, size, width, height, stride, format RGBX/BGRX} |
| console | {kind: ns16550Pio, ns16550Mmio, pl011, none; base; stride; access width} from DBG2 then SPCR on every arch [changed: F-platform-13] |
| time | counter frequency; firmware UTC seconds and the counter at that read |
| entropy | 0 or 32 bytes from `EFI_RNG_PROTOCOL`; kernel wipes after use |
| boot | slot, `trial: Bool`, boot partition GUID, loader build id, warm-boot count |
| arm64 | PSCI conduit (hvc/smc), MPIDRs (boot core first, masked `0xff00ffffff`), GICD, GICR, ITS, IORT requester-id→DeviceID mappings, SBSA watchdog {control, refresh, WOR} |
| amd64 | APIC ids (boot first), LAPIC base, PM1a port and S5 value |
| rv64 | hart ids and interrupt-file index, APLIC base, IMSIC base and stride, identity/source counts, Sstc and Svpbmt on every hart |

Devices beyond what the kernel needs before user space are found by the bus manager from the RSDP, not by the loader [changed: F-platform-12]. In Vestra the loader can hand out bounds-checked views; the structure that crosses the jump holds only integers.

Entry ABI: kernel is an ELF static PIE (`R_*_RELATIVE` only) loaded at the chosen base; entered identity-mapped, interrupts masked. arm64: MMU, caches and WXN off at firmware's EL. amd64: firmware's identity tables stay on. rv64: translation off.

### 3.4 Panic record

One sectioned record in a fixed place inside the kernel layout: magic, version, state (fresh/shown), sequence, cpu, time, image and link base, arch, CRC; sections: message, registers, backtrace, log tail (the `lib/crashlog` shape, D191) [changed: F-platform-16]. Magic written last; cleaned to the point of coherency (arm64 `dc cvac`+`dsb sy`, amd64 `clflush`+`mfence`). Next boot verifies, prints, clears. The writer allocates nothing and takes no lock. It survives only if reset keeps RAM and placement repeats.

### 3.5 Update

`update [--tries N] kernel=F bootfs=F cmdline=F` | `--commit` | `--rollback` | `--status`; separately `update-loader F` [changed: F-platform-03, -06]. The ESP is served by one service, found by the GUID in BootInfo, mounted only for holders of that right.

Errors: no room for a slot (install prevented this; fail, write nothing), source short or empty, read-back mismatch, trial running, no ESP.

`vx update NODE` builds, serves the files over the cpu link read-only, and runs `update` on the node (keep; `tools/vx/UpdateCommand.swift`).

### 3.6 Install

First system: `vx disk` on the host writes a GPT image or removable disk: ESP (sized for two slots + loader + 16 MiB), system volume. Booting it is the installation. [changed: F-platform-08]

Kept rules for a later on-device installer (`system/install/lib/Plan.swift`, D185, D192): works only in free space; never moves, resizes or reads another system's partition; writes the backup GPT first and keeps foreign entries byte for byte; plan is a pure function of (partition table, answers), host-tested; zeroes first and last MiB of a new volume partition; asks before writing unless `--yes`; refuses an ESP without room for two slots. A UEFI boot entry can only be made by the loader (the OS has no variable services, D187): reuse an existing entry for the same path, never reorder others.

### 3.7 Device firmware packages (D164; keep)

`firmware/packages/NAME.pkg`: `package`, `arch`, `licence`, `source`, `url?`, `file PATH SHA256 SIZE [from PATH]`. Blobs are never committed; `vx firmware fetch` fills a cache and verifies hashes; a package whose licence the owner has not accepted fails. Images include cached files; the device manager gives a driver only the files its record names. A missing file means the driver reports `no firmware`, not a build failure. Keep sample data (the NPU model in `npu-samples.pkg`) out of this mechanism. Current content: Mali-G720 CSF firmware (Arm licence), Mali-V codec images (CIX, no stated licence, accepted by owner 2026-11-20). One compiled-in blob: RTL8126_2 microcode (BSD-2-Clause, FreeBSD `if_rge_microcode.h`); without it a gigabit link took 16 s.

### 3.8 Shared boot-time libraries

| Original | Keep as | Users |
|---|---|---|
| `lib/bootslot` | slot module (§3.2) | loader, update |
| `lib/bootentry` | UEFI load option and device path builder, no allocation | loader (later installer) |
| `lib/kernelplace` | placement rule | loader |
| `lib/elf` | one ELF64 parser: PT_LOAD sorted, no W+X, relative relocations only | loader, program loader |
| `lib/acpi` | one ACPI table module [changed: F-platform-12] | loader, kernel, bus driver |
| `lib/handoff` + `handoff.h` | BootInfo module | loader, kernel |
| `lib/crashlog` | panic record | kernel, reader |
| `lib/fmt`, `lib/rt` | drop: Vestra library; toolchain supplies `memcpy/memmove/memset/memcmp` | |
| `lib/fdt`, `lib/dtacpi` | defer [changed: F-platform-15] | |
| `lib/quiesce` | drop [changed: F-platform-17] | |
| `lib/check` | exhaustive interleaving model checker: keep the idea (§4.6) | tests |

## 4. Behaviour

### 4.1 Loader sequence (`boot/Loader/AthanorProfile.swift`)

1. Disable the UEFI boot watchdog (5 min default).
2. Check CPU baseline; refuse, naming the missing feature.
3. Claim the kernel region. Rule: lowest free place ≥ 4 GiB and < 128 GiB (user addresses start there); else highest below, within: arm64 1-4 GiB (GiB 0 mapped as devices), amd64 16 MiB-2 GiB (AP start low; GiB 2-3 uncached), rv64 2 MiB-4 GiB. 2 MiB aligned, not crossing a GiB.
4. Open the boot volume; read record; choose slot (§4.2); verify manifest; load kernel segments, relocate; load bootfs, cmdline. Close the volume (it calls firmware).
5. Build BootInfo from ACPI, GOP, RNG, RTC.
6. `GetMemoryMap`, `ExitBootServices`; on `EFI_INVALID_PARAMETER` refresh and retry once.
7. Write ranges; clean data cache for image, BootInfo, bootfs; arm the watchdog if present; jump.

Before step 6, any failure returns to firmware with a message. After it there is only the raw UART.

### 4.2 Slot state machine

| State at start | Loader does |
|---|---|
| no valid record | boot the valid slot with the higher build number, not a trial |
| committed / failed | boot `active`; if its manifest fails, boot the other if valid, mark `failed` |
| trial, tries > 0, slot valid | `tries -= 1`, write, boot `active` as trial |
| trial, tries > 0, record unwritable | boot `good` |
| trial, tries = 0 or slot invalid | `active = good`, `failed`, `spare = false`, boot `good` |

While a trial runs:

- Commit: the supervisor commits when every service of the boot set has started and exporting ones answer, in every installed image [changed: F-platform-01]. Boot option `update.commit=manual` leaves it to `update --commit`.
- Panic resets the machine; an uncommitted trial is reset if not committed within a deadline (proposed 120 s, not applied in manual mode) [changed: F-platform-02].
- A hang before the kernel's timer works is recovered only by a hardware watchdog. amd64 and rv64 have none here; say so in `update --status`.
- A service failing after commit is not detected. Accepted.

### 4.3 Power cut during update

| Cut during | Result |
|---|---|
| writing inactive slot | record unchanged; `spare=false`; running system boots |
| writing record | older copy still valid |
| loader replacement | the one unprotected window; fallback path copy where present |

Data on the system volume is not part of rollback.

### 4.4 Warm boot (D101)

The running OS replaces its kernel and bootfs without firmware, keeping the panic region, incrementing the warm-boot count. Used by `vx remote boot` for fast board iteration. Keep as a development feature; it needs every DMA master stopped first and builds the same BootInfo (one builder module). Refuse if any device cannot be stopped.

### 4.5 Watchdog

SBSA from GTDT. Loader arms it just before the jump with ~15 s per stage (two stages to reset). The kernel refreshes from one CPU, only while every other CPU is making progress. Nothing refreshes before the first program starts: boot must fit inside the timeout.

### 4.6 Testing strategy

| Layer | What | Rule |
|---|---|---|
| host unit | every pure module (plans, parsers, state machines) built for the host | default for new logic; `vestra test` |
| kernel host tests | kernel core against a fake machine interface (as `kernel/kernel/tests`) | keep |
| model check | exhaustive interleavings of the real code through a checked-memory type (ring, DMA lifetimes, leases, kernel object lifetimes); mutations prove the checker can fail | keep |
| parser fuzz | ELF, ACPI, records, FAT: mutated input, no trap, bounded | proposed |
| boot tests | QEMU, UEFI loader, the shipped kernel and image; tests chosen by command line | one harness [changed: F-platform-20, -21] |
| update/install | multi-boot on one disk image: commit, rollback, failed trial, cut record (port `check-slots.sh`'s five boots) | keep the scenario |
| board | `vx board test`: boot, run native suite, judge serial console, return the board | results recorded per commit [changed: F-platform-28] |
| mutation | a named edit removes a safeguard; the suite must fail (`vx mutate`, D165) | keep for safety checks only |

Verdict protocol: each check prints one structured line (name, pass/fail/skip with reason); the run ends with an explicit end marker; a panic, a missing end marker or silence past the limit fails. No assertion on elapsed time under emulation; flakes are quarantined with a reason [changed: F-platform-24]. A skip is listed, and an expected-to-run check that skips fails.

Affected-test selection comes from the package graph [changed: F-platform-25]. Full run before closing a milestone (D88, keep).

Every negative control the original has (a boot that must fail, `athanor-boot-control`) is a cheap way to show the harness can fail; keep one per harness feature.

## 5. Budgets

One table file, one row per budget: name, unit, limit, target, tolerance, noise floor, platform, image, measuring test. CI fails on a row with no test, and on a run where a row's figure is missing [changed: F-platform-22]. Judge as `tools/bench/lib/Judge.swift`: fail if worse than the median of the last 5 recorded runs by more than both tolerance and floor, or past the limit; never loosen a limit in the change that would fail it; record only from a clean tree; accepting a regression is explicit. History: TSV `date, commit, name, value` per machine. Performance is judged on hardware only, on release builds [changed: F-platform-23].

Seed rows (limits from `docs/performance.md`; most were never met or are unmeasured on the current kernel, so treat as targets until recorded):

| Budget | Limit | Check |
|---|---|---|
| loader time / kernel→console / power-on→desktop | report / 100 ms / 3 s | board boot test (Sky1 history: loader 0.22 s, console 53 ms) |
| warm boot on board | 5 s | `vx remote boot` |
| null syscall; IPC round trip; cross-core wake | 155 ns; 2.45 µs; 3.3 µs (board figures +15%; targets 100 ns, 1 µs, 2 µs) | call benchmark |
| desktop idle memory | 256 MiB (106 MB measured 2026-12-26) | idle image |
| slot payload | 96 MiB | at image build |
| release kernel size | 800 KiB arm64/amd64, 768 KiB rv64 (222-312 KB measured) | at link |
| kernel call count | ceiling that only falls (38) | check over the ABI module |
| lines using an unsafe capability per driver | only falls; new driver 0 | `vestra audit --unsafe` |
| one test arch run | ≤ 5 min on a quiet dev machine | harness |

Not carried: retain/release symbol checks, self-test-symbol check beyond one "release has no tests" check, per-library line ceilings (owner question).

## 6. Hardware facts worth keeping

| Fact | Source |
|---|---|
| Sky1 names its console in DBG2, not SPCR; read DBG2 first | `boot/Loader/Acpi.swift` |
| Sky1 SBSA watchdog: the refresh frame does not work; refresh by rewriting WOR | `kernel/kernel/src/Platform.swift`, D69 |
| SBSA WOR is 32 bits at revision 0, 48 from revision 1 (W_IIDR at control+0xFCC, bits 16-19); reset comes at the second timeout | `AthanorProfile.swift` |
| arm64 handover: mask DAIF; clear SCTLR M, C, I, WXN at the current EL; TLBI; DSB; `ic iallu`; jump with x0 = 0; clean everything read with caches off to PoC first | `boot/arch/arm64/enter_flat.S`, loader |
| Panic record writes must be cache-cleaned or a board reset drops them; QEMU does not show this | `PanicRecord.swift` |
| Sky1 reset reruns firmware and RAM reads zero | `man/7/panic` |
| The generic counter may keep running across reset, so firmware time is right only after power-on | `docs/performance.md` |
| amd64 TSC rate without CPUID: minimum of ten 2 ms firmware stalls (SMM only lengthens) | `AthanorProfile.swift` |
| ACPI power-off on PCs: PM1a port from FADT, SLP_TYPa from DSDT `_S5_`, SLP_EN bit 13 | `Acpi.swift` |
| FADT ARM flags bit 1: PSCI uses HVC, else SMC | `AthanorProfile.swift` |
| UEFI calls are Microsoft x64 ABI on amd64 (`@extern("efiapi")` in Vestra; no C shim) | `boot/include/efi.h` |
| SpacemiT K1: access to a clock-gated block stalls the CPU; its U-Boot gives devicetree only and keeps MACs in an I2C EEPROM | `BoardEeprom.swift`, D154 |
| Firmware may lack a removable-path or variable guarantee: keep a committed default other OS where a board's runs return to it | D187, D192 |
| Kernel function alignment changes hot-path timing by several percent on A720 (32-byte vs 64 measured); re-measure with the new compiler | `kernel/tools/build-kernel.sh` |
| QEMU: virtio devices need `iommu_platform=on,disable-legacy=on`; edk2 arm64 waits 5 s without `-boot menu=on,splash-time=0`; a reset with `-no-reboot` ends QEMU, so a panic must not count as clean exit; rv64 flash images must be 32 MiB | `kernel/tools/check-boot-uefi.sh`, `tools/qemu.sh` |
| macOS `ar` writes empty archives from ELF objects; use the LLVM one | `tools/toolchain/README.md` |

## 7. Build and tools for Vestra

### 7.1 Shape

One driver, `vx`, written in Vestra or, until Vestra can host it, any one host language; it calls `vestra build` for code and does images, disks, QEMU, board and judging itself. Code is declared only in Vestra package manifests (targets, one image per package (system §11.1), `cfg` features, panic behaviour, `forbid` lists) [changed: F-platform-18, -19]. Release = same build with the `debug` feature off; no second set of sources. A clean checkout needs the Vestra toolchain, QEMU and edk2 firmware; nothing else.

| `vx` command | Keep | Note |
|---|---|---|
| `build`, `test [--changed]`, `boot`, `ci` | yes | |
| `disk`, `fat`, `fsck`, image formats (bootfs, ELF→PE if the toolchain cannot emit PE) | yes | |
| `update`, `install` (app onto a node), `cpu`, `remote boot/test` | yes | one link protocol |
| `bench`, `loc`, `mutate`, `man --check`, `hardware`, `firmware`, `trace` | yes, when their subject exists | |
| `elf2efi`, `library-note`, `abi-stamp` | only if needed | `abi-stamp` idea (program refuses a different kernel ABI) is worth keeping |
| `icount` | defer | |
| `rc-oracle`, `acpi` corpus, `dtc`, `shaders`, `npu`, `theme`, `mathgen`, `reload` | owned by their areas; not part of the core tool | |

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

### 7.3 What Vestra must provide before boot code can be written

Unverified against the compiler (it generates no code today, `Vestra2/README.md`). The spec has `cfg`/`@when`, `@extern("efiapi")`, `asm`, `@naked`, `@panic_handler`, linkage attributes, `@repr(C)`, `vestra test`/`audit`. To confirm: PE32+ output or a stable ELF the converter accepts; static PIE with relative relocations only; section/entry/base control (linker script or equivalent); `@nofp` for loader and kernel; rv64 soft-float; host-target builds of the same modules; structured test output.

Shared libraries and hot reload (owner, 2026-12-27; system §11) add their own list: [vestra-requirements.md](../architecture/vestra-requirements.md). The boot loader, kernel, userboot and bootfs stay static and do not wait for it.

### 7.4 Ports and toolchain

The original's ports (glmark2 GPL-3.0, vkmark LGPL-2.1, Vulkan CTS) need the patched C++ toolchain; sources are fetched, only patches in tree. With one tier there are none. If graphics conformance later matters, decide then between a C toolchain port and running the CTS by some other route. Performance comparisons with other OSes (`tools/peer-bench`, D127) need only a portable C row file built for the peers; the Vestra rows are a separate program.

## 8. Open questions for the owner

1. No on-device installer in the first system; install from the host. Agreed?
2. Slot payload limit 96 MiB, and programs on the volume rather than in bootfs?
3. One userland tier, no C/C++: drops glmark2, vkmark, Vulkan CTS.
4. Orange Pi RV2 (devicetree) in scope at all? Is rv64 still worth a third arch in CI?
5. Should driver changes block on a recorded board run?
6. Should the board keep FreeBSD as its default OS for test runs, or may VectraOS own it with A/B recovery (needs working watchdog and serial control)?
7. Prefix and ESP directory name (`vectra` proposed).
8. Is a trial commit deadline of 120 s acceptable?
9. Language of `vx` before Vestra can run host tools.
10. Keep the CIX codec firmware (no stated licence)?
