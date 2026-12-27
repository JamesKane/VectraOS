# Verification of serious findings

Method: read the original's code, looking for the guard, caller or later step that would make each claim false. Nothing was built or run, so CONFIRMED means "the path exists in the code", not "reproduced". Paths are relative to `/Users/jkane/Projects/OS/VectraOS`.

| Claim | Verdict | Correction |
|---|---|---|
| F-kernel-22 | CONFIRMED | none |
| F-kernel-23 | CONFIRMED (amd64, arm64) | rv64 SUM is never set, so it already has the SMAP behaviour |
| F-kernel-24 | CONFIRMED | none (high: any program panics amd64) |
| F-system-104 | CONFIRMED | low: needs two heap failures on non-pthread threads |
| F-system-117 | CONFIRMED (was suspected) | the manifest still has to declare the gated right |
| F-desktop-01 | CONFIRMED | none |
| F-desktop-02 | CONFIRMED | same narrowing as 117 |
| F-desktop-57 | CONFIRMED | none |
| F-services-01 | code CONFIRMED, manifest evidence REFUTED | latent, not live |
| F-services-05 | CONFIRMED; factotum part UNPROVEN | none |
| F-services-26 | CONFIRMED | "easy" still needs a 16-bit ID guess when off-path |
| F-services-39 | CONFIRMED | low |
| F-services-42 | CONFIRMED | threshold is max(64 KiB, ~375 ms) |
| F-storage-02 | CONFIRMED | needs raw disk reading |
| F-storage-05 | CONFIRMED (not traced to the failing allocation) | none |
| F-platform-01 | CONFIRMED for automatic commit | manual commit works: lower |
| F-platform-02 | CONFIRMED | none |
| F-graphics-01 | CONFIRMED (early signal); freed-page part REFUTED | none |
| F-graphics-02 | CONFIRMED | blocking waits do see a lost group |
| F-drivers-03 | PARTLY: opt-in CONFIRMED, PCI live DMA REFUTED | lower |
| F-drivers-45 | CONFIRMED (arithmetic); occurrence UNPROVEN | one sensor per re-enable |

## Kernel

**F-kernel-22.** `kernel/kernel/arch/amd64/start.S:58` maps the layout with `0x83` (writable, no NX). `arch/rv64/start.S` uses `0xcf` (RWX, U=0). In `arch/arm64/start.S` the RAM and layout blocks have AP=00 and neither PXN nor UXN. `crucible/arm64/Crucible.swift` `newRoot` copies entries 0..127 into every domain. `core/DirectMap.swift` maps only the rest, and nothing remaps the layout. On arm64 EL0 can execute kernel text, at EL0 privilege only.

**F-kernel-23.** No code writes CR4.SMEP, SMAP or UMIP, or sets PAN. `start.S` only ORs `0x600` into CR4, so firmware bits survive. FMASK is `0x4700` (`arch/amd64/trap.S:250`), so AC is not cleared.

**F-kernel-24.** `core/Syscall.swift:361` checks only `entry` and `sp`. `Thread.create` stores `tls`; `core/Kernel.swift:77` calls `setThreadPointer`; `crucible/amd64/Crucible.swift:220` does `wrmsr(FS_BASE)`; `arch/amd64/arch.S:116` has no fixup. The resulting ring-0 #GP reaches `threadTrap` (`src-amd64/Trap.swift:61`), where `cs & 3 != 3` leads to `unexpectedTrap`, a panic. On arm64 there is no `mrs tpidr_el0` anywhere, so user writes are lost.

## System and desktop

**F-system-104.** `system/libc/pthread/lib/Threads.swift:57-61` gives every such thread the spare record with id `UInt32.max`. `Mutex.swift:35-41` then sees `owner == me` and increments the depth of a recursive mutex held by the other thread.

**F-system-117.**
- `services/fs/server/Sessions.swift:354` `setAttribute` checks only `session.writable`. The root channel is writable (`Service.swift:140`), and there is no check by path, owner or mode.
- A program with `/data` can therefore write `Grants:APP.capture` (`system/settings/lib/Settings.swift`, `Grants`). `services/radharc/Desk.swift:781` believes it.
- Limit: `capture` and `shortcuts` are offered only to a client whose manifest says so (`Main.swift:3564-3573`).
- Worse than claimed (inferred from code, not exercised): app manifests and their install records, `/data/apps/NAME/{manifest,grants}`, are on the same volume (`system/launch/launcher/Volume.swift`). `volumeProblem` (`system/launch/lib/Manifest.swift:542`) limits an app to what that writable record lists, apart from guarded items. A `/data` writer can plant an app that declares the right.

**F-desktop-01.** `services/radharc/Main.swift:2346` compares window owner with the client name, and `man/4/radharc:293` says so. `shell/notices/Main.swift:374` identifies the system log by title.

**F-desktop-02.** The write path is that of 117. `services/radharc/Desk.swift:609-615` `restoreLock` locks only if `Lock:Locked` is true, so writing false before a Radharc restart starts it unlocked. An encrypted volume that is still locked forces the lock screen anyway (`Unlock.swift`).

**F-desktop-57.** `shell/rc/native/System.swift:605` delivers a note as `domainKill`. Terminal input is relayed and lent (`Terminal.swift` header). `man/1/rc` BUGS says a note ends a program whether or not it would take one.

## Services

**F-services-01.**
- Confirmed: `services/factotum/lib/Session.swift:76` and `:91` allow any pattern when `scope` is empty, and `lib/Server.swift:138-141` leaves it empty for no grant lines or only `admin`.
- Refuted: rc (`shell/rc/shell.manifest:15`), cpu (`services/cpu/cpu.manifest:41`), 9gate (`9gate.manifest:18`) and swarm (`swarm.manifest:15-16`) all have `grant factotum` lines. rc cannot request `proto=pass` secrets.
- Remaining exposure: `kernel/manifests-test/lock-test` (`admin` only), and any future or volume-installed client with `use factotum` and no grant. Keep the fix.

**F-services-05.** `services/cpu/lib/Client.swift:118-128` clones the whole namespace and exports `/`. `Server.namespace` clones the server's own namespace and mounts the client at `/mnt/term`. Only admitted keys get in (`admits`). That factotum is usable across 9P is not shown: it hands out a channel capability, and rc's client has no `admin` ctl.

**F-services-26.** `services/ndb/lib/Resolver.swift` `keep` caches every record in `reply.answers` under its own owner. `answer` checks the ID and question, not the other owners. Ports are sequential (`services/net/lib/UDP.swift` `openUDP`, `TCP.swift:236`). The quality of the query-ID source was not checked.

**F-services-39.** `services/power/Main.swift:130-134` accepts `test-zone`, the main loop appends it to the real zones, and `.powerOff` follows. Holders found: `cpu` (`use power optional`, so remote sessions), `board-test`, and a volume app whose record grants `power`. A cpu session can already rewrite the ESP.

**F-services-42.** `services/audio/Main.swift:229` readies only the `audio` node, and `system/node/lib/Stream.swift:115-118` wakes only that node's waiters. A held write on `new` gets no other wake. Capacity is `max(64 KiB, rate*frame*3/8)`, capped at 1 MiB (`lib/Mix.swift:45`). The native test writes 48000 bytes to `new`, under the capacity, so it cannot catch this.

## Storage and platform

**F-storage-02.** `ringSlots` is 4 (`fs/taisce/lib/Superblock.swift:22`), so there are 8 copies. `commit` writes 2 (`Volume.swift:185-188`). `setKeybag` commits once (`Engine.swift:472-477`). Mount takes the newest, so exploiting an old copy means reading the disk directly. The volume key is unchanged in any case.

**F-storage-05.** `Allocator.availableCount` withholds the reserve unless `reserveOpen`, which `unlink` does not set (`FileSystem.swift:300-303`, `Engine.swift:539`). `man/4/taisce` BUGS records the failure. `tests/core/SpaceTests.swift` `aFullVolumeStillCommits` fills and syncs but never deletes.

**F-platform-01.**
- Only `kernel/manifests-test/autocommit` runs `update --commit`, and only `slots.cmake` includes it. The launcher does not commit, although D204 §4 says it does.
- But `installed.cmake` includes the `esp` service, and `manifests-test/cpu-installed` mounts it, so `vx update --commit` over the cpu link makes a trial good. `man/8/update` describes this manual mode. An unattended or unaware user still gets the revert.
- The BUGS text in `man/8/install` and `man/8/update` (no esp service) is stale against `installed.cmake`.

**F-platform-02.** `kernel/kernel/src/PanicRecord.swift:100-112` resets only with `athanor.panic.reset=1`, and only test scripts and QEMU tooling were found to set it. The loader arms only the SBSA watchdog from GTDT (`boot/Loader/AthanorProfile.swift:478-580`).

## Graphics and drivers

**F-graphics-01.** `drivers/gpu/mali/Service.swift` `closeContext` raises the signals before `destroyGroup`, and termination of a resident group is only requested (`lib/Scheduler.swift:392-393`). `lose()` raises on a failed reset. Freed memory is guarded: `zombies`, `reap` and `orphan` hold buffers until the group and VM are gone, and `lose()` frees nothing.

**F-graphics-02.** `complete` and `raise` ignore the job's error. A CS fault sets `invalid` without making the group unrunnable. `vkGetFenceStatus` and the already-reached path of `waitForValues` (`graphics/vulkan/drivers/core/lib/Sync.swift`) test only `completed`. Correction: a wait that has to block calls `MaliDevice.wait`, which checks `groupState` and returns lost (`graphics/core/mali/lib/MaliDevice.swift:1220-1227`). This does not catch a recoverable CS fault.

**F-drivers-03.**
- Confirmed: a host with no `HostShutdown` step answers "stopped". `NvmeDisk.shutDown` is called only by a test, so there is no NVMe shutdown notification.
- Refuted for PCI (nvme, virtio): devmgr itself turns bus mastering off and resets where it can (`drivers/devmgr/pci/BusManager.swift` `quiesce` and `stop`, `lib/Quiesce.swift` step 3).
- Platform devices: step 4 resets those that have resets. One that answers "stopped" without stopping and has no reset is the remaining hole; no specific instance was proven.

**F-drivers-45.** Swift gives `|` and `-` equal precedence, left to right, so `v | (1 << 5) - 1` is `(v | 32) - 1`. With the register already at `0x1F` the result is `0x3E`: sensor 0 is disabled. This happens only if the register survives a host restart. The driver releases the reset but does not pulse it; whether devmgr resets the block in between was not checked.
