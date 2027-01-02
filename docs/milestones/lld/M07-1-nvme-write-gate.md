# LLD M07-1: NVMe driver and write gate

Milestone: [M7](../M07-board-storage.md). Reviewer: Fable, because it is DMA
memory safety, and a mistake destroys another system's data.
Status: accepted (round 2).

## 1. Scope

A block-class driver for NVMe controllers, one instance per controller; what may
be written through it and who decides; what devmgr does for it; and what a
board needs on its disk before it can update itself. Design:
[drivers §3.4, §3.7, §3.10, §6.2](../../design/drivers.md),
[platform §3.5, §4](../../design/platform.md).

Not here: the ESP service, the slot record, trial and commit
([M05-3](M05-3-esp-update-trial.md), unchanged but for §3.5 below); the M9
volume's grant; APST, power states, more than one namespace, trim, Write Zeroes.

**Threat.** The disks hold other systems. What is guarded against is a wrong
block number anywhere above the driver (the ESP service, a pushed program that
holds `devmgr`, a bad GPT) and in the driver's own request path. A driver that
has been taken over holds the controller and can write anything; the gate does
not claim otherwise. Its DMA is confined by its stream in any case (I1, I12).
A clone of the boot disk carries the same GUID and each controller's gate opens
on its own copy: `esp` serves neither, but a pushed program could write the
clone's ESP. Accepted with decision 37.

## 2. Types and ownership

| Object | Holds | Owner, life |
|---|---|---|
| `lib/nvmecore` controller | registers (through a hardware interface), the two queue pairs, the gate, the identity | pure: no system calls, runs over a model controller in host tests. One per driver instance |
| `nvme_gate` | namespace id; at most three block ranges that may be written; dry | built once at probe, before a client is served; never changed after |
| admin SQ, admin CQ, I/O SQ, I/O CQ, Identify page, PRP list page | one page each from the driver's stream. The SQs, and the list page, are attached **read-only** to the device | the driver, for its life |
| port buffers | the client's data; the device reads and writes them directly, no bounce copy | the port kit, as for virtio-blk; a buffer is the device's from submit to completion |
| host memory buffer | **none**: never offered (`Set Features 0Dh` is not a command the gate permits) | — |

**Host memory buffer.** The board's Crucial P3 asks for one. Without it the
drive is slower and correct. A controller reset disables a buffer firmware may
have set (NVMe 1.4 §5.21.1.13), and the driver resets the controller before it
reads anything; until then the function's bus mastering is what devmgr set, and
its stream holds nothing of firmware's, so a stray access faults. Faults taken
before the reset completes are drained and said, not counted as a failure.

## 3. Interfaces

### 3.1 Block contract

As [virtio-blk](../../../drivers/virtio-blk/blk.c): port ops read, write,
flush; offset in the disk's sectors; `describe` gives sectors, sector size (512
or 4096) and flags. `BLOCK_F_READ_ONLY` is set when the gate permits nothing;
`BLOCK_F_FLUSH` when the controller has a volatile write cache. `Error` gains
`denied = 9`: a write the gate refuses. A request's `buffer_offset` must be a
multiple of 4.

### 3.2 Who may write, and how the driver learns it

The one thing that names a writable disk is **BootInfo's boot partition GUID**
(decision 37). No message changes it and no image lists it.

1. `devmgr`'s manifest takes `resource bootdata`. It passes the boot-facts
   memory, read-only, to each driver it launches whose record is `class block`,
   as a `VX_START_BOOT_FACTS` entry.
2. The driver reads the GUID, reads the disk's GPT itself, and builds its gate.
3. A driver not given the facts, or given an all-zero GUID, permits no write.

The ESP service is the only manifest that mounts the block devices (§3.4), so it
is what the grant reaches. It still chooses nothing: it writes inside the ranges
or is refused.

### 3.3 The gate

`lib/nvmecore` has one function that puts a command in a submission queue. It takes
the 64 bytes as they will be copied and the byte length the data pointers were
built for, and the gate judges **those**:

| Queue | Permitted | Condition, from the encoded words |
|---|---|---|
| admin | Identify (06h); Create I/O CQ (05h), SQ (01h) | — |
| admin | Set Features (09h) | CDW10 exactly `07h` (Number of Queues, not saved), CDW11 `0` |
| I/O | Read (02h) | FUSE, PSDT (CDW0 15:8) and MPTR zero; `(NLB+1) × block` is the length |
| I/O | Write (01h) | as Read's; NSID is the gate's; CDW12 bits 31:16 zero, CDW13-15 zero; `SLBA .. SLBA+NLB` lies wholly in one range; not dry |
| I/O | Flush (00h) | NSID is the gate's; some range exists; not dry |
| any | every other opcode | refused |

Format, Sanitize, namespace management, firmware, security, Write Uncorrectable,
Write Zeroes, Dataset Management and Set Features for anything else cannot be
sent.

**Choosing the ranges** (`nvme_gate_choose`, pure, over a read callback):

1. LBA 0 is a protective MBR: its signature, and an entry of type EEh (a disk
   since relabelled as MBR keeps stale GPT copies). Read the header at LBA 1 and the entry array it names; read the header at the
   disk's last block and its array. Both must pass `slot_gpt_header` and their
   table CRCs; each must name the other in its alternate field; disk GUID, first
   and last usable block, entry count and size must be equal, and the two arrays
   byte for byte.
2. Read all four again: the same bytes.
3. Every used entry: `first ≤ last`, inside the usable blocks; no two overlap.
4. **Exactly one** used entry has the boot partition's unique GUID, and its type
   is the EFI System Partition's. That is range 0. None: this is not the boot
   disk. Anything else wrong: no range, and the reason.
5. Of the boot disk only: exactly one used entry has the slot record's type
   (platform §3.2) and is at least 1 MiB, and ranges 1 and 2 are the two blocks
   that hold the record's copies (`slot_gpt_find`'s), one block each. None, or
   more than one (the loader takes the first; `esp` would too): **no range at
   all**, and the reason, which names the boot partition's blocks, so that a dry
   run on M6's disk still shows them. `esp` cannot write without a record, and
   says `read-only: the disk takes no writes`.

Any failure leaves the disk read-only. The GPT is not re-read later: nothing the
gate permits can write outside the partitions.

**A refused request** is ended where it is refused. `drvq`'s `submit` can only
answer "no room", which would queue it again for ever; so `submit` takes the
request back (`drvq_take`), completes it with `denied` (or `invalid`, §4.2) and
returns true. No slot is left holding it, and it has no deadline.

**What it says**, one line a range, at probe, before serving:

    nvme: 0000:01:00.0: may write blocks F to L (the boot partition)
    nvme: 0000:01:00.0: may write block N (the slot record)
    nvme: 0000:02:00.0: writes nothing: no boot partition here

**Dry run.** `devmgr` given the argument `disks-dry` starts block drivers with
the argument `dry`. The ranges are chosen and said, with `would write` for
`may write`, the disk reports read-only, and every write and flush is refused.
`vx disk --dry` makes an image with that devmgr manifest.

### 3.4 Who reaches the disks

A mount of `devmgr/dev` gives every device, so `net`, which needs the network
cards, could open a disk. Mounts narrow instead: `esp` mounts
`/dev/block devmgr/dev/block`, `net` mounts `/dev/net devmgr/dev/net`, and the
grant's root path confines each (system §5.1). devmgr makes `dev/block` and
`dev/net` at start so that the mounts can be made before a device is ready.
`net` reads which unit confines its card from `dev/dma` today: each class
directory gets its own `dma` text, and `net` reads `/dev/net/dma`. In a class
directory a name that is not the class and a number is not a device. A
pushed program that `use`s devmgr still reaches them; it takes an `admin`
session to push one, and the gate holds for it.

### 3.5 ESP service

`disk.c` keeps the flags `describe` gave. A boot disk that reports read-only is
opened read-only, and `status` says `read-only: the disk takes no writes`. A
dry run therefore shows the slot, the map and the record, and writes nothing.

## 4. Behaviour

### 4.1 Bring-up (also after a reset)

| Step | Does | Fails if |
|---|---|---|
| 1 | read CAP: NVM command set, MPSMIN 4 KiB, MQES ≥ 1 | not so |
| 2 | if CC.EN: if CSTS.RDY is 0, wait for 1 or CFS; clear EN. Wait RDY 0 | not in time |
| 3 | clear the four queue pages; AQA, ASQ, ACQ; CC (MPS 4 KiB, NVM set, IOSQES 6, IOCQES 4) and EN; wait RDY 1 | CFS, or not in time |
| 4 | Identify Controller: vendor id must be the function's ("its DMA did not reach memory"); MDTS 0 or ≥ 5 (128 KiB); VWC; NN ≥ 1 | |
| 5 | Identify active namespace list, then the first: size, LBA format 512 or 4096, no metadata, no protection | |
| 6 | Set Features, Number of Queues 1 and 1; Create CQ 1 (vector 0, contiguous), Create SQ 1 | any status |

Registers are the BAR's first page and the doorbells at 1000h; a doorbell that
the grant does not map (a huge stride) fails the probe. With MSI-X the driver
does not touch INTMS or INTMC. Admin commands are polled; their completions are
checked for the id and phase expected.

An instance that ends in the probe having seen a stream fault exits with a
code devmgr restarts (not "cannot drive"): a new instance has a new stream.

Waits are bounded by CAP.TO, and by 8 s in the probe (devmgr ends a driver not
ready in 10 s) and 4 s for stop and start together in a running reset (three unanswered pings,
6 s, end one).
A controller slower than that fails; a boot does not hang on it.

### 4.2 I/O

Queue entries 32, fewer if MQES says; `drvq` depth is 16 or one less than the
entries, whichever is smaller. Each slot has a 256-byte piece of the list page,
zeroed past the entries it is given. A command's id is its slot. The data pointers
come from the port segments: PRP1 is the first address; every later page must be
page-aligned and every page but the last must end on a boundary, or the request
is `invalid`. Two pages: PRP2 is the second; more: PRP2 is the slot's list (at
most 31 entries; 128 KiB is the largest request).

The barrier before the SQ tail doorbell (`dsb ishst`, `sfence`) and after
reading a completion's phase (`dmb oshld`, `lfence`) are in one place each.

A completion whose id is not a busy slot, or whose SQ id is not 1, is a device
failure (I10). A non-zero status fails the request with `io`, and says once per
status what it was.

### 4.3 Failure and reset

A request overdue (30 s + 1 s/MiB), a stream fault, CSTS.CFS, or a bad
completion: `drvq` resets. `stop` is CC.EN = 0 and RDY = 0 seen; **only then**
are the requests failed and their buffers given back (I3). A controller that
does not say so ends the driver with its buffers untouched: devmgr stops the
function and keeps the stream frozen until it has (drivers §4.3). `start` is
§4.1 again over the same pages. The gate is not rebuilt, so the namespace id,
its size, its block size and its NGUID and EUI-64 must be what the gate was
built on; any difference ends the driver. The third reset in
a minute ends the driver. All-ones in CSTS ends it at once.

### 4.4 Quiesce, warm boot, death

`quiesce`: CC.SHN = 01 (normal shutdown), wait CSTS.SHST = 10 for at most 1 s,
then CC.EN = 0 and RDY = 0. True if RDY went 0, whether or not SHST did. From
the moment it is asked the driver is stopped for good: nothing is submitted,
expired or reset again, so that a deadline falling due before devmgr ends it
cannot turn the controller back on. What `esp` reported staged or committed was
flushed before it said so (M05-3 §4.1). A panic clears bus mastering (devmgr's quiesce list). The
next kernel starts with the unit aborting; devmgr turns bus mastering on again
when it launches the driver, and §4.1 step 2 disables what was left.

A controller left running by a panic would take its old commands up again at
that moment, each faulting on the new stream, and a stream with 256 faults in a
second is quenched (M04-2 §4.7). So the first instance of a block function in a
boot begins, before its lease and its vectors (a reset clears the MSI-X table),
by **stopping the function** as devmgr does between instances (`pci_function_stop`: a function-level reset, which resets the
controller). A function with no FLR keeps the exposure, and the restart of the
paragraph in §4.1. Network functions are not reset this way: a warm boot keeps
their link.

### 4.5 devmgr: the platform record's first entry

The Sky1 needs relaxed ordering off for the NVMe functions behind its SMMU
(FreeBSD does so; the original did). Config space is read-only to drivers, so
devmgr does it, at every launch (a function reset restores what it found): a table in `lib/devrec`, keyed on the
OEM id and OEM table id of the firmware's MCFG and the PCI class, each entry
with its source, as the kernel's platform table is keyed. One entry:
`CIXTEK`/`SKY1EDK2`, class 01.08.02, clear Enable Relaxed Ordering in the PCI
Express Device Control register. This is F-drivers-11's fix for its first fact;
a data file replaces the table when there is a second board.

### 4.6 What the board's disk needs

M6 left the NVMe ESP `vectraesp` with test-sized files and no record partition.
The OS can grow neither (M05-3 E1; the gate). So, **once, from the host OS**,
which [M7](../M07-board-storage.md) had meant to avoid:

1. a 1 MiB partition of the record's type in the Samsung's free space (no other
   partition touched, decision 36);
2. `vectraesp` re-filled from `vx disk --installed --esp`: every file at the
   capacity of [M05-3 §2](M05-3-esp-update-trial.md) (`boot.efi` 2 MiB, kernel
   6 MiB, `bootfs.img` 88 MiB, the loader's 1 MiB each, node files 64 KiB a
   copy);
3. the record partition written with the two copies that directory holds
   (`record.img`). Without a record that decodes, `esp` serves read-only and
   does not make one.

It is done after session A, which needs none of it: A warm boots the dry image
from M6's base. The step changes both GPT copies, so the region hashes that the
milestone's end is compared with are taken in a dry boot after it.

## 5. Concurrency

One thread, as every driver (drivers §2.4): interrupts, port clients, devmgr's
notices and the deadline timer in one dispatcher. No locks. Shared with the
device: the four queues and the list page, ordered by the barriers of §4.2.
The only blocking waits are the bounded ones of §4.1 and §4.4.

## 6. Limits

| Thing | Bound |
|---|---|
| requests at the device | 16; the rest wait in `drvq` (64) |
| one request | 128 KiB (the port buffer) |
| driver memory of its own | 6 pages: four queues, the list page, and one for Identify |
| GPT reads | 8 more pages, used in the probe only. They stay attached: the driver library gives no page back, and a timed-out read's target must not be reused (I3) |
| GPT read | 32 KiB an array (`SLOT_GPT_TABLE_MAX`), four reads, in probe only |
| writable ranges | 3 |
| resets | 3 a minute |

## 7. Tests

Host (`lib/nvmecore/test_nvme.c`, a model controller behind the hardware interface,
with its own record of what memory the device was told of):

| Invariant | Broken on purpose |
|---|---|
| the gate: nothing but §3.3's commands is ever copied into a queue | every opcode 00h-FFh on each queue; writes one block each side of every range; NLB that wraps; other NSID; reserved bits; dry. The model fails the test on any write outside the ranges |
| the ranges | damaged primary, damaged backup, copies that differ, a table that changes between the two reads, overlap, out of usable, two entries with the GUID, wrong type, no record partition, two record partitions, a record inside the ESP, 4096-byte sectors, an array longer than the limit; a fuzzer over the GPT bytes: no range ever reaches a header, an array or another partition |
| I3 | a controller that will not clear RDY: no completion, no buffer back |
| disable before configure | model starts enabled, and enabling: ASQ written while EN fails the test |
| PRPs | every offset and length up to 128 KiB on scattered segments: the pages named are exactly the request's |
| refusals | a denied write, then a read: the read completes, nothing is reset |
| bad device | completion for an idle slot, a wrong SQ id, CFS, all ones, a status; each ends in a reset or a failed request |

QEMU (arm64 with the SMMU, amd64): the boot disk is QEMU's NVMe model in every
scenario, so update, commit, fallback and the power cuts of M05-3 run over this
driver. A second NVMe disk with foreign partitions is there in all of them.

| Scenario | Shows |
|---|---|
| the gate | a program tries to write the boot disk's GPT, record partition (other blocks) and a foreign partition, and the second disk: `denied`; the images afterwards differ only inside the ESP and the record blocks |
| damaged backup GPT | the disk is read-only, `esp` says so, the system holds a session |
| dry | ranges said with `would write`; the boot disk's image unchanged |
| reset and stray | stall (deadline reset) and a stray DMA on the NVMe stream: the request fails, the disk reads again; `virtio-blk` keeps its own tests on the scratch disk |
| confinement | `net`'s namespace has no `/dev/block` |

Board and a person: M7's sessions. Only the board shows the drives (HMB-less
operation, MDTS, relaxed ordering), the firmware's GPT and FAT, and power cuts.

## 8. Findings answered

F-drivers-16 (scatter/gather, no contiguous pool), -25 (one completion path; a
deadline that resets), -26 (`drvq` and the port kit, no second queue), -11 (the
record's first fact, §4.5). F-platform-09 is closed by §4.6's capacities on the
board's ESP; `update` refuses what does not fit before it writes (M05-3 §3.2).

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | B1: a refusal had no way back through `drvq` | yes | §3.3 "A refused request"; test in §7 |
| 1 | B2: `net` reads `dev/dma`, which its narrowed mount loses | yes | §3.4 |
| 1 | A1: a panic's commands could quench the new stream | no | §4.4 (function stop first), §4.1 (restartable exit) |
| 1 | A2: a reset trusted the gate's namespace | no | §4.3 |
| 1 | A3: a command's shape was not judged | no | §3.3, §4.2 |
| 1 | A4: a deadline could undo `quiesce` | no | §4.4 |
| 1 | A5: depth against a small MQES | no | §4.2 |
| 1 | A6: two record partitions, gate and `esp` disagreed | no | §3.3 step 5 |
| 1 | A7: protective MBR | no | §3.3 step 1 |
| 1 | A8: the host step and the HLD; the hash baseline | no | M7's page; §4.6 |
| 1 | A9: flush wording, reset budget, GPT pages | no | §4.4, §4.1, §6 |
| 1 | A10: a cloned disk | no | §1 |
| 2 | B1, B2 and A1-A10 closed; nothing blocking | | |
| 2 | N1: where the first stop goes, and the platform record after it | no | §4.4, §4.5 |
| 2 | N2: M7's page still described the old session A | no | M7's page |
| 2 | N3: `dma` among the devices' names | no | §3.4 |
| 2 | N4: the GPT pages are never detached | no | §6 |

**Code review** (2027-01-01, one Fable reviewer, before the first commit of the
driver): nothing blocking; five findings, each answered in the code. A probe's
read that did not come back now fails the probe, to be tried again; the waits of
a bring-up end at one deadline by the clock; a reset refuses queues of another
length; the debug `stray` acts only behind a unit; a dry disk refuses a flush.
