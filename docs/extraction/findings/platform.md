# Findings: platform (boot, firmware, libraries, install/update, build, vx, testing, ports, toolchain)

Paths are relative to the original, `/Users/jkane/Projects/OS/VectraOS`. "Verified" means both sides were read. Nothing was built or run.

## Boot, install and update

### F-platform-01: An installed system never commits an update, so the update is reverted
- kind: bug
- what: A trial slot becomes good only when something runs `update --commit`. The only manifest that does so is a test one, `kernel/manifests-test/autocommit`, and only the slots test image includes it (`kernel/slots.cmake:12,15`). The installed variant includes `esp` and `cpu` but no `autocommit` (`kernel/installed.cmake:7-11`). `man/8/update` and `man/8/install` BUGS say the installed system has no `esp` service; that is stale.
- consequence: Unless someone commits by hand, a good update runs for `tries` (3) starts, then silently goes back to the old system.
- recommended fix: Commit is a step of the supervisor's start sequence in every image that has an ESP, not an optional service. The test image that needs a never-committing build sets a boot option.
- needs owner decision: no
- confidence: verified
- Verification (second reading, 2026-12-27): confirmed for automatic commit only; severity lower. `vx update --commit` over the cpu link works on an installed system (`installed.cmake` has `esp`; `man/8/update` describes manual mode), so only an unattended or unaware user gets the revert. The BUGS text saying there is no `esp` service is stale.

### F-platform-02: Trial fallback assumes something resets the machine; often nothing does
- kind: contradiction
- what: `docs/decisions/D204` §3 and `man/8/update` say a trial that "hangs, panics or resets" is started only `tries` times. `man/7/panic` BUGS: without `athanor.panic.reset=1` a panic halts (`kernel/kernel/src/PanicRecord.swift:100-112`); only a test sets it. The only watchdog is the SBSA one from GTDT (`boot/Loader/AthanorProfile.swift`, `readPlatform` for arm64), so amd64 and rv64 have none; `man/7/watchdog` BUGS adds that one CPU is never reported stopped.
- consequence: A bad update can halt the machine for good; A/B slots give no unattended recovery.
- recommended fix: While the booted slot is on trial, panic always resets (the loader says "trial" in BootInfo), and the supervisor must commit within a deadline or the kernel resets. State in the design that hang recovery needs a hardware watchdog and which platforms lack one.
- needs owner decision: no
- confidence: verified
- Verification (second reading, 2026-12-27): confirmed.

### F-platform-03: Three ways for `update` to write files
- kind: two mechanisms
- what: D202's beside-and-rename, D202's in-place overwrite, and D204's slot write all live in `system/update/Main.swift` (`writeSlot`, `replace`; flags `--in-place`, `--no-slot`). With no room for a slot it silently (`NO SLOT`) falls back to the paths that have no way back; in-place loses the system on a power cut (`man/8/update`).
- consequence: Three failure models to test; the unsafe one is reached automatically.
- recommended fix: Slots only. An ESP without room for two slots is refused at install, and `update` fails without writing.
- needs owner decision: no
- confidence: verified

### F-platform-04: One slot record copy, and fallbacks that pick the oldest thing
- kind: design mistake
- what: `\croi\slot` is one 16-byte record rewritten in place (`lib/bootslot/BootSlot/BootSlot.swift`). Damaged or unreadable → slot A, whatever `good` was (`boot/Loader/Slots.swift`, `choose`; `update(8)` BUGS). In `committed`/`failed` state `decide` never checks that the slot's files exist, and `present` does not check `cmdline` (`Slots.swift`, the closure).
- consequence: A torn or bit-flipped record can boot a stale or half-written slot A; a damaged good slot has no fallback to the spare.
- recommended fix: Two record copies in separate files, each with a sequence number and CRC, written alternately; take the newest valid. Verify the chosen slot (F-platform-05) and try the other if it fails. With no valid record, pick the slot whose manifest verifies and has the higher build number.
- needs owner decision: no
- confidence: verified

### F-platform-05: The loader boots images it never checks
- kind: design mistake
- what: `update` sums files with FNV-1a while writing and reading back (`system/update/lib/UpdatePlan.swift`, `Sum`), but no sum is stored; the loader parses the ELF and loads bootfs unchecked (`boot/Loader/AthanorProfile.swift`, `athanorBoot`).
- consequence: A corrupted kernel or bootfs is found by crashing, and only the trial counter saves it, only for a trial.
- recommended fix: Each slot holds a `manifest` (sizes, SHA-256 of kernel, bootfs, cmdline; build id), written last. The loader verifies before use. No signing (out of scope).
- needs owner decision: no
- confidence: verified

### F-platform-06: The loader is shared, unslotted and replaced like any file
- kind: design mistake
- what: `\EFI\vectra\BOOTAA64.EFI` serves both slots and `update loader=` replaces it by FAT rename or in place (`system/update/Main.swift`; `man/8/update` BUGS: "a loader that fails to start is not rolled back"). A first slot update must carry `loader=` because an old loader ignores the record.
- consequence: The one file A/B cannot protect changes in the ordinary update path.
- recommended fix: Keep the loader small and stable, version the record and manifest it reads, and update it only by an explicit command that writes `loader.new`, verifies, then swaps and keeps `loader.old`. The installer also writes it to the removable fallback path only on an ESP it created.
- needs owner decision: no
- confidence: verified

### F-platform-07: The OS does not know where it booted from, so it guesses
- kind: design mistake
- what: `esp` serves "the first fixed disk holding `\EFI\vectra` and `\croi`" (`services/fatfs/esp.manifest`; `update(8)` BUGS: two installs are not told apart). The installer takes the first disk with `\croi\bootfs.img` as the stick (`man/8/install` BUGS). The running slot is learned from a `booted` field the loader writes to disk.
- consequence: `update` can write the wrong system's ESP; an extra ESP write at boot.
- recommended fix: BootInfo carries the boot partition's GUID, the slot, and whether it is a trial. Delete `booted`.
- needs owner decision: no
- confidence: verified

### F-platform-08: Install is unfinished and needs two boots of a stick
- kind: dead or unfinished
- what: `man/8/install` BUGS: NVMe is read-only and USB unseen, so it installs only between virtual disks; it never asks (no `/dev/cons`); the stick must be booted a second time by hand to create the boot entry (D192); no uninstall.
- consequence: The on-device installer has not worked on hardware since the kernel switch; its design cost (request files, `target=`, `next`, `list`) is large.
- recommended fix: First install is a host command (`vx disk` writes an image or a removable disk that boots and runs as the installed system). Defer the on-device installer; the loader writes no EFI variables until then.
- needs owner decision: yes
- confidence: verified

### F-platform-09: The installer accepts an ESP that cannot hold two slots
- kind: design mistake
- what: An existing ESP needs one copy plus 4 MiB (`system/install/lib/Plan.swift`, `espSlack`); a new one two copies plus 64 MiB. D204 §1: the board's 249 MiB ESP with a 145 MB bootfs cannot take a slot.
- consequence: The first real installed machine had no rollback.
- recommended fix: Fixed per-slot size limit as a build budget (kernel + bootfs ≤ 96 MiB), and install requires 2× that + 16 MiB free. Programs, fonts and firmware that are not needed to reach the volume live on the volume.
- needs owner decision: yes (the number)
- confidence: verified

### F-platform-10: Boot and update documents describe mechanisms that are not there
- kind: doc drift
- what: (a) D204 §4 says the launcher commits and `update.commit=manual` controls it; the code is an `autocommit` service (F-01) and no `update.commit` is read in `system/launch`. (b) `man/8/update` says the installed system starts no `esp` service; `kernel/installed.cmake:9` does. (c) `docs/performance.md` and CLAUDE.md still describe checks of the replaced kernel (F-22).
- consequence: An implementer following the decisions builds the wrong thing.
- recommended fix: The rewrite's design page is the current truth and is edited in place; decisions are history only and never cited as behaviour.
- needs owner decision: no
- confidence: verified for (a) and (b); (c) verified in performance.md

### F-platform-11: The boot handoff is an untyped word array defined twice
- kind: two mechanisms
- what: `kernel/kernel/include/handoff.h` is 64 numbered words, described in a comment, with per-arch meanings for the same word (2: PSCI conduit or UART stride; 8/9: GIC bases, LAPIC, or APLIC/IMSIC). The loader fills them by index (`handoff[45]`). Range types and framebuffer formats are defined again in `lib/handoff/include`.
- consequence: A wrong index is silent; every addition edits a comment, two writers (loader, warm boot) and a reader.
- recommended fix: One `BootInfo` record type, `@repr(C)`, with magic, version and size, per-arch parts in an enum or named sub-records, compiled into loader and kernel from one module with `comptime` offset asserts.
- needs owner decision: no
- confidence: verified

### F-platform-12: ACPI is parsed by two bodies of code
- kind: two mechanisms
- what: `lib/acpi` (`AcpiRoot`, `Iort`) serves loader and kernel; `drivers/bus/acpi` has its own IORT reader "which answers a different question" (`lib/acpi/AcpiRoot/Iort.swift` header). The loader also reads MADT, GTDT, FADT, DSDT (`_S5_` by byte scan), MCFG, DBG2, SPCR, RHCT.
- consequence: Two IORT walkers over untrusted firmware input to keep correct.
- recommended fix: One ACPI table module (no allocation, views over the table) used by loader, kernel and bus driver. The loader extracts only what is needed before the MMU is on.
- needs owner decision: no
- confidence: verified (the two readers exist; MCFG duplication not checked)

### F-platform-13: amd64 ignores the firmware's console description
- kind: bug
- what: The loader reads DBG2/SPCR and then sets `uart.base = 0x3f8` on amd64 (`boot/Loader/AthanorProfile.swift`); arm64 refuses anything but PL011, rv64 anything but MMIO 16550.
- consequence: A PC without COM1 at 0x3f8 (or a board with another UART) has no console or does not boot.
- recommended fix: Use DBG2 then SPCR on every arch; a missing or unsupported console is not fatal (framebuffer log).
- needs owner decision: no
- confidence: verified

### F-platform-14: Cores past 16 are silently dropped
- kind: bug
- what: `athanorMaxCores = 16` and each MADT loop just stops adding (`boot/Loader/AthanorProfile.swift`). If the boot core is past the 16th the loader says it "is not in the MADT".
- consequence: A 12-core/24-thread PC (the planned amd64 board) loses threads or fails to boot.
- recommended fix: Limit of 256 (BootInfo points to an array); print what is ignored.
- needs owner decision: no
- confidence: verified

### F-platform-15: The devicetree boot path is compiled and never called
- kind: dead or unfinished
- what: `Acpi.chooseDevicetree` (`boot/Loader/Devicetree.swift`), `BoardEeprom`, `lib/dtacpi` and `lib/fdt` link into the loader (`boot/CMakeLists.txt`), but `athanorBoot` has no caller and requires ACPI ("no ACPI tables"). `vx dtc`, `firmware/dts` and about a dozen K1 drivers depend on the path (`docs/unported.md`).
- consequence: Several thousand lines carried with no running test.
- recommended fix: Do not port any devicetree code until a devicetree board is being brought up.
- needs owner decision: yes (is the Orange Pi RV2 in scope)
- confidence: verified

### F-platform-16: Two crash record formats, neither surviving the only board
- kind: two mechanisms
- what: `lib/crashlog` (D191: header, sections, CRC-32C) is unused by the kernel, which writes its own page of log tail with FNV-1a (`PanicRecord.swift`); `man/6/crashlog` BUGS says so and crashd is in no image. `man/7/panic` BUGS: the Orange Pi's reset leaves RAM zero.
- consequence: Dead format; no post-mortem on hardware.
- recommended fix: One sectioned record written by the kernel and read by the next boot. Accept that it is lost where reset clears RAM and rely on the serial console there.
- needs owner decision: no
- confidence: verified

### F-platform-17: The panic quiesce list has no user
- kind: dead or unfinished
- what: `lib/quiesce` (D196) is imported only by its own tests; no kernel code references it (grep for `Quiesce`, `quiesce_register`). The ABI header `power.h` still declares its types.
- consequence: A panic leaves DMA running; the documents suggest otherwise.
- recommended fix: Drop. A panic resets the machine (which stops DMA); where it halts instead, say so. Revisit with the IOMMU.
- needs owner decision: no
- confidence: verified
- Owner (decision 12, 2026-12-27): keep the list; the kernel replays it at panic and before warm boot. The recommendation above (drop) is superseded.

## Build and tools

### F-platform-18: The module graph is written three or more times
- kind: two mechanisms
- what: `Package.swift` (209 targets, 156 test targets), `cmake/CroiUser.cmake` (`croi_user_module` table), `kernel/tools/build-user.sh` (hard-coded `case` lists of modules per program, its own cache and depfiles) and `build-kernel*.sh`. D13 says the two builds "never build the same target"; they compile the same sources.
- consequence: A new dependency is edited in several places; `unported.md`: nine tier 1 programs do not build because their recipes lack files tier 0's have since.
- recommended fix: One manifest per package (Vestra's), one build graph. Image assembly is a `vx` step over built artifacts.
- needs owner decision: no
- confidence: verified

### F-platform-19: The build calls itself
- kind: design mistake
- what: CMake's `vx` target runs `swift build` inside the source tree on every build (`CMakeLists.txt`); `vx` runs CMake; the images need SwiftPM's IPC macro plugin path (`.build/debug/IPCMacros`).
- consequence: Lock contention (`vx` must be built first), stale plugin risk, three tools to debug a build.
- recommended fix: `vx` is the only driver; it invokes the Vestra build for code and does images itself. No CMake, no Ninja, no shell scripts. Generated code is a `comptime`/`derive` or a checked-in generator output.
- needs owner decision: yes (Vestra's build tool must cover cross targets and custom link layouts)
- confidence: verified

### F-platform-20: The boot tests are a shell program around QEMU, twice
- kind: two mechanisms
- what: Tests use `kernel/tools/check-boot-uefi.sh` (427 lines, ~30 `ATHANOR_*` environment switches, verdict by grepping the console) and 48 `check-*.sh`; icount, the hot-reload test and vk-cts use `tools/qemu.sh` (443 lines, Croi-era, its own flags). The arm64 `-kernel` boot tests run a differently linked kernel from the shipped one (`kernel/CMakeLists.txt`: `athanor.elf` vs `athanor-board/athanor.elf`).
- consequence: Test logic is untyped and hard to change; some tests do not exercise the shipped image path.
- recommended fix: One harness in `vx` (machine description, devices, result protocol) and one boot path: UEFI loader, the shipped kernel. Tests report structured result lines; the console grep remains only for panics.
- needs owner decision: no
- confidence: verified

### F-platform-21: Images are per test and per board session
- kind: design mistake
- what: About 30 `kernel/*.cmake` files define bootfs variants; hardware needs `engines`, `board`, `gputest` and more, run by hand (`docs/freeze.md`, `docs/unported.md`).
- consequence: New drivers sit in images nobody boots; each test adds build rules.
- recommended fix: A small fixed set of images (test, desktop, board); tests are chosen by boot command line. A driver is in the board image as soon as it builds.
- needs owner decision: no
- confidence: verified for the files; "nobody boots" from freeze.md

### F-platform-22: Most budgets have no running check
- kind: contradiction
- what: Principle 13 and CLAUDE.md: a budget without a check is not a budget. `docs/performance.md`: "No running check judges these on Athanor yet" for all kernel/IPC budgets; of files/memory only `services.rss` and `desktop.rss`. `tools/bench/lib/Rules.swift` still lists Croi's names. Limits live in program sources, tolerances in `Rules.swift`, targets in the table.
- consequence: Speed regressions go unseen; three places to edit per budget.
- recommended fix: One budget table (name, unit, limit, tolerance, floor, image, platform) read by the harness; a budget row without a measuring test fails CI. Start empty and add a row with its test.
- needs owner decision: no
- confidence: verified

### F-platform-23: The bench measures a debug kernel and depends on an agent skill
- kind: design mistake
- what: `docs/performance.md` §3: the board image is a debug build because a release cannot pass board-test's test hooks. `tools/vx/BenchCommand.swift` runs `.claude/skills/board-run/board-run.sh`, which assumes FreeBSD installed on the board.
- consequence: Figures are not of what ships; the build front door cannot run without an assistant's private directory.
- recommended fix: Benchmarks are ordinary programs in a release image, needing no test hooks. The board runner is part of `vx`, with the board's host OS a parameter.
- needs owner decision: no
- confidence: verified

### F-platform-24: Timing checks inside emulator tests, handled by deleting them
- kind: design mistake
- what: `docs/roadmap.md` Known issues 5, 6, 7, 13 are load-dependent failures under TCG/KVM; D88 and CLAUDE.md: "a check that flakes is removed, not retried"; an arch suite has a 5-minute cap.
- consequence: Coverage erodes; a real race (issue 6 says it may be one) is removed with the check.
- recommended fix: Emulator tests assert order and state, never elapsed time. A flaking check is quarantined with an owner and reason, not deleted. Races go to host model tests.
- needs owner decision: no
- confidence: verified

### F-platform-25: Hand-maintained risk map
- kind: design mistake
- what: `docs/risk.tsv` (504 lines) maps paths to tests; `docs/freeze.md` records a test dependency the map misses.
- consequence: Every new file or test needs a row; wrong rows skip tests silently.
- recommended fix: Derive affected tests from the package dependency graph; keep a short override file for non-code inputs.
- needs owner decision: no
- confidence: verified

### F-platform-26: Half the build exists to work around the compiler
- kind: language workaround
- what: `kernel/tools/rv64-swiftc.sh` (LLVM tail-call fault), `system/sys/floor/bridge.c` (retain spare bits), `cmake/CheckNoArc|CheckNoPlaceholder|CheckNoEndlessDestroy.cmake`, two SwiftPM/CMake builds (macro plugin), CLAUDE.md "Toolchain pitfalls" (14 items).
- consequence: If copied, the rewrite inherits checks for faults it cannot have.
- recommended fix: Port none. Add a post-link check only when a Vestra fault is found, with a test that shows the fault.
- needs owner decision: no
- confidence: verified

### F-platform-27: Two userland tiers with two toolchains
- kind: two mechanisms
- what: Tier 0 is Embedded Swift on the stock toolchain; tier 1 needs LLVM and Swift patched (25 patches, `tools/toolchain/patches`), built from source (~20 min, ~12 GB), is not built by `vx ci`, and nine of its tests do not build (`unported.md`, `man/8`, D47).
- consequence: Two libc builds, two program kinds, shared libraries and a linker (D124) that only tier 1 needs.
- recommended fix: One tier: Vestra, one toolchain, no patched toolchain. C/C++ programs are not supported in the first system. The owner decided on 2026-12-27 that this one tier has shared libraries and in-process hot reload (system §11).
- needs owner decision: yes for C/C++ (drops glmark2, vkmark, Vulkan CTS and any C++ port); shared libraries decided by the owner 2026-12-27. 
- confidence: verified

### F-platform-28: Board-only code merges without a board run
- kind: design mistake
- what: Merge commits through 2026-12-27 (`git log`) say "The board is away, so the owner had it merged before a board run, which is owed"; `docs/freeze.md` lists six owed board sessions. QEMU has no model of most Sky1 devices.
- consequence: An unknown amount of the last weeks' code has never run.
- recommended fix: Board tests are a `vx` target, run with a person present (decision 24), with a recorded result per commit (`hardware/runs.tsv`); a driver change without one is marked unverified in the support list, automatically.
- needs owner decision: yes (whether to block merges)
- confidence: verified

### F-platform-29: Four generations of names in one tree
- kind: doc drift
- what: `CROI_*` macros, types and ESP path `\croi\` (the replaced kernel), `athanor` (kernel), `vectra`/`EFI\vectra`, `vx`, `td_*`.
- consequence: Identifiers mislead about which design they belong to.
- recommended fix: One prefix. ESP directory `\vectra\`; loader `\EFI\vectra\`.
- needs owner decision: yes (name)
- confidence: verified

### F-platform-30: A refused warm boot or reboot leaves the services ended
- kind: bug
- what: The launcher ends services before the last check can refuse. `man/8/reboot`: after `warm boot refused` "the system goes on, its services ended"; a devmgr refusal comes after drivers have ended, the display's and keyboard's too.
- consequence: A node reached over the network is left running with no session; only hands recover it.
- recommended fix: Check first, stop the remote set last, and on refusal restart what was stopped or reset (architecture/remote-loop.md R8).
- needs owner decision: no
- confidence: suspected (read in the manual, not in the code)

### F-platform-31: Only some images can be reached
- kind: design mistake
- what: The cpu server is in the `--cpu`, installed and everyday images only (`man/1/vx-build`, `services/cpu/cpu.manifest`, `kernel/everyday.cmake`); `vx remote test` boots an image with no network session. A board image built without the second toolchain had a server but no rc (board notes).
- consequence: Trying a build can end the session and cost a power cycle and a host-OS boot.
- recommended fix: Every pushable image carries one checked "remote set" with built-in operations that need no shell (remote-loop.md R3, R4).
- needs owner decision: no
- confidence: verified (pages and manifests)

### F-platform-32: A hung service does not stop the watchdog
- kind: design mistake
- what: The kernel refreshes the watchdog while CPUs make progress, whatever user space does (`man/7/watchdog`; `.claude/skills/board-run/SKILL.md`, "What it doesn't cover").
- consequence: A trial whose services hang stays up and unreachable until a power cycle.
- recommended fix: While a boot is unconfirmed, refresh only while the supervisor and remote set answer a heartbeat (remote-loop.md R7).
- needs owner decision: no
- confidence: verified (pages)

## Not covered

- Not built or run; no hardware behaviour checked.
- `boot/Loader/{BootEntryRequest,BootVolume,Devicetree,Firmware,Console,Main}.swift`: skimmed or partly read.
- `lib/{fdt,dtacpi,elf,check}`: headers and interfaces only; `lib/rt`, `lib/fmt` by name. `lib/ring`, `lib/pagetables`: excluded.
- `system/install/Installer.swift`: outline only; `system/install/tests`, `system/update/tests`.
- `tools/{cpu,dtc,fontgen,iconsgen,idlc,lightgen,man,npu,rc-oracle,ucdgen,vkgen,xml,unsafe,hardware,image}`: at most headers. Code generators are other areas' concern.
- `cmake/{Tier1*,Glmark2,Vkmark,VkCts,sysroot,cxx}.cmake`; port patches and port sources (glmark2 and vkmark upstreams are GPL/LGPL and were not opened).
- `bench/peers`, `tools/peer-bench/rows.c`; `docs/boards/*` except the backlog's first page; most of `docs/decisions` outside D11, 13, 88, 187, 192, 204 and heads of others.
- The 48 check scripts individually; `sdk/tests`, `user/test` suites (kernel/service areas).
