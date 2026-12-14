# D185. The partition table is the disk's, edited by writing it: one GPT reader and writer in the block library, a `disk` program that writes it through `data`, and `reread` on `ctl` for sd(3) to read it again; there is no `part` or `delpart` (2026-11-28, V6g item 1)

V6g installs VectraOS from a stick into free space on a disk that holds
other systems. It needs a program on the device that lists a disk's
partitions and free space, makes and deletes partitions and names them,
and sd(3) to serve what it did. The roadmap's first words for it were
that `ctl` "takes `part` and `delpart` and re-reads the table".

## The decision

- **One list of partitions: the table on the disk.** Plan 9's sd(3) has
  `part` and `delpart` because its partitions are in memory, put there
  by a program (`prep`, `fdisk`) at each boot; here the table is the
  disk's own GUID partition table, read by sd(3), by UEFI, and by the
  other systems on the disk. A `part` that changed sd(3)'s list without
  the table would give the disk two lists, which the next boot (or the
  other system) would settle one way, and a `part` that wrote the table
  would make sd(3) a second table editor beside `disk`, with its own
  rules for overlap, the backup, and names (principle 1: one mechanism
  for the job). So sd(3) edits nothing.
- **`disk` writes the table through `data`, and `ctl` is told to
  `reread`.** `data` is the whole disk and is already writable; the
  table's sectors are whole sectors on it. `ctl` gains one line,
  `reread`: sd(3) reads the table again (as it does when the disk is
  first served) and serves the partitions as they now are. Nothing else
  changes in sd(3)'s protocol, and a program that writes a table by
  hand (a `dd` onto `data`, an installer) uses the same two steps.
- **`reread` is refused while a partition is open** (`permission
  denied`, as NodeError has no busy). Open partitions hold their place
  in the list: a partition file open across a table change could be
  another partition's bytes, or past a disk's new end, to whoever holds
  it. `data` and `ctl` don't count, as the program that edits the table
  has them open. A session on a partition counts from its open until its
  holder's channel closes and the unit learns of that on its dispatcher's
  thread, so `reread` right after a close may be refused again: a caller
  that must succeed tries again. The refusal leaves the table written
  and sd(3)'s list as it was; `disk` says so.
- **One reader and writer, in the block library** (`GPT` in
  `drivers/block/lib/GPT.swift`; `vx disk` used a host-only copy in
  `tools/image`, which is gone). It makes a table new (the protective
  MBR, the primary header and entries, the backup entries and header at
  the disk's last sector; 512- or 4096-byte sectors; 1 MiB alignment) and
  reads one (`GPT.Table`), keeping its bytes: the header as it was, every
  entry as it was, whatever is past the 128 bytes UEFI defines and
  the padding after the entries. An edit changes the bytes of the entry
  it makes, deletes or names, and nothing of another; the headers' fields
  other than the entries' CRC and each header's CRC are copied. The write
  is the backup's entries and header, a flush, then the primary's and a
  flush, so a reader at any step finds a table, the old or the new (one
  flush after all four let the disk make the primary durable first,
  component review, 2026-12-14). sd(3)'s partitions are read from the same
  `Table`.
- **A damaged primary is read from the backup** (amended 2026-12-14):
  where the primary header or entries fail their checks, the header at the
  disk's last sector and its entries are read, both checksums as for the
  primary, and sd(3) logs that it is the backup it serves. Neither copy is
  repaired, and `disk` won't edit such a table. The CRCs say only that a
  copy is whole, so the reader bounds what a header claims: the entry size
  (128 to 4096, a power of two), the count (1024 at most) and the arrays
  within the disk.
- **Names are served without spaces** (amended 2026-12-14): each space
  and control byte of a name is `_` in sd(3)'s files, before duplicates are
  numbered, as `ctl`'s `part` line is split on them. The table keeps the
  name; a program that finds a partition by its table entry finds its file
  by its first sector in `ctl`.
- **What an edit may do.** It makes a partition only in free space (what
  no entry covers inside the header's usable range, from 1 MiB
  boundaries, in runs of at least 1 MiB), moves and resizes none, and
  zeroes an entry only to delete it. It refuses a table whose backup
  header isn't at the disk's last sector (a disk cloned onto a larger
  one: UEFI's fix is to move the backup, which this doesn't do to
  another system's disk), a full table, a name in use or one sd(3) would
  rename (`data`, `ctl`, empty, over 36 characters or with `/`), and a
  partition of the zero type. It writes no sector outside the table's
  two copies, so another system's partitions are never touched.
- **`disk`** (tier 0, `bin/disk`, run from rc): `disk SD [list]`,
  `disk SD create NAME TYPE SIZE|rest`, `disk SD delete NAME`, `disk SD
  name NAME NEWNAME`, where NAME may be `#N`, and TYPE `esp`, `taisce`
  or a GUID. After writing and flushing it reads the table back and
  compares it with what it meant before it asks for the re-read. It
  makes no table on a disk that has none: that stays `vx disk`'s.

## What this leaves out

- A partition's type or attributes can't be changed, and a disk with no
  table can't be given one on the device. The installer needs neither.
- A busy error in NodeError, which would let `reread` say why. It would
  change a wire enumeration every client decodes.
- sd(3) repairing a table from the backup: it only reads it; UEFI's
  recovery is the firmware's.

## Test

`GPTTests` (host): the table at both sector sizes with its backup and
checksums; free space; a partition made with every other entry's bytes
(unique GUIDs and attributes) kept and only the table's sectors written;
refusals (overlap, full table, a name in use, a backup not at the end);
`reread`, refused with a partition open. `boot-disk` (QEMU,
`bin/disk-test`): a virtio-blk disk given another system's table, where
`disk` makes `taisce` in the free space; the other entries and bytes are
the same, sd(3) serves it after the re-read, a rename is refused its
re-read with the partition open, and a delete frees the space.
