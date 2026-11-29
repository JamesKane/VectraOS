# D186. FAT32 is a library and a service beside fs(4): a node at `/mnt/<name>` over a block-class partition, long names read and written, and every write ordered with the device's flush (2026-11-28; amends D132)

D132 decided that FAT32 is read and written for the ESP and for sticks,
and left three questions for when the work started. V6g's item 2 starts
it: the installer (item 3) writes the loader, kernel, bootfs and
cmdline into `\EFI\vectra` and `\croi` of an ESP that other systems use
too, or makes a new ESP, so the driver must keep another system's files
byte for byte and must not lose them to a power cut.

## 1. Where the driver lives

Two parts, one engine:

- **`fs/fat32`, a tier 0 library** (`Fat32`): the volume, its
  directories, long names, ordering and mkfs, over a `FatDevice` of
  bytes with a flush. It has no I/O of its own. The host's `vx fat` and
  `vx disk` use it over an image file; the installer (item 3) uses it
  over a partition; the service uses it over a Node channel.
- **`bin/fatfs` (fatfs(4)), a service beside fs(4).** A block-class
  client: it opens a partition of sd(3)'s directory, writes `flush` to
  that disk's `ctl`, and serves the volume as the Node protocol, in a
  tree with `status` and `volume`, as fs does. A manifest mounts it:
  `mount /mnt/esp fatfs/volume create`. FDIO, `cp`, the file chooser and
  the rest reach it the way they reach `/data`.

This adds no mechanism (principle 1). The Node protocol is the control
path, sd(3) the block path, the manifest the mount. It replaces nothing:
Taisce stays the one file system for the system's own data (D8, D132),
and nothing but firmware's and other systems' files lives on FAT. A file
service per volume is how fs(4) is shaped, so a stick, a second ESP and
the board's ESP are each a `fatfs` with its partition as an argument.

The service takes no `--format`. fs makes a volume on a partition that
holds none, because Taisce partitions are the system's own; a FAT32
partition may be another system's, and a service that formats what it
doesn't recognise would erase an ext4 partition named by mistake. A new
volume is made by a program that was asked to (`vx fat format`, `vx
disk`'s efi partitions, the installer), and the service fails on a
partition that isn't FAT32, saying so.

The service has one thread, its own dispatcher's, so the volume has no
lock; a channel's batch is one step of it. Nodes are shared: one for each
directory entry that is open or walked to, so a write through one channel
shows in another's size. A batch that wrote ends with the volume synced.
The service takes no bulk ring (`attach` is `unsupported`; a client falls
back to batches, as it does for a disk that won't attach one), and no
fids or `memory`.

## 2. Long names, and their case rules

- **Read:** every VFAT long-name entry chain whose checksum matches its
  short entry (a chain that doesn't is ignored and the short name shows),
  UTF-16 to UTF-8 with surrogate pairs; a short name with the NT case
  bits (8: base, 16: extension) shows lower case. Short-name bytes above
  0x7F read as Latin-1, which is wrong for most code pages (BUGS).
- **Write:** a name that is 8.3 with its letters of one case in the base
  and one in the extension is one short entry with the case bits, as
  Windows 98 and later write it (`croi` is `CROI` with the bit). Any
  other name is a long entry chain and an 8.3 alias: upper case, spaces
  and dots out, characters outside ASCII letters, digits and
  `!#$%&'()-@^_`{}~` made `_`, and, when anything was lost or the base is
  over 8, `~N` after the first 6 with the first N not in use (`croi.20261031`
  is `CROI~1.202`). A name that differs from its alias only in case needs
  no tail. A name is 1 to 255 UTF-16 units, none of `"*/:<>?\|` or a
  control character, not ending in a space or period.
- **Match:** a name matches a long name or an alias, with ASCII case
  ignored. Case outside ASCII is not folded (FAT folds by a table the
  volume may carry; ours is the bytes). Two names that differ only in
  case outside ASCII may exist together; names that differ only in
  ASCII case may not.
- **Made names keep their case.** A rename that changes only case is
  one.

## 3. A write against power loss

FAT has no journal. The rules instead, which are what the code does
(`Files.swift`) and what the tests cut at every step:

- **The barrier is `flush`.** The device's `flush` (sd(3)'s `ctl`) makes
  every write answered before it durable. Within a step the disk may
  reorder; between steps it may not.
- **What reaches a file or directory comes last, and what is let go
  comes first.** Growing: the data, then the FAT (the new chain's
  entries, then the link from the old tail; both copies, the first
  whole before the second), then the directory entry's size, first
  cluster and time. Making a directory: its cluster (with `.` and `..`),
  then the FAT, then the entries. Growing a directory: the zeroed
  cluster, then the link. Removing: the entries (each marked deleted),
  then the FAT. Cutting: the entry's size, then the tail's end mark, then
  the freed clusters' FAT entries. Renaming in place (the same number of
  entries): one write. Renaming to a name of another length: the new
  entries, then the old marked deleted. Each public operation ends with a
  flush, so a call that returned is durable.
- **Big writes go in steps** of 2048 clusters, each ending with the
  file consistent, so a write cut half way leaves the file as long as the
  steps that finished, never longer than the bytes that reached it.
- **The dirty bit.** FAT entry 1's clean-shutdown bit is cleared and
  flushed before the first write, and set again by `sync`, with FSInfo's
  free count and next-free hint, after the last. The service syncs at the
  end of each batch that wrote. A volume mounted with the bit clear is
  `dirty`: its FSInfo is not believed and the free space is counted when
  asked.
- **What a cut leaves**, which fsck_msdos repairs without losing a file
  that was there: clusters no entry reaches (a growth cut before the
  entry, a removal cut before the FAT), a chain longer than its size (a
  cut), two entries for one chain (a rename to a name of another length
  cut between the two writes: fsck truncates the new name to an empty
  file and keeps the old name whole), an orphaned long-name entry, and
  the dirty bit. Nothing else. A file *being overwritten* in place may
  show some of the old bytes and some of the new ones, as on any file
  system without data journaling.
- **No repair here.** The service mounts a dirty volume and works with
  it; it never runs a repair. The host's fsck does (the installer's
  report says when the ESP was dirty).

## 4. mkfs

`Volume.format` (`vx fat format`, and `vx disk`'s `:efi` partitions)
makes FAT32 only, on a whole device, sized to it: 32 reserved sectors,
FSInfo at sector 1, the backup boot sector, FSInfo and trailer at 6 to
8, two FATs, the root in cluster 2, a volume label and serial. Clusters
are 4 KiB to 8 GiB and then as the specification's table says
(8, 16, 32 KiB), and halved down to the sector size when that is what it
takes to have the 65525 clusters that make a volume FAT32, so the least
a partition can be is about 33 MiB at 512-byte sectors, and a smaller
one is refused, not made FAT16. FAT12, FAT16 and exFAT are neither made
nor mounted (D132). The sector size is the device's (512 or 4096).

## Why not the alternatives

- **The driver in each user (a library only, no service).** The sticks
  and the ESP are used by programs that don't link the installer;
  `cp` and Tracker should see them through the namespace.
- **A kernel driver.** Nothing in the kernel reads a file system.
- **A journal of our own for FAT.** An ESP is read by firmware, which
  knows only what the FAT format says.
- **Copying another system's driver.** The code is written from
  Microsoft's published specification and checked against the host's
  `newfs_msdos` and `fsck_msdos`; no GPL source was read (the clean
  room's rule), and nothing is lifted from croi, todhchai or NeoVectra
  (IMPORTS.tsv is unchanged).

## What this leaves open

USB mass storage (item 5) gives sticks; the service needs nothing more
for them. The installer (item 3) is the first user of the library's
mkfs and of writing into an ESP that was not made by us; its boot-entry
work (item 4) does not touch FAT. Case folding past ASCII, code pages
for short names, a bulk ring and a hot unmount are not done.
