# LLD M05-3: ESP writes, update and trial

Milestone: [M5](../M05-remote-loop.md). Reviewer: Fable, because it is crash
consistency.
Status: accepted (round 2).

## 1. Scope

The `esp` service: everything the running system writes to the boot disk. Slot
update, the slot record, trial, commit and rollback, the node files and the
store, and `update-loader`. Design: [platform §3, §4.2, §4.3](../../design/platform.md).

Not here: the loader's decisions and the record's format (built in M1,
`lib/slot`; the loader's reading of files changes, §3.6); how pushed bytes reach the node (M05-2); who may ask over the
network (M05-1); NVMe (M7); FAT32 for other volumes (a general `fatfs` comes
with the volume and removable media).

**Decided** (owner, 2026-12-31): slot files have a fixed size and are
overwritten in place.

### 1.1 Changes to the design pages

Made in the change that accepts this LLD.

| # | Change | Why |
|---|---|---|
| E1 | Every file on the ESP that the OS writes exists from the start at its largest size. The OS never writes a FAT, a directory or FSInfo, except as E5 says | Metadata is shared by everything a boot needs; a torn write of it can lose both slots |
| E2 | A file's meaningful length comes from inside: the manifest's sizes for slot files, the manifest's own size field, an envelope for node and store files. The loader reads that many bytes and ignores the rest | E1: the directory's size no longer changes |
| E3 | Node and store files the OS rewrites are two copies with a sequence number and CRC, as the record is | An in-place rewrite of one copy can be cut |
| E4 | M5 builds an ESP service that reads FAT32 and writes file data in place, not `fatfs` with create, rename and remove (storage §4.7, M5's scope row) | Nothing in M5 needs them |
| E5 | `update-loader` rotates the first-cluster fields of three directory entries in one sector | The one metadata write, and it is one block |
| E6 | A slot holds only the files it was made with. A new name needs the disk tool, not `update` (platform §4.1 said a slot can add a file without a new loader; still true of the loader, not of `update`) | E1 |

## 2. Types and ownership

| Object | Holds | Owner and life |
|---|---|---|
| `esp` service | one block session on the boot disk; the parsed map; the record; at most one update | a static program in bootfs, started by the launcher. Restart is free: it reparses |
| map | for each file the OS may write: its extents (block, count), at most 64, and capacity in bytes | built at start from the FAT, then never changed (E1), except E5 |
| update | target slot, declared name/size/SHA-256 per file, bytes written per file, the client's session | `esp`; dies with the session that began it |
| record | `struct slot_record` and which copy is older | `esp` is its only writer while the OS runs |

**Finding the disk.** `esp` opens each block unit devmgr serves, reads its GPT
(`slot_gpt_header`, both rules of platform §4.1: the backup only for a damaged
primary) and takes the disk that has a partition whose unique GUID is
BootInfo's boot partition. Two such disks: it serves neither and says so.

**Authority.** The block session covers the whole disk; `esp` is trusted to
write only the extents in its map, the two record blocks and, for E5, one
directory block. Every write goes through one function that takes (file,
offset) or (record copy), never a block number from a client.

**The map is checked** before anything is written. Refused, so that `esp`
serves read-only: a chain shorter than the size; a cluster outside the volume, a
free or bad one; a cluster in two files of the map, or in a directory, or twice
in one chain; more than 64 extents; an extent outside the ESP's partition in
the GPT; a volume that is not FAT32 with 512-byte logical sectors or a block
size the disk session reports. The FAT read is the one the BPB names as active,
and where there are two, they must agree on every chain of the map. Cross-links
are looked for against **every** file and directory of the volume, not the map's
alone; a volume with more than the walk's limits is refused.

A boot partition GUID of all zeros matches nothing, and unused GPT entries are
not compared.

**Capacities** are the files' sizes, chosen by whoever makes the disk. No
constant in the loader or in `esp`. For an installed machine:

| File | Capacity |
|---|---|
| `boot.efi` | 2 MiB |
| `kernel.elf` | 6 MiB |
| `bootfs.img` | 88 MiB (with the kernel, under platform's 96 MiB payload budget, with room for the rest) |
| `cmdline`, `manifest` | 4 KiB each |
| node and store files, each copy | 64 KiB |
| the loader's three files | 1 MiB each |

Two slots are about 192 MiB, which fits the board's 249 MiB ESP. `vx` makes
test images with smaller capacities: `boot.efi`, the kernel and the loader's
files rounded up to 256 KiB, `bootfs.img` to 4 MiB, the rest 4 KiB; the image
grows if that does not fit.

Every name the OS will ever write is made with the disk, node and store files
included: each pair, both empty. A pair with no valid copy is *empty*, and its
first write goes to copy 0. A body is at most the capacity less 24 bytes, and a
longer length field makes the copy invalid.

## 3. Interfaces

### 3.1 The tree

`/svc/esp`, each part its own grant word:

| Path | Grant | Holder |
|---|---|---|
| `status` | `status` | gate, launcher |
| `slot/ctl`, `slot/new/<name>` | `update` | gate |
| `ctl` (`commit`, `rollback`, `other N`) | `commit` | launcher: it passes on what gate asks (M05-1 §3.2), and commits in auto mode |
| `node/<name>` | `node` | launcher, the only reader and writer (M05-1 §3.4) |
| `store/<name>` | `store` | launcher |
| `loader/ctl`, `loader/new` | `loader` | gate |

`status` is text: the running slot, whether it is a trial or a warm boot, the
record's fields, each slot's build and whether its manifest verified, and why
the service is read-only if it is.

### 3.2 Update

```
slot/ctl:  begin tries=N mode=confirmed|auto|manual build=B commit=HEX
                 NAME=SIZE:SHA256 ...
           stage          (all bytes are in: verify and arm the trial)
           abort
slot/new/NAME: sequential writes from offset 0, at most SIZE bytes
```

`begin` lists all of `boot.efi`, `kernel.elf`, `bootfs.img`, `cmdline`, and any
other name the slot has a file for. Nothing is written unless every refusal
below passes.

| Refused | Error |
|---|---|
| an update is in progress | `busy` |
| the running slot is an uncommitted trial | `trialRunning` |
| no record partition, or the map was refused | `readOnly` |
| no file for a name; `loader` or a loader name | `unknownName` |
| SIZE 0 (except `cmdline`) or over capacity | `noRoom` |
| a required name missing, a name twice, `tries` not 1-9 | `invalid` |

`stage` is refused (`incomplete`) if any file has fewer bytes than declared, and
(`mismatch`) if a read-back does not hash to the declared value.

### 3.3 Commit, rollback, other

`lib/slot`'s `slot_commit` and `slot_rollback`, with "running" taken from
BootInfo's slot. One rule is added here: **after a warm boot `esp` refuses
`commit` (`notRunning`)**, because what runs is not what the slot holds. The
session's `commit` after a warm boot does not reach `esp`: the launcher takes it
as the proof that the warm boot can be reached, keeps it from its deadline and
says that no slot is committed ([remote loop §5](../../architecture/remote-loop.md)).
`rollback` and `other` are allowed. `update` is allowed and writes the slot that was not booted
by firmware.

### 3.4 Node and store files

Each copy:

| Offset | Field |
|---|---|
| 0 | magic `VXNF`, version u16 = 1, zero u16 |
| 8 | seq u64 |
| 16 | length u32, CRC-32 of the 20 bytes before and of the body |
| 24 | the body, then ignored |

`name.0` and `name.1`. Read: the valid copy with the higher seq. Write: over the
other, seq + 1, then flush. **While a boot is unconfirmed** (a trial not
committed, or a warm boot) writes to `node` and `store` are refused
(`unconfirmed`): both slots share these files, and a system not yet proved must
not rewrite what its predecessor needs. After a warm boot this holds until the
next reset, confirmed or not, since a warm boot writes nothing (R1); trust
changes then last until reset, and M9's users of the store must cope with
`unconfirmed`. One pure module decodes it, used by `esp`, by the
launcher and by `vx`.

### 3.5 update-loader

`loader/ctl: begin SIZE:SHA256`, writes to `loader/new`, `swap`. The rest of
`loader/new` is filled with zeros. `\EFI\BOOT\BOOT<ARCH>.EFI` is not touched. The three
entries (`BOOT<ARCH>.EFI`, `LOADER.OLD`, `LOADER.NEW` in `\EFI\vectra`) have the
same capacity and must lie in one directory block, which the disk tool arranges
and the map checks. `swap` is refused on an unconfirmed boot. It runs in this
order, each flush answered before the next step:

| Step | Does | A cut leaves `BOOT` |
|---|---|---|
| 1 | flush the data of `loader.new` | the old loader |
| 2 | read it back and hash it | the old loader |
| 3 | write the directory block once, the first-cluster fields rotated: `BOOT` takes new's chain, `OLD` takes BOOT's, `NEW` takes OLD's | old or new; a torn block is the one unprotected window (platform §4.3) |
| 4 | flush, rebuild the map, reply | old or new until the flush is answered, then new |

A loader that does not start is not recovered by the machine.

### 3.6 What the loader reads

The loader of M1 reads whole files and compares lengths, so it starts nothing
from files of fixed size. It changes with E2:

| File | Reads |
|---|---|
| manifest | at most 1,092 bytes; the size is the field at offset 8, at least 68 and no more than was read; decode exactly that many |
| a slot file | exactly the manifest's size, with no look past it; a shorter file is invalid; size 0 reads nothing |
| node files | the directory's size, as now: both copies go up whole, and the reader chooses |

A file exactly as long as its contents still boots, so images of M1's kind do.
This changes `loader.c`, platform §3.1 and §4.1 step 4, and `lib/image`, which
gains a capacity for each file and places the loader's three directory entries
in one block.

## 4. Behaviour

### 4.1 Update

| Step | Writes | Then |
|---|---|---|
| 1 | record: `slot_writing` (`spare = false`, a staged trial cancelled) | flush |
| 2 | the target's manifest, first block zeroed | flush |
| 3 | the target's file data, as it arrives | |
| 4 | | flush; read every file back and hash it |
| 5 | the target's manifest | flush; read back and decode |
| 6 | record: `slot_stage` | flush |

`begin` does 1 and 2, the writes do 3, `stage` does 4 to 6. A flush that fails,
or any I/O error, ends the update with the error and leaves what a cut at that
step would.

**What is in the cache is not yet on the disk.** Two rules keep the older copy
of a pair from being written while the newer is not durable:

1. `esp` flushes once after parsing and before its first write of any kind, so
   what it read is durable. This covers a restart between a write and its flush.
   If that flush fails, `esp` stays read-only.
2. A record, node or store write or its flush that fails does not advance the copy in
   memory: the next write goes to the same block, as the loader's does.

**What a power cut leaves.** The model: a block being written when power goes
may hold anything; a block written and flushed holds its new value; a block
written and not flushed holds old, new or anything; other blocks are untouched.

| Cut in | Record | Target slot | Next boot |
|---|---|---|---|
| 1 | old copy valid | untouched | as before |
| 2 to 5 | `spare = false`, running slot active, not a trial | invalid, or whole only after 5 | the running slot |
| 6 | one of the two | whole | the running slot, or the trial |

No cut writes a block of the running slot, of a FAT or of a directory.

**Abandoned.** The session closes, or `abort`: nothing further is written. The
target stays invalid until another update.

### 4.2 Trial, commit, fallback

The loader's half is built. The OS half:

| Event | `esp` does |
|---|---|
| `stage` with `mode` | records it; the next reset starts the trial |
| `commit host` (mode confirmed or manual, or any: a person asked) | `slot_commit` |
| `commit auto` (boot set started, remote set listening) | `slot_commit` if the mode is auto, else `wrongMode` |
| `rollback` | `slot_rollback`; the caller then reboots |
| the deadline passes | nothing: the launcher resets, and the loader counts |

The launcher alone holds `ctl`, and its line says who asked: what `gate`
passed on is `commit host`.

### 4.3 Start

Parse GPT, FAT and the record; build and check the map. A record that does not
decode, or no record partition: serve read-only and say which. `esp` never
repairs, and never writes at start.

## 5. Concurrency

One thread. Requests are served in order, and a write to `slot/new` waits for
its blocks, so one client's update bounds its own rate. No locks. The block
session has `lib/port`'s bounds: 16 requests outstanding and four buffers of 32
pages; data is copied into them, never mapped from the client's. A flush is a
barrier both ways: `esp` sends one only when every earlier write is answered,
and sends no write until the flush is.

## 6. Limits

| Thing | Bound |
|---|---|
| files in a map | 32 |
| extents per file | 64 |
| directory entries read | 4096, depth 3 |
| clusters followed | the capacity of the file in clusters, plus one |
| block units probed | 16 |
| memory | the map and record, one GPT table (32 KiB), the session buffers (512 KiB). No file is held whole |

Every field of the GPT and FAT is untrusted input and is checked with
`<stdckdint.h>` before use.

## 7. Tests

| Invariant | How it is broken on purpose |
|---|---|
| the table of 4.1 holds at every cut | host test on a model disk that records writes and flushes. A run is cut at every write; every block of every unanswered request is old, new or garbled (all cases up to 8 blocks, else random with a seed). At each cut: if any target block changed, the durable record has `spare = false` and no trial of the target; a durable trial's target verifies; an answered `stage` is a durable trial; the loader's choice finds a committed slot; from an answered `begin` until step 5 the target verifies at no cut |
| the same across restarts | `esp` is restarted at every step, with the model's cache kept, then cut |
| the table of 3.5 | the same model over `swap`: `BOOT`'s chain hashes to the old loader or the new at every cut that leaves the directory block whole |
| no metadata write | the model disk fails the test on a write outside the map and the record blocks; in QEMU, the image after an update differs from before only in the target's extents and the record blocks |
| the order of 4.1 | mutations: drop the flush of step 1, 2, 5 or 6 where a cut can see it; write the manifest before the data; skip step 2. Each must break one of the statements in the first row. A flush no cut can see (step 4's, which step 5's covers) is not one |
| the loader reads fixed-size files | boot scenarios with padded files, a size field past the file, a short file |
| map refusals | images with a cross-linked, short, looping or out-of-range chain; fuzz the FAT and envelope parsers |
| warm boot refuses commit | unit and boot test |
| the real path | boot tests: update, reboot, commit on reconnect; update, no commit, fall back; reset QEMU during step 3 |

Before any of this: the boot disk in QEMU is a transitional virtio-blk without
`iommu_platform`, which the OS cannot drive behind the SMMU. The test image must
present it as a modern, confined device that EDK2 still boots from. If EDK2
cannot, the services and the slots move to a second disk, and the design is
unchanged.

On the board (M7): that NVMe writes of one block are not torn across blocks, and
that the firmware reads what was written after a reset.

## 8. Findings answered

F-platform-03 (ESP writes in order, record last), -05 (manifest last, verified),
-06 (loader only by `update-loader`), -09 (capacities checked before a byte is
written). F-platform-04 is closed where it lives (M1).

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | B1: the M1 loader starts nothing from fixed-size files | yes | §3.6 |
| 1 | B2: `swap` had no flush around the directory write | yes | §3.5 |
| 1 | B3: a restart or failed flush could put both copies of a pair at risk | yes | §4.1, two rules; tests |
| 1 | A1, A2: the mutation oracle and the cut model were too weak | no | §7 |
| 1 | A3: no real-path check of metadata writes | no | §7 |
| 1 | A4: map checks missing | no | §2 |
| 1 | A5: an unproved system could rewrite node and store files | no | §3.4 |
| 1 | A6: names and lengths of node and store files | no | §2 |
| 1 | A7: figures did not match `lib/port` | no | §5, §6 |
| 1 | A8: no record means read-only | no | kept: remote loop §7 already needs a host OS for a destroyed record |
| 1 | A9: tail of the loader's files | no | §3.5 |
| 1 | A10: test images did not fit | no | §2 |
| 1 | A11: cut table wording | no | §4.1 |
| 2 | B1-B3 closed; nothing blocking | | |
| 2 | N1: mutants the oracle could not kill | no | §7 |
| 2 | N2: who asked for a commit | no | §4.2 |
| 2 | N3: warm boots and node writes | no | §3.4: refused until reset, intended |
| 2 | N4, N5: a failing first flush; wording | no | §4.1, §3.5 |
