# M7: Board storage and update: high-level design

Process: [README](README.md). Design: [remote-loop §3 stage C](../architecture/remote-loop.md),
[platform §3.5, §4](../design/platform.md), [drivers §3.10, §6.2](../design/drivers.md),
[storage §4.9](../design/storage.md).

## Goal

The base image replaces itself over a session, a broken replacement falls back
on the board's own disk, and nothing outside VectraOS's ESP is ever written.

## Scope

| In | Out (where) |
|---|---|
| NVMe driver behind the PCIe SMMU unit, both disks | SD and USB storage (M12) |
| the write gate: GPT check and one writable partition | any writable volume partition; Taisce, encryption (M9) |
| M5's ESP service and `update` on real media | `vx install`, on-device installer |
| trial, commit, fallback, `rollback`, `reboot other`, `update-loader` once exercised | APST, multiple namespaces, power states |

## Needs

- M6: session, warm boot, SMMU, ITS, default boot entry, a base on the ESP.
- M5: ESP service, `update`, trial modes, `vx`; M05-3's crash order.
- M4: block class helper (slots, deadline, reset), virtio-blk as its first user.

## Parts

    update ──> ESP service ──> block contract ──> nvme ──> [write gate] ──> disk

| Part | Note |
|---|---|
| `nvme` | one instance per controller; block class rules ([drivers §3.10](../design/drivers.md)). Sky1 facts: relaxed ordering off, disable before configure, re-enable bus master after warm boot, Identify vendor differing from PCI vendor shows DMA never landed |
| host memory buffer | the board's Crucial drive uses one: memory the controller owns until told otherwise. It must be taken back at quiesce, warm boot and driver death (invariant I3, [drivers §2.2](../design/drivers.md)), or not offered |
| write gate | judged at the submit point from the command actually issued; writable only if both GPT copies are good, equal and stable on re-read; read-only by default |
| who may write | the partition whose GUID BootInfo names as the boot partition, granted to the ESP service at run time. No list in an image (37). The volume partition is added at M9 by GUID and type in the node files (38) |
| update path | in bootfs; needs no volume ([platform §3.5](../design/platform.md)). The NIC and NVMe streams are separate |
| slot room | two slots of at most 96 MiB plus loader and margin in 249 MiB; `update` fails and writes nothing otherwise |
| boot selection | loader on real firmware: record copies, tries, `BootNext` for `other` |

QEMU's NVMe model carries the driver and gate tests (two disks, foreign
partitions, damaged GPTs). The board adds the drives and the firmware.

## Order inside the milestone

1. In QEMU: `nvme`, the gate, its refusals, `update` over it with the M5 fault list.
2. On the board, by warm boot (nothing written to any ESP): read-only, then dry run.
3. First write: `update` from a warm-booted image into the inactive slot.
4. Trial and fallback; the base replaces itself; power cuts last.

## Hardware sessions

The driver reaches the board by warm boot. M6 left the NVMe ESP with
test-sized files and no record partition, and the OS can make neither
([M07-1](lld/M07-1-nvme-write-gate.md) §4.6), so one host-OS boot, between
sessions A and B, adds the record partition and re-fills the ESP.

| Session | Person does | Proves |
|---|---|---|
| A: reading (warm boot of the dry image) | watches | both drives identified, confined; GPTs read; the gate, writing nothing, prints the boot partition's blocks (M6's disk has no record partition, so it says that too); warm boot with the driver loaded, repeatedly |
| the host step | boots the host OS once: the record partition, the ESP re-filled | nothing; it is a deploy |
| B: writing | watches; picks the host OS in the menu only if asked | update, confirm, commit; a trial with a kernel that panics, one that hangs (watchdog), one with no `gate`, one unconfirmed: each falls back; `rollback`; `reboot other` reaches the host OS once and the next reset returns |
| C: cuts | pulls power when `vx` says, a handful of times | a cut in the slot write, the manifest write and the record write each leaves a bootable committed system |

B and C may be one visit. B begins, after the host step and in a dry boot, by
having the node record a SHA-256 of each partition and of the tables; at the end
the node hashes them again. All but the ESP and the record partition must be
equal (the host OS's own writes between visits are excluded by hashing only
partitions it does not use).

The batches are `hardware/sessions/m7-a`, `m7-b` and `m7-c`, and what the
person does is in [board-sessions.md](board-sessions.md). The hashes are taken by
`survey` (`services/survey`), which only a dry image runs: a pushed program is
given no disk.

## Interfaces others rely on

| Interface | Used by |
|---|---|
| NVMe block service and the gate's grant of one partition by GUID | M9 (the volume), M12 |
| update of a running board, commit or fallback | every later milestone, RC1 |
| trusted store readable and writable by the launcher on the board | M9 |

## Findings to close

F-platform-09 (on the board's ESP); F-drivers-25 and -16 (for NVMe).
F-platform-01, -02, -03 and -32, closed in M5, are shown again on hardware.

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| [M07-1](lld/M07-1-nvme-write-gate.md) | NVMe driver and write gate | queue and buffer ownership; host memory buffer or none; reset, timeout, quiesce and warm-boot handover; the gate's checks, grant and refusal; what the dry run prints | Fable: DMA memory safety, and a mistake destroys another system's data |

Update and trial on the ESP is M05-3; a second design would restate it.

## Exit: show

- The base image replaced over a session and committed, then a power cycle
  starting the new one.
- Each bad update of session B falling back with nobody touching the board.
- Three power cuts, each followed by a boot and a session.
- Outside-region hashes unchanged. One host-OS boot across the milestone, the
  disk's preparation, recorded with its reason.

## Risks and unknowns

- A write bug damages a shared disk. Gate first, dry run first, and the person
  copies anything on those disks they cannot lose before session B.
- Firmware may ignore `BootNext` set by the loader, or lack room in its variables.
- A power cut in the loader's own FAT writes (record) depends on the drive
  honouring flush; session C samples it and cannot prove it.
- The firmware reset hang (about 1 in 35) ends an `update` reboot in a power cycle.

## Questions

None. Decided (37): the writable ESP is configured nowhere; it is the boot
partition BootInfo names. The volume is added at M9 by GUID and type in the node
files, and the driver checks both. The gate also permits the slot record's two
blocks, found by the record partition's type on the boot disk
([M07-1](lld/M07-1-nvme-write-gate.md) §3.3).

## Exit record (2027-01-02, Orange Pi 6 Plus)

Results by commit are in `hardware/runs.tsv`; the console captures are in
`hardware/serial/`, which is not committed and is on the dev machine only. The
base first installed was built at f2d8d4b; the updates of sessions B and C were
built at 0ac5231.

| Exit | Shown by |
|---|---|
| the base replaced over a session and committed, then a power cycle starting the new one | session B: two committed updates, and `rollback`; session C: the board came up from the committed slot after each pull of the power |
| each bad update falling back with nobody touching the board | session B: a kernel that panics; one that hangs, ended by the watchdog; one with no `gate`, and one nobody confirmed, both ended by the deadline |
| three power cuts, each followed by a boot and a session | session C: cut after the slot's files, after the manifest (the slot read `manifest=bad` after both, and the other booted) and after the record (the new slot booted on trial) |
| outside-region hashes unchanged | **not shown**: see below |
| one host-OS boot for the disk's preparation | recorded in `runs.tsv` with its reason. `reboot other` booted the host OS once more, as a step of session B |

| Session | Commit | Steps |
|---|---|---|
| A: reading | f2d8d4b | 13 of 13; nothing written |
| B: writing | 0ac5231 | every step passed, over several starts of the batch |
| C: cuts | 0ac5231 | 15 of 15 |

**What the board showed that QEMU and the host tests had not:**

| Found | Done |
|---|---|
| the drives end reads out of order; `survey` took that for a failed read | it takes them in any order |
| `survey` gave `vx_exits` a null message and faulted as it ended, in QEMU too | it returns from `vx_main` |
| the warm boots of a dry image were refused: QEMU cannot try an image the tree does not build | the batches say `--no-faults` |
| a person's `VX_FORCE_REMOTE_SET` reached the faults a push runs, so the no-`gate` fault failed | that fault unsets it first |
| a batch's wait for a console line matched one from an earlier boot | waits after `rollback` name the slot's own boot. In session B's last run the unconfirmed-boot step passed on such a line; the capture shows the board did fall back |
| `update` commits before the watchdog can end a muted boot | the hang is staged, not committed |

**`net` faulted once** (`VX_FAULT_NO_MEMORY`), on the first push to the first
boot of the installed base, reached from the host OS. The launcher restarted it.
It did not recur in ten reboots and pushes, or later in the sessions. In QEMU
`net` stays near 1 MiB of its 32 MiB budget during pushes. The cause is not
known. The kernel now says, on such a fault, how full the budget is and how many
frames are free (288e077).

Warm boot to session took 3.6 to 6.5 s over nine warm boots on the board, above
[M6](M06-board-session.md)'s 5 s budget in five. M6 saw 4.5 to 4.6 s.

**Not shown:**

- **That no other partition changed.** `survey` reads every disk it finds, and
  the board's other drive, the host OS's, is not to be tested (owner,
  2027-01-02). The write gate is what kept writes inside the ESP and the record
  blocks: the console lists only those, and QEMU's gate tests cover refusals.
- The other drive was read before that was said: by its driver at every boot,
  which reads the partition table to look for the boot partition, and by
  `survey` for part of its first two partitions. Nothing was written to it. The
  installed base still starts a driver on it.
- A block deadline that resets a real drive (F-drivers-25): not provoked.
- A damaged GPT on the board: QEMU only.
- The host memory buffer is never offered ([M07-1](lld/M07-1-nvme-write-gate.md));
  both drives worked without one.

After the sessions, `update-loader` was run once on the board, at 21c5671: the
loader was replaced, and the board booted through it to its committed slot. The
loader sent was the one this tree builds, whose code the board already had.

Under QEMU at the exit, on the code of 288e077 with `vx telemetry`'s rule for
`lib/nvmecore`: `vx check`; `vx test`, 98 programs; `vx boot --exit`, 66
scenario runs passed; `vx boot --slots --exit`, 38. None failed. `vx boot
--release` fails three scenarios on both architectures: `acpid dies`, `hardware
service dies` and `power cut at each step of update`. They fail the same way at
a62052a, before M7's code, and need hooks only a debug build has.

`vx telemetry` at 288e077: 75,220 lines delivered (kernel 23,838, drivers
4,892, userland 46,490).
