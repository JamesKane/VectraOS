# D192. The installer is a tier 0 program on a stick's image, working in free space; the installed system's boot entry is made by the stick's loader, from a request that names the installed loader's partition by GUID and asks for BootNext and a reset (2026-11-28, V6g items 3, 4 and 6; amends D187)

V6g puts VectraOS on a board beside the system already there. The stick is
the one thing a person boots by hand; everything after it should be the
machine's. Three questions had no answer: what the installer is, what it
touches, and how the installed system gets a boot entry when D187's loader
makes an entry only for its own file and the installed loader has never
run.

## The installer

`bin/install` (install(8)) is a tier 0 Swift program in a stick's image
(`esp-board-install`; `esp-install-test` in QEMU). The image is the board's
drivers, the console and keyboard, and the installer: no fs, no network, and
nothing else that holds a partition open, since sd(3) reads a new table only
while none is (D185). The installed system rides in the stick's bootfs as
files under `lib/install`: the loader, the kernel, the system's bootfs and
its command line, and `files`, which says where each goes in the ESP. The
loader loads that bootfs through UEFI, so installing needs no USB mass
storage to read the system; the stick's ESP is written once, at the end
(below).

It works in free space and never moves, resizes or reads another system's
partition (D185's rule, kept). On a disk it:

1. checks an existing ESP (FAT32, room for the files), or plans a new one;
2. writes the new partitions through disk(1)'s table writer (`GPT.Table`,
   backup copy first, entries of other systems byte for byte): a new ESP if
   it isn't to use one, and `taisce`, in the largest free run left, or a
   size asked for;
3. zeroes the first and last MiB of `taisce`, so that no older volume's
   superblock is mounted (fs formats it at its first boot, D8);
4. formats a new ESP FAT32 (D186) or opens the one that is there, adds
   `\EFI\vectra\BOOTAA64.EFI` and `\croi\kernel.elf`, `bootfs.img` and
   `cmdline`, in the order D186 makes safe, and reads each back against the
   image; other files are not read or written;
5. last, writes the request to the stick's ESP.

Its plan is a pure function of the disk's table and the answers (`Plan`,
host-tested): it refuses a disk with no free space, a free run under 64 MiB
for Taisce, a `taisce` partition already on the disk (fs would find one of
the two), an ESP that isn't an ESP, isn't FAT32 or is too small, and a table
it won't edit. A disk it was not told to use is never touched.

Its interface is a command line (`--disk`, `--esp new|NAME|#N`,
`--esp-size`, `--taisce SIZE|rest|keep`, `--place first|last`, `--stick`,
`--yes`), and the same words in `\croi\install` on the stick, which the
line overrides. What both leave open is asked on the console
(`/dev/cons`), after the disks, their partitions and free space are listed;
`--yes` asks nothing and makes a missing answer an error, which is how
boot-install runs it, its answers on its stick. A stick without answers asks
for everything and never writes a disk without a typed `yes`.

`--taisce keep` uses the `taisce` partition that is there. A second
partition of that name is never found (fs takes the first, sd(3) numbers the
other), so the plan refuses it; `keep` is the way to install beside a
system's Taisce volume, the Orange Pi's dev volume (p7 of the Samsung) being
the case: nothing is made or written for Taisce, and a table is written only if
a new ESP needs it. The program is
tier 0 because the stick has no tier 1 on a Mac's build, and a program that
reads a disk, formats one and copies files needs none of rc.

## The boot entry

D187's loader makes an entry for the file it was started from. The
installed loader has never been started by firmware, so it can't make its
own, and the kernel calls no firmware after ExitBootServices. The stick's
loader can: it is started by firmware, it has the variable services, and it
runs again every time the stick boots.

D187's request file gains two lines, both only with a `place=` line:

- `target=<GUID>:<path>`: the entry's file is `<path>` (ASCII, from `\`) on
  the GPT partition whose unique GUID is `<GUID>`, not the loader's own. The
  loader finds the partition among the handles that have a device path, by
  the hard drive node (type 4, subtype 1) that ends a partition's path, and
  makes the option's path from that partition's path and a file node. The
  firmware's own path to the disk is used whole, so the entry is as one
  `efibootmgr` makes. A GUID no handle has fails the request: it is kept,
  as any failure is (D187).
- `next`: after the entry is made, BootNext is set to it, the request is
  removed, the volume is closed and the loader asks the firmware for a cold
  reset (`ResetSystem`, before ExitBootServices, within the kernel rules),
  so that the machine starts what it has just been told about.

Everything else in D187 stands: placement is the request's (`last` keeps
another system the default, which the Orange Pi needs, since every board run
returns to FreeBSD), a repeat reuses the entry, no other entry is written or
reordered, and without a request the loader does nothing.

The installer's request is
`place=last`, `target=<the ESP's partition GUID>:\EFI\vectra\BOOTAA64.EFI`,
`next`, written to the stick's `\croi\bootentry` when the files are
verified. Booting the stick a second time makes the entry, sets BootNext and
resets into the installed system, which has no request and starts from its
own file, the entry the firmware keeps. From then on the stick is not
needed. A request that can't be written (no stick) is printed, and the
installer says so and fails, unless `--stick none` says there is none.

### Why a second boot of the stick

BootNext is one boot, consumed by the stick's boot; the firmware returns to
BootOrder when the installer ends. There is no way to start the stick again
from the stick without an entry for it, and an entry for the stick would
stay in a menu after the stick is gone. The second boot is the person's, as
the first is: one more choice of the stick at the firmware's menu, or, on the
Orange Pi, FreeBSD's `efibootmgr -n -b <the firmware's own entry for the
stick>` and a reboot, which sets BootNext and changes nothing else.

### Rejected

- **The installer writes the request to the installed ESP.** Nothing starts
  that loader: the entry is what it is for.
- **A fallback `\EFI\BOOT\BOOTAA64.EFI` on the installed ESP.** The next
  stick or system takes it, or this one takes theirs: D187's reason.
- **`efibootmgr` or a runtime variable service from the installer.** Third
  party (D4), and a runtime variable driver in a program on the kernel is a
  second mechanism for what the loader does.
- **A warm boot into the installed kernel.** It would skip the firmware and
  make no entry.
- **The request names the disk's device path.** It differs by firmware and
  port; the partition's GUID is on the disk and is the one name every
  system uses for it.

## What it replaces

Nothing. The installer's table editor and FAT32 writer are disk(1)'s and
fatfs(4)'s (`NodeFatDevice` moves out of the service's `Server.swift` to be
shared), its size parser is `GPT`'s now (disk(1) uses it too), and the entry
is D187's with two more lines.

## Consequences

- boot-install (arm64) runs the whole path in QEMU: a stick (usb-storage on
  a qemu-xhci) installs onto an NVMe disk that holds another system, into
  a new ESP and into the other system's, then the stick boots the entry,
  and the disk alone does. It checks the other system's partitions, files
  and boot entries unchanged. amd64 and rv64 build the program and not the
  images: their sticks come with their boards (V6c, V6b).
- A board install writes to a disk, so its plan is the owner's: which disk,
  a new ESP or not, how the stick is booted, and what the firmware's order
  is afterwards are in the board's notebook ("The installer stick").
- `vx disk` takes a partition type, so a test can make another system's
  partitions.
- The firmware's reset after `next` is untested on the Orange Pi: its edk2
  may take a cold reset to the firmware's menu or to a hang that a power
  cycle clears (V6g's open items). `place=last` and BootNext do not depend on
  it: with no reset, the next boot of the board starts the installed system
  through `efibootmgr -n`.
