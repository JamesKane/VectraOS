# D204. The ESP holds two slots of the system and a 16-byte record in a file; the loader counts a trial's starts before it makes them and goes back to the last good slot when they are spent; the launcher commits a boot that comes up; and `update` writes the inactive slot and changes the record last (2026-11-30, V6g; extends D202, D187; amends D192)

D202 made the installed system able to replace its own ESP files, and said
outright what it did not do: a copy of the system to go back to, a trial of
the new one, and a way back by hand. An update that wrote a bootfs of 145 MB
over the old one in place, as the board's ESP must, lost the system to a cut;
one that was written beside and renamed still left a system that started and
then failed (a bad driver, a manifest that stops the launch) with no way
out but another update from another place. This is the design D202 named as
waiting, for the installed system, built on D202's path and the loader (D187),
and nothing else.

## 1. The slots on the ESP

**Two copies of the three files the kernel starts from.** Slot A is where the
installer put them, `\croi\kernel.elf`, `\croi\bootfs.img` and `\croi\cmdline`;
slot B is the same three names in `\croi\b\`. The loader file in
`\EFI\vectra\` is one file, shared: the boot entry names it (D187), and a
firmware entry per slot would be a second mechanism for choosing which one
starts. The command line is in the slot (a new build may need another one,
and `update.commit=manual` is in it), the devicetree of an rv64 ESP (`\dtb\`)
and the boot entry's request file are shared.

**An ESP made before slots migrates by doing nothing.** Slot A is the layout
it has; a file `\croi\slot` that is not there means slot A and no trial, and
the loader says nothing, as it never did. The first update that has the room
makes `\croi\b\` and the record; `update` refuses to make a record without
`loader=` in the same update, since a loader that predates the record starts
slot A whatever the record says.

**Where there is no room, nothing changes, and it says so.** A second slot
needs the new three files again beside the running ones, and a megabyte over
(`UpdatePlan.slotRoom`, host-tested: the files already in the inactive slot
give their clusters back). The installer has sized a new ESP for two copies
and 64 MiB since D202 (the desktop's would be 364 MiB), so a new install has
it. The Orange Pi 6 Plus's installed ESP is 249 MiB with one 145 MB bootfs:
about 94 MiB free for 154 MiB of files. `update` there says `NO SLOT: slot b
needs N bytes and a megabyte over, and the ESP has M to write them in`, and
does what D202 did: beside the old where a file fits, in place where it
does not, with no way back. A reinstall, or a new ESP beside it, makes the
room; there is no repartitioning in an update.

## 2. The record

`\croi\slot` is 16 bytes, little-endian, written over the old in one
write (one sector of the file's first cluster):

| Bytes | |
|---|---|
| 0-3 | `VXSL` |
| 4 | version, 1 |
| 5 | `active`: the slot the loader starts (0 A, 1 B) |
| 6 | `good`: the last slot committed |
| 7 | `booted`: the slot the loader started last, which is the running one |
| 8 | `state`: 0 committed, 1 trial, 2 failed |
| 9 | `tries`: starts a trial has left |
| 10 | `spare`: the slot that isn't `good` holds the system before it, whole |
| 11 | 0 |
| 12-15 | CRC-32 of bytes 0-11 |

A record that is short, has another magic or version, a field out of range
or a wrong sum is no record: the loader says so and starts slot A, which is
the layout every ESP has and the older system more often than not. It is a
file the loader reads, not an EFI variable: the board's variables are the
owner's (D187 writes them only when a request says so), the variable store
of a firmware may be locked or volatile, and the running system reaches the
ESP through the esp service (D202) and not the firmware.

`lib/bootslot` (module `BootSlot`) is the record and every decision on it, as
pure functions over bytes, no allocation: `decide` is the loader's, `stage`,
`commit` and `rollback` the running system's. The loader, `update` and the
launcher compile that one file, so none of them has its own reading of the
record. `BootSlotTests` plays every sequence as the loader and the running
system would, one start at a time.

## 3. What the loader does

Before it reads the kernel, after the boot entry's request (which may reset)
and before anything is read from a slot, `Slots.choose` reads the record and
asks `decide`:

- no record: slot A, nothing written, nothing said;
- committed or failed: `active` starts; the record is written only if
  `booted` isn't `active` yet (the first start after a rollback);
- a trial with starts left: **the start is counted first**, `tries` less one
  and `booted` set, written, and the console says `slot: b, on trial, 0 starts
  left after this one`; then `active` starts. A trial that hangs, panics or
  resets before anything is judged is started `tries` times and no more, with
  nothing running to count it;
- a trial with no start left, or whose kernel or bootfs is not on the volume:
  `good` starts, the record is written `active = good, state = failed`, and the
  console says `slot: the trial of b is out of starts, falling back to a`.

A record the loader can't write for a trial (a read-only volume) isn't
started: it could not be counted, so the good slot starts and the console
says so. The write is `EFI_FILE_PROTOCOL.Write` and `Flush` at offset 0 of
the existing file (`BootVolume.overwrite`; two more shims in `efi.h` and the
`Write` and `Flush` fields typed), before ExitBootServices as everything the
loader does; the kernel still calls no firmware after it.

## 4. What declares a boot good, and how that reaches the record

**The launcher does, when it has started every service.** `launcher.start`
returns only when each service of the manifests was started in order, an
exporting one answering (a failure throws and stops the launch); that is the
moment, and the launcher already runs the esp service. It reads the record
through the esp service's tree (`launcher.open("esp")`; it is the root of
every authority the services have, so the guarded service (D202) is not
widened), and if the state is a trial and `booted` is `active` it writes the
committed record: `good = active`, `spare = true`. It says `launcher: slot b
committed: the boot is good`. An image with no esp service, a machine with no
installed system (a node started by `vx remote boot`) and an ESP with no record
have nothing to commit, and it says nothing.

`update.commit=manual` on the command line, which the launcher reads as it does
`launcher.until`, leaves the trial to `update --commit`, run in a cpu session
once the person has judged: `launcher: update.commit=manual: slot b stays on
trial until update --commit`. This is also what a system whose first boots need
a person to watch (a board's desktop) is for, and how the tests make a build
that never marks itself good, which needs no failure to be made up.

`commit` needs `booted == active`, so the running system never vouches for a
trial that is staged and not started (`update --commit` right after an update
is refused).

**Rejected:**
- **A service or a program of its own that polls.** One more process, a
  threshold to choose (how long? how many restarts?) and a clock in a check;
  "every service started" is a fact the launcher has already.
- **Good after a time.** A timer is a guess, and a loader that counts starts
  needs no clock. The cost is that a system that starts and fails later is
  kept (BUGS in update(8)); the manual mode is the answer for one that needs
  judging.
- **The kernel or the loader commits.** Neither can reach the ESP after
  ExitBootServices (no firmware; the file system lives in a service).
- **EFI variables** (BootNext, a counter variable): see §2.

## 5. The commands

`update` is D202's program; it gets arguments, not a mode. With `kernel=`,
`bootfs=` and `cmdline=` together, and the room, it writes the slot that isn't
running:

1. the record is read; an update is refused while the running system is a
   trial that isn't committed (`booted != good`: the other slot holds the only
   good system, and an update would overwrite it);
2. the space is judged; no room says `NO SLOT` and goes on as D202 did (§1);
3. if the record says the other slot is a spare, that is cleared first
   (`spare = false`): a slot being written can't be gone back to;
4. the three files are written straight into the inactive slot, **nothing reads
   it**, each summed as it is read and read back whole;
5. the loader, if named, by D202's beside-and-rename (it is shared);
6. **the record, last**: `active` is the new slot, `state` a trial of `--tries`
   starts (1 to 9, 3 if not said), the good slot unchanged.

A cut at 1 to 5 leaves the record as it was, so the running system starts as it
did; the half-written slot is a spare nobody can reach, and the next update
writes over it. A cut at 5 is D202's (the file is missing for a directory
write, and the next `update` puts it right). The record write at 6 is one
sector of one file: either the old record or the new, and both name a system
that was whole.

`update --commit` is §4's; `update --rollback` is the way back by hand:

- a trial staged and not started is cancelled (the good slot starts);
- a trial running is given up (`state = failed`, the good slot next boot);
- otherwise the spare, the system before the last update, starts next boot and
  the one that ran becomes the spare, so it goes both ways. With no spare (no
  update yet, or the last trial failed, or its slot is half written) it is
  refused: `there is no earlier system to go back to`.

`update --slots` prints the record as words (`running=b active=b good=b
state=committed tries=0 spare=yes`), which the tests and a person read.
`vx update` takes `--tries`, `--no-slot` and the three actions, and `--reboot`
as before; it adds nothing the node doesn't do.

`--in-place` and `--no-slot` are D202's way unchanged, applied to the files of
the slot the next boot starts, and are refused nothing: a person may want them.

## What it replaces

D202's `update` is not replaced: it is the path every file takes, and its beside
and in-place ways remain where there is no room, or when asked. What the slots
replace is the thing D202 listed as missing: a record of which system is good,
and a way for a failed one to be put back without another machine.

Nothing is imported. The roadmap's waiting row named todhchai M9 (atomic
updates on Taisce S2) and NeoVectra 06 (ESP slots and a trial boot, whose boot
chain was Limine); neither checkout is on this machine, so what is taken from
them is only what the row says, the shape (two slots, a trial that is counted,
a last good one), and each piece here is designed from this tree: the record's
bytes, the loader's decision, the commit. Taisce snapshots (D153) are the
other half of a rollback, for data, and are not part of this: a system that
goes back leaves the volume as it is.

## Consequences

- **boot-install-slots** (arm64, about 110 s) starts from a disk made with the
  files the installer writes (build 1 in slot A, another system's ESP and
  partition beside ours) and takes six boots: an update to build 2 as a trial of
  one start, cancelled and staged again; the loader counting build 2's start and
  the launcher committing it, and `update --rollback` back to build 1; build 3
  (which commits only by hand) staged, started, refused an update over it,
  committed by `update --commit`; build 4 (which never commits) staged and
  started; and its start was the only one, so the loader goes back to build 3
  and says so. After each the host reads the record's bytes, each slot's files
  against the build's, that nothing is left beside, and that the other system's
  files, partition and table entries are as they were. No check waits on a
  clock but 60 s hang guards.
- **boot-install** keeps D202's checks, its two `vx update` calls given
  `--no-slot` and `--in-place` (they judge D202's way).
- Host: `BootSlotTests` (the record, `decide`, `stage`, `commit`, `rollback`, a
  whole life), `UpdatePlanTests` (slot places and room).
- The board's installed ESP (249 MiB) has no room: `vx update` says `NO SLOT`
  and writes in place, as D202 does; slots there wait for a bigger ESP.
- amd64 and rv64 build the same sources (the loader's write is the UEFI file
  protocol's, the same on each); neither is run here, and boot-install-slots is
  registered for arm64 as boot-install is.
- Not covered: a loader that fails to start (shared, replaced by D202's
  rename), a record the volume writes torn, and a trial that hangs with
  nothing to reset the machine. update(8)'s and intro(8)'s BUGS say each.
