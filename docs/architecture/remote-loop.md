# The remote loop: change a running board without booting a host OS

The road to RC1 (decision 29) runs through it. A first-class goal (owner, 2026-12-27): "concentrate on the remote sessions
so we can minimize the boots through a host OS. They are one of the slowness
items." It applies to the Orange Pi 6 Plus first, and is brought up as early
as its dependencies allow, before the desktop.

**The measure:** an ordinary change to the kernel, a driver, a service or a
program reaches the board and reports back with no host-OS boot. Each boot
through a host OS is recorded with its reason. It is not a measure of
unattended work: there is no remote power switch, and every test on hardware
has a person in the loop (decision 24: "Anything tested on the hardware needs a
human in the loop."). QEMU is what runs unattended.

Statements about the original come from its pages, tools and board notes,
read but not run. "Unverified" marks what was not checked. Values marked
(proposed) may still change.

## 1. What sent the original back to a host OS

| Cause | Evidence in the original | Answered by |
|---|---|---|
| The board ran VectraOS only as a one-shot boot from FreeBSD; each run copied an image onto the ESP and rebooted twice | `.claude/skills/board-run` | §3 stage B, §4 R1 |
| Only some images had a cpu server; booting any other lost the session | `man/1/vx-build` ("No other image has a cpu server"), `man/1/vx-remote` (`remote test`) | R3, F-platform-31 |
| An image built without the second toolchain had no shell, so no session could start; only a power cycle helped | board notes, "A board image built on the Mac has no rc" | R4; one userland tier |
| The installed system had no way to update itself at first; its ESP held one copy, so the bootfs was written in place | board notes, "Updating the installed system" | F-platform-03, -09 |
| A trial was not committed unless a test manifest or a person did it | F-platform-01 | §5 |
| A panic halted, or a bad system had nothing to reset it | F-platform-02 | R7 |
| A hung service did not stop the watchdog refresh; the board stayed up and unreachable | `board-run` skill, "What it doesn't cover" | R7, F-platform-32 |
| A refused warm boot or reboot left the services ended | `man/8/reboot` | R8, F-platform-30 |
| The board's RAM read zero after a reset, so panic records did not survive | `man/7/panic`, F-platform-16 | §6 |
| The firmware's reset sometimes never returns (about 1 in 35 by the board notes; FreeBSD hangs too; not fixed) | board notes, "A reset that never comes" | warm boot avoids reset; §7 |

## 2. Pieces

| Piece | What it is | Needs |
|---|---|---|
| remote set | the closure required to hold a session: kernel, userboot, supervisor, devmgr, NIC driver, `net`, `factotum`, `gate` with its session service, the log and `/proc` | built as one named list; statically linked, in bootfs |
| session | [services §3.3](../design/services.md) `gate`: Noise, one trust list, typed operations | remote set |
| built-in operations | `status`, `log`, `push`, `run`, `restart`, `warmboot`, `update`, `commit`, `rollback`, `reboot`, `panic-record`, and from the volume on `unlock` (decision 39). No shell needed. `session <command>` runs rc when the image has it | remote set |
| push | files go into memory on the board, with length and SHA-256 checked before use | session |
| warm boot | new kernel and bootfs from memory, no firmware; nothing is written to disk | push, device quiesce |
| update | [platform §3.5, §4.2](../design/platform.md): write the other slot, trial it, commit or fall back | push, NVMe, ESP service |
| module push | replace a service, driver, program or library and restart what uses it ([system §11.9](../design/system.md)) | push, supervisor |
| host tool | `vx`: build, push, reconnect, follow the log, confirm, collect records. C23 throughout; the session client shares the wire code with the target (decision 46) | host unit tests against QEMU |

## 3. Minimum path, in order

| Stage | Adds | Done when | Host OS on the board |
|---|---|---|---|
| Q (QEMU) | loader with slots, record, watchdog and panic record; kernel; system layer; supervisor; serial console | the slot scenarios pass ([platform §4.6](../design/platform.md)) | not used |
| A (QEMU) | SMMUv3 (arm64 `iommu=smmuv3`), devmgr, virtio-net, `net`, `factotum`, `gate`; push, run, log, panic record, warm boot; then virtio-blk, ESP service, update | the fault list in §8 passes | not used |
| B (board) | PL011 (DBG2) console, GICv3/ITS, ACPI and PCIe enumeration, **SMMUv3 on the PCIe unit**, RTL8126 behind it, the same remote set and warm boot | a session, then a warm boot into a rebuilt image and back | one deploy of a **base image** to VectraOS's ESP |
| C (board) | NVMe behind its write gate, ESP service, update with trial, commit and fallback | the base image replaces itself; a broken one falls back | only for recovery |
| D (board) | module push, service and driver restart | a driver changes without a warm boot | only for recovery |

The desktop, audio, the volume and the other base components come after stage C
and are developed through this loop, up to RC1. GPU, NPU and VPU come after RC1.
amd64 runs stages Q and A in QEMU alongside arm64 (decision 31).

Once the base image holds a session (end of stage B), our loader becomes the
board's default boot entry (decision 23), set from the host OS or the firmware
menu. From then on any reset, a person's power cycle included, returns to the
base image. A warm boot writes nothing, so a failed experiment costs one reset.

The loader is split before the first board deploy (decision 32): a small fixed
loader picks and verifies a slot, and each slot carries the boot stage that
builds BootInfo ([platform §4.1](../design/platform.md)). Stage Q builds and
tests both.

Board dependencies not to discover late:

- SMMUv3 is required (decision 11, [kernel §3.7](../design/kernel.md)): the
  PCIe unit is brought up before the NIC masters the bus. Whether firmware
  leaves it enabled at entry is not settled by the original's notes (enabled
  in one, off in another), so both must work. Warm boot must leave it aborting,
  not bypassing, and the new kernel must take it over.
- Whether the RTL8126 can be reached without running AML, and whether it
  needs MSI (ITS), is unverified. The GIC-700's ITS is not cache-coherent
  ([drivers §6](../design/drivers.md)).
- The NIC driver needs the RTL8126_2 microcode blob, and must keep a link it
  finds up: resetting it cost about 3 s per warm boot.
- The NVMe disk is shared with other systems. The only writable partition is
  VectraOS's own ESP. The 249 MiB one the original made holds two slots only
  if the 96 MiB payload budget holds (F-platform-09). It holds the original's
  installed system, which leaves no room for two slots: the first board deploy
  copies its files off and deletes it (decision 36). No other partition is
  touched. The volume gets a partition of its own, which the owner creates from
  the host OS once (decision 38).

### 3.1 Hardware sessions

A person is at the board for every run (decision 24), so their time is what a
session spends.

- Prepare the whole batch first; everything in it has passed in QEMU.
- Order it: warm boots, then slot updates, then what is likely to need a hand
  (watchdog and panic tests, power cuts, checks to look at or listen to).
- `vx` runs the batch, captures the serial console throughout, records results
  per commit, and says when it needs the person and for what.
- The recovery for a silent board is a power cycle, which starts the base
  image. A watchdog or panic reset does the same without a hand, but no plan
  relies on a run nobody is watching.

## 4. What must never break it

| # | Rule | Check |
|---|---|---|
| R1 | The loop never writes the committed slot. Updates write the other slot; warm boots write nothing | slot module host tests |
| R2 | The loader is not part of an ordinary push; the boot stage is, inside its slot. Replacing the loader is a separate, explicit operation (F-platform-06) | tool refuses `loader` in `update` |
| R3 | Every image that can be pushed contains the remote set; the build fails otherwise | image build |
| R4 | The remote set depends on nothing outside itself: no volume, passphrase, compositor, GPU, shell, settings or swarm | dependency check over the package graph; boot test with each absent or failing |
| R5 | Node key, trusted keys and network settings are readable before any volume opens. They are unencrypted on the ESP (decision 25), so anyone with the disk can impersonate the node. The boot stage hands them up in memory, so no disk driver is needed to hold a session | boot test with the volume locked |
| R6 | A new system is committed only by proof that it can be reached (§5) | scenario test |
| R7 | While a boot is unconfirmed: panic resets; the watchdog is refreshed only while the supervisor and the remote set answer their heartbeat; the deadline resets. The watchdog is armed before every jump, warm boot included | fault injection, QEMU; board for the watchdog |
| R8 | Stopping for warm boot or reboot: check the images and ask every driver to quiesce first; stop the remote set last. A refusal restarts what was stopped, or resets. It never leaves a running system without a session | test with a driver that refuses |
| R9 | Replacing part of the remote set while it runs is a trial too: the old image is kept, and restored unless the host reconnects within 30 s (proposed) | test with a NIC driver that fails to start |
| R10 | A push is a **consistent set**: everything that shares a schema hash, interface hash or build stamp goes together, from one build. The tool compares the node's stamp first and refuses a partial push that would not match. No version is negotiated (decision 30) | host test; a mismatched module is refused and the session stays up |
| R11 | A change to the remote set runs in QEMU (stage A tests) before it is pushed | `vx` runs them before a push; skippable, and never a merge gate (decision 14) |
| R12 | The host tool can always talk to the committed base: `vx` keeps the client built with each base until a newer one is committed | host test against the previous base |

R9 does not protect against a kernel or devmgr fault that takes the machine
down; R7 covers that.

## 5. Trial and commit

| Mode | Used for | Commits when | Deadline (R7) |
|---|---|---|---|
| confirmed (default for a pushed update, decision 26) | the loop | the host reconnects to the trial system and sends `commit` | applies, 120 s (proposed) |
| auto | a machine with no one pushing | the supervisor sees every service of the boot set started and the remote set listening with an address | applies |
| manual | a person judging by hand | `commit` | none |

The mode is recorded with the trial in the slot record. A warm boot from the
loop is also unconfirmed: unless the host reconnects and confirms within the
same 120 s, the board resets to the committed base. A warm boot is never
committed: it is gone at the next reset. To keep what a warm boot proved,
push the same files with `update`.

Confirmed mode departs from the original's automatic commit (decision 26),
which stays for a machine with no one pushing.

**What can change by a push.** Boot stage, kernel and bootfs travel together in
a slot, so a BootInfo change is an ordinary `update` with fallback. A warm boot
cannot carry one (the running system builds BootInfo) and is refused
([platform §4.4](../design/platform.md)); `vx` then uses `update`. Only a change
to the slot record, the manifest or the loader's handover replaces the loader
and both slots: until the second slot is written there is no fallback, and a
failure then needs a host OS.

## 6. Logs and panic records

| What | How | Limit |
|---|---|---|
| live log | `log` follows the kernel log ring over the session, with sequence numbers so gaps show | stops when the system dies |
| earlier log | the ring's tail from the start of this boot, sent on connect | ring size |
| crash of a program | the supervisor's record, fetched over the session | lost with no volume unless fetched; kept in memory until then |
| kernel panic | the next boot verifies the record and `panic-record` returns it ([platform §3.4](../design/platform.md)) | **on the board RAM read zero after a PSCI reset, so the record is expected to be lost** |
| kernel panic, board | the serial console, captured by the host tool all the time | needs the serial adapter |

The serial capture is the authoritative panic channel on the Orange Pi.
Two ways to do better, both unverified and worth one experiment each in
stage B:

1. reset with PSCI `SYSTEM_RESET2` (warm reset) and see whether RAM survives;
2. on panic, warm-boot a held copy of the base image instead of resetting, so
   RAM is never lost. It relies on the panic quiesce list (decision 12).

The first was run on the Orange Pi on 2027-01-01 (M6). OP-TEE panics as the
`SYSTEM_RESET2` call returns, the board then boots by itself from the first
firmware stage, and `panic-record` returns none. After the ordinary reset, no
boot of that day's sessions showed a dead boot's record either. So on this
board and firmware the serial capture stays the only record of a panic; the
second experiment is not built.

## 7. What still needs a host OS or a person's hand

Every hardware run has a person present anyway (§3.1); this is what they must
do besides watch.

| Situation | Needs |
|---|---|
| first deploy of the base image | a host OS, once; the original's installed system on VectraOS's ESP is copied off and then deleted (decision 36) |
| the volume partition | a host OS, once, to create it (decision 38); formatting and re-formatting go over a session |
| the loader replaced badly, both slots or the record destroyed, the ESP damaged | a host OS or a boot stick |
| a committed system that no longer holds a session (a fault found after commit) | a reset, then `rollback` if it can still be reached; else a host OS |
| firmware reset hang; hang before a watchdog covers it | a power cycle by hand; it starts the base image (decision 23) |
| network, cable or router down; address changed and unknown | serial console or hand |
| firmware settings, boot order | by hand, or the host OS |
| going to the other OS on purpose | nothing by hand: the OS cannot set `BootNext` (no UEFI variable services), so the slot record asks the loader to do it once ([platform §4.1](../design/platform.md)) |

The on-device installer stays out (decision 6). Updating a running machine
over a session is in.

## 8. Tests before the board

QEMU, one harness, unattended, no timing assertions: push with a wrong hash; a
boot stage that hangs and one that returns; a kernel that does not boot; a
kernel that panics before and after the supervisor starts; a bootfs without
`gate` (the build must refuse it; forced, it must fall back); a NIC driver that
hangs, one that refuses quiesce; a dropped link during a push and during commit;
a power cut at each step of update; an expired deadline; a warm boot with a
different BootInfo stamp; a locked volume.

On the board only, in a session with a person (§3.1): watchdog reset, warm boot
with real devices, panic record survival.

## 9. Budgets

| Budget | Limit | Note |
|---|---|---|
| warm boot: files on the board to session again | 5 s | original: 2.0-2.3 s once the link was kept |
| reset to session, committed base | report first | includes firmware |
| push | report MB/s | original about 120 MB/s under KVM; board unmeasured |
| host-OS boots per ordinary change | 0 | counted in the run record |

## 10. Findings this must fix

F-platform-01, -02, -03, -04, -05, -06, -07, -09, -16, -28, -30, -31, -32;
F-services-05, -06, -07, -09, -10, -11, -13, -14, -34;
F-drivers-01, -03, -04, -05; F-kernel-02.

## 11. Not settled

No owner decision is open (23-26 and 32 are made). The values marked (proposed)
and the unverified points above are for stage Q and the first board sessions.
