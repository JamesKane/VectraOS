# LLD M04-2: Streams, SMMUv3 and take-over

Milestone: [M4](../M04-drivers-isolation.md). Reviewer: Fable, because it is
the DMA isolation boundary.
Status: accepted (round 3).

## 1. Scope

The `Stream` object, the IOMMU backend seam, the SMMUv3 backend, the state a
unit is found in and left in, and the host model that tests them. Takes in
M06-2. Design: [kernel §3.7](../../design/kernel.md), [drivers §3.4](../../design/drivers.md).

Not here: leases, windows, lines and the ITS driver (M04-1; §4.9 states what
this design needs of them), devmgr's sequences (M04-3), VT-d and AMD-Vi.

Register and structure encodings are those of Arm IHI 0070 (SMMUv3) and are
checked against it when coded. No GPL source is read.

**Built later** (owner, 2026-12-31): each with the milestone that can run it.
M4 brought a unit up only from off. M5 adds adoption, and with it the part of
reserved streams that adoption and §4.8 need. A unit found enabled that is not
adopted is still refused as §4.1 says.

| Part | Milestone |
|---|---|
| adopt, kept memory, BootInfo's kept ranges, the warm-boot rows of §4.8 (D2, D3, D8) | M5, built |
| reserved streams and ranges: IORT RMR, reserved domains, claim and release, quench to reserved, `R` = 0 | M5, built: adoption has nothing to do without them |
| take over (§4.1), with a pending command error | M6, with the board |
| masking an event interrupt that storms with an empty queue (§4.7) | M6: only the board is reported to |
| of reserved streams, on hardware: firmware's own RMR nodes and their memory types; a unit that is not coherent; a display scanning through bring-up, warm boot and adoption | M6, with the board: QEMU's IORT has no reserved range |
| a deferred unit, its supply off (§4.1) | M10, with the display unit |

A unit the IORT gives a reserved range that cannot be read or mapped (more
than 32 ranges or ids, or past 2^39) is not touched: its devices keep what
firmware set up, and streams behind it are Unsupported.

### 1.1 Changes to the design pages

Made in the change that accepts this LLD.

| # | Change | Why |
|---|---|---|
| D1 | A device-write attach needs MAP_READ and MAP_WRITE | Stage 1 has no write-only page: a device given write can read |
| D2 | Warm boot and panic leave a unit with no reserved stream **disabled and aborting** (`GBPA.ABORT`), not enabled | An enabled unit reads tables and writes events in memory the next kernel reuses |
| D3 | A unit with reserved streams keeps its tables in **kept memory**, named in BootInfo, and the next kernel adopts them | The same, where aborting everything would fault a scanning display |
| D4 | `window_create` refuses every IOMMU unit's registers and every interrupt controller and ITS frame | Else the lease root's holder can grant them |
| D5 | An unconfined Stream that ends other than by `destroy` keeps its pages for ever | Nothing else stops the device (I3) |
| D6 | `info` (4) on a Stream: a = flags (1 confined, 2 coherent), b = unit number, or all ones | `unconfined` must be visible (decision 27) |
| D7 | M01-1 row 80 says what D1 and §4.4 say; `stream_attach` output is undefined unless `OK` | Segments are written a step at a time |
| D8 | BootInfo (platform §3.3) names the kept ranges; a memory kind for them; its stamp changes | D3 |
| D9 | New operation 92, `stream_exclude` (lease, segment, `vx_range[count]`, count ≤ 32): the bus address windows of a PCI segment's host bridges. Needs MANAGE on the root lease | A DMA address inside a bridge window never reaches the unit |
| D10 | `stream_detach` (81) is (stream, address, pages): the device address attach returned | The same range may be attached twice |
| D11 | M01-1 §4 lists `stream_create`, `stream_attach`, `stream_detach` and `destroy` as operations that may wait | §4.5 |

## 2. Types and ownership

| Object | Holds | Owner and life |
|---|---|---|
| `iommu_unit` | registers, stream table, queues, ASID map, sid → stream (weak), reserved list, pending list, state | the kernel; made from the IORT, never freed. At most 8 |
| `stream` | identity, unit or none, sids (≤ 8), domain, reach, records, fault ring and counters, signal bindings, state | a kernel object, payer is the creator's budget. Ends by `destroy`, last handle, or its lease |
| `domain` (translating) | root table, table pages, context descriptor, ASID, address tree | part of its stream |
| `attachment` | memory (a ref), offset, pages, pages mapped, direction, device address, state, `seq`, references | a record of its stream. Pins each frame. **It owns its own completion** (§4.4) |
| reserved domain | one per reserved sid: identity maps of its ranges only | the unit; made at bring-up, rebuilt at adopt, never freed |

**Who pays.** The stream object, its root table and its descriptor are charged
to the creator. Records and the table pages attach makes are charged to the
account of the domain that makes the stream's first attach: the driver pays for
what it can make the kernel allocate, not devmgr. A second instance gets a new
stream, so one stream has one payer. An account has no reference count and is
freed once it is dead with nothing charged, so binding the payer takes a
**standing charge** of 64 bytes on it, under the stream lock, given back only
when the stream is `dead`. An attach on a stream whose payer's domain has ended
is Budget. Outstanding charges of a dead domain are carried by its ancestors.

Unit state: `absent`, `up`, `refused`, `wedged`. Stream state: `live`,
`ending`, `dead`, `orphaned` (ended, pages still pinned). State only rises.

An identity (a requester id, or a named component with all its sids) has at
most one stream that is not `dead`. `orphaned` counts: its identity stays Busy.

A stream is **translating** (its identity is routed to an `up` unit) or
**unconfined** (no unit in front, per the IORT, or no IORT). An identity routed
to a unit that is not `up` gets neither: `stream_create` fails.

devmgr creates each stream from its own lease, not from the instance's, and
gives the driver a handle **without DESTROY**.

## 3. Interfaces

Operations 79-84, 86 as [M01-1](M01-1-kernel-abi.md) has them, with D1, D6,
D9 and D10.

| Operation | Statuses beyond handle, rights and Invalid |
|---|---|
| `stream_create` | NoRights (identity not in the lease), Busy (not free), Unsupported (unit not `up`; a PCI requester whose segment has had no `stream_exclude`), Limit (ASIDs), Budget, NoMemory |
| `stream_attach` | Invalid (range outside the size, hole in paged memory, a fixed memory, direction 0, an unconfined stream and a frame outside the reach), Budget, NoMemory, Revoked, Canceled |
| `stream_detach` | Invalid (no record at that address with that many pages), TimedOut (unit wedged: the pages stay pinned), Revoked, Canceled |
| `stream_reach` | Busy (anything attached), Invalid (nothing left after the unit's width and exclusions) |
| `stream_exclude` | Busy (a stream on the segment exists, or it was called before), Invalid |

Attach is all or nothing. It returns segments in order; a translating stream
returns one segment. A page being evicted or cleaned makes attach wait, as a
map does ([M01-3 §2.2](M01-3-memory.md)). Any memory but a fixed one may be
attached; uncached memory is mapped non-cacheable for the device.

**Reach** is the set of device addresses a stream may use: one range,
narrowed only. Translating, it bounds what the kernel chooses, and never
removes a reserved range. Unconfined, it bounds the physical addresses: attach
refuses a frame outside it, and contiguous memory made for the stream is taken
inside it.

`vx_stream_fault.kind`: 1 translation, 2 permission, 3 address size, 4 access,
5 bad configuration, 6 quenched.

`thread_cancel` of a waiting attach or detach returns Canceled to the caller.
The record still completes (§4.4): a canceled attach detaches what it did, a
canceled detach goes on. `destroy` and `stream_create` are not canceled.

### 3.1 The backend seam

`kernel/base/iommu.c` has the Stream semantics. `kernel/base/smmu3.c` is the
SMMUv3 backend: portable C, reaching registers through two `Machine` calls
(read and write at a unit) and memory through `machine_phys`, so the host tests
compile the code that ships.

| Call | Does | May wait |
|---|---|---|
| `unit_start(unit, found)` | bring up, take over or adopt (§4.1) | yes, at boot |
| `domain_new / domain_free` | root table, ASID | no |
| `map(domain, iova, pa[], n, access)` | n ≤ 64 entries, visible to the unit on return | no |
| `reserve(unit, n)` | holds n command queue slots, or says full | no |
| `unmap(domain, iova, n)` | clears entries, queues the invalidation into reserved slots | no |
| `set(unit, sid, domain \| abort \| reserved)` | rewrites the entry, queues the invalidation into reserved slots | no |
| `flush(unit) → seq`, `flushed(unit, seq)` | queue a sync; has it completed | no |
| `drain(unit, max)` | fault events | no |
| `stop(unit)` | §4.8, no locks, no memory allocated | bounded polls |

**As built (M4):** the seam has `prepare(unit, sid)`, called with no lock
before a sid is first set, so that a second-level stream table is allocated
outside the unit lock. `drain` is the backend's interrupt entry, which the
kernel calls from the unit's wired lines, or every 10 ms for a unit with none.
`stop` comes with the panic path. A unit described but not driven is kept as
down, so that nothing behind it is called unconfined; an IORT not read in full
does the same for every identity not otherwise routed. `CR2.RECINVSID` stays
clear: an id nobody claims aborts in silence, as its entry would, since nothing
could quench it. An SMMUv1 or v2 node is a unit that is not driven.

The doorbell is told to the Stream core once (`iommu_set_doorbell`) and mapped
through `map` into each new translation; the seam's flags gained a Device one.

VT-d and AMD-Vi fit: a per-device table (`set`), domain page tables (`map`), an
invalidation queue with a completion wait (`flush`), a fault log (`drain`).

Slots are reserved **before** a table is touched, so an invalidation that is
owed can always be queued.

## 4. Behaviour

### 4.1 State found at entry

The boot stage passes the IORT. For each SMMUv3 node the kernel reads the ID
registers, `CR0` and `GBPA` before writing anything.

**Refused** unless: stage 1; AArch64 tables; 4 KiB granule; little-endian
tables (`TTENDIAN`); `STALL_MODEL` other than forced stall; neither
`TABLES_PRESET` nor `QUEUES_PRESET`; `OAS` covers the highest RAM address, the
ITS and the reserved ranges, all of which are below 2^39 where they are to be
identity-mapped; `SIDSIZE` covers the highest sid the IORT routes to it. Queue
sizes are clamped to `CMDQS` and `EVENTQS`.

A refused unit that is disabled and has no reserved range is left with `GBPA`
abort, as is one that misses a bring-up poll. One that firmware left enabled,
that may not be taken over and that has a reserved range is not touched.
`[changed: M6]` One left enabled with **no** reserved range that is refused, or
fails its start, is set aborting and then disabled: its tables and queues may be
in memory the kernel allocates. Each is reported.

| Found | Also | Action |
|---|---|---|
| `SMMUEN` 0 | | bring up (reusing kept ranges that BootInfo names for it) |
| `SMMUEN` 1 | BootInfo's kept record names the unit and passes the checks below | adopt |
| `SMMUEN` 1 | platform record allows take-over and the IORT gives it no reserved range | take over |
| `SMMUEN` 1 | otherwise | refuse |

A unit the platform record marks **deferred** (its supply may be off) is not
read: it stays `absent`, `stream_create` behind it is Unsupported, and the
milestone that powers it (M10, the display unit) adds what starts it. Cutting
an `up` unit's supply is not supported in v1.

**Take over:** `GBPA` := abort (write with `UPDATE`, poll it clear); `CR0` := 0,
poll `CR0ACK`; then bring up. No write to the old tables or queues.

**Bring up** (every step polls with a 100 ms bound):

1. `CR0` := 0, poll `CR0ACK`; `IRQ_CTRL` := 0, poll; if no reserved range,
   `GBPA` := abort.
2. `GERRORN` := `GERROR`, so that no old error stays active.
3. Allocate queues and stream table, each aligned to its size. Two-level where
   `ST_LEVEL` allows (split 8), else linear. The table covers the highest sid
   the IORT routes to the unit, **named components included**.
4. For each reserved sid, build its reserved domain and point its entry at it.
5. `CR1`, `CR2` (`PTM`, `RECINVSID`); `STRTAB_BASE`, `STRTAB_BASE_CFG`; queue
   bases; `CMDQ_PROD`, `CMDQ_CONS`, `EVENTQ_PROD`, `EVENTQ_CONS` := 0.
6. `CR0.CMDQEN`; `CMD_CFGI_ALL`, `CMD_TLBI_NSNH_ALL`, `CMD_SYNC`, wait.
7. `CR0.EVENTQEN`; interrupts (wired GSIVs; a unit with none is polled every
   10 ms); then `SMMUEN`, with `ATSCHK` in the same write where `IDR0.ATS`.

A unit found off with `GBPA` bypassing keeps its devices running until step 7,
at which reserved streams reach their ranges through identity maps and every
other stream aborts. There is no instant at which a reserved stream aborts.

**Adopt** (D3). The tables are a dead kernel's and are **not trusted**:

1. `STRTAB_BASE` and `STRTAB_BASE_CFG` must equal the kept header's, whose
   CRC-32C (over the header alone) holds; every first-level descriptor must
   **equal** the value computed from the header's layout (the k-th
   preallocated second-level table, full span). Else refuse.
2. `CR0.CMDQEN`, `EVENTQEN` := 0; `GERRORN` := `GERROR`; new queues, indices
   zeroed; `CMDQEN`.
3. Build fresh reserved domains and descriptors from **this** boot's IORT in
   the kept bank not in use. There are two banks, with fixed ASIDs 1-32 and
   33-64; streams take ASIDs from 65.
4. **Invalidate the header**, then rewrite **every** entry to its whole
   expected value. A reserved sid whose
   words 1-7 already match gets the new descriptor by the word-0 store;
   anything else goes through abort (§4.2). Every other sid is abort.
5. `CFGI_ALL`, `TLBI_NSNH_ALL`, `SYNC`, wait. Only now is the old bank free:
   write the header valid, naming the new bank, and set `EVENTQEN`.

A death during steps 1-3 leaves the old header and its live bank untouched. A
death during step 4 leaves no adoptable record, and the unit is refused until a
reset. A reserved sid whose words 1-7 did not match faults once as it goes
through abort: the one exception to reserved streams never aborting, and only
for a corrupt entry. A first bring-up writes the header last.

Units not deferred are started before `userboot`.

**As built (M6):**

- The platform record is `kernel/core/arm64/platform.h`, keyed on the IORT's OEM
  id and OEM table id. A range the IORT names and the kernel ignores still
  counts as a reserved range.
- Firmware's boot services memory is free memory to the kernel (the boot
  stage's map), so nothing keeps what a unit found enabled reads and writes.
  Between the kernel's first allocation and the take-over only firmware having
  stopped DMA protects it (§4.9). The kernel logs where the unit's table and
  queues are, and what the map says of each.
- A unit that will not take `GBPA` abort is not disabled, and one that will not
  stop makes a warm boot a full reset.
- A debug kernel given `test.takeover` enables each unit itself first, every id
  bypassing and a command error pending, and takes it over.
- The storm bound of §4.7: the lines are masked after 100 interrupts in a row
  with nothing to read, or more than 1000 in a second, and stay masked; the unit
  is polled from then on.

**As built (M5):**

- Overlapping ranges are not merged. Identity maps of the same page agree, and
  the address search steps over each range. A range's memory type is the RMR's;
  RMR flags say nothing of direction, so the device reads and writes it.
- Adoption does not write `CR1` or `CR2`, which are guarded while the unit is
  enabled and hold what the same code wrote. It gives up, before writing
  anything, on a header, record, register or first level that fails a check.
- A debug kernel takes `test.rmr=<sid>,...` on its command line and gives each
  id a 64 KiB range at 1 MiB, where QEMU has no memory. It is held to the same
  rules as firmware's ranges, and a release kernel does not have it.

### 4.2 Stream table entries

Every entry the kernel writes has `V` = 1. An entry is **abort** (`Config`
0b000: no fault event), **reserved** or **claimed** (both `Config` 0b101,
stage 1 only, differing only in the context descriptor pointer). All fields
outside the first word are written identically for reserved and claimed:
`SHCFG` = use incoming (0b01); where `ATTR_PERMS_OVR`, `INSTCFG` = data and
`PRIVCFG` = unprivileged, else use incoming; other attributes use incoming;
`EATS` = 0, `S1CDMax` = 0, `STRW` = EL1, `MEV` = 1, `S1STALLD` = 1 where
`STALL_MODEL` allows it.

| Change | How |
|---|---|
| abort → stage 1 | write words 1-7; `CFGI_STE`, `SYNC`, wait; store word 0; `CFGI_STE`, `SYNC` |
| reserved ↔ claimed | store word 0 (64-bit, single copy); `CFGI_STE`, `CFGI_CD_ALL`, `SYNC` |
| stage 1 → abort | store word 0; `CFGI_STE`, `CFGI_CD_ALL`, `SYNC` |

So a live stream never meets an invalid or half-written entry. A second-level
table is filled with abort entries and made visible to the unit before its
first-level descriptor is written, then `CFGI_ALL`.

The context descriptor, complete before any entry points at it and unchanged
while one does:

| Field | Value |
|---|---|
| `V`, `AA64` | 1 |
| `T0SZ`, `TG0`, `EPD1` | 25 (39-bit input), 4 KiB, 1 |
| `IRGN0`, `ORGN0`, `SH0` | write-back inner-shareable if the unit walks coherently, else non-cacheable |
| `IPS` | the unit's `OAS`, at most 48 bits |
| `TTB0` | the root table |
| `MAIR` | 0 normal write-back, 1 normal non-cacheable, 2 Device-nGnRE |
| `A`, `S`, `ASET` | 1, 0, 1 |
| `R` | 1; **0 in a reserved domain**, which nothing can quench |
| `ASID` | its own |

### 4.3 Addresses and mappings

- Device addresses are the kernel's: first fit in the reach, never below 1 MiB,
  never overlapping a reserved range, the doorbell or an excluded window. A
  guard page follows each attachment. An attach whose frames lie above the
  unit's output size is Invalid.
- **Excluded windows** (D9): a peer-to-peer address never reaches the unit, so
  devmgr declares each segment's host bridge windows, from their `_CRS`, before
  the first stream on it. The kernel refuses a PCI stream on an undeclared
  segment, translating or unconfined; an empty list is a declaration (amd64).
  "The root lease" is the one object `lease_root` returns. One declaration a
  segment for the life of the boot: a window that appears later cannot be
  declared, which v1 accepts.
- Leaf entries: valid, AF, `AP[1]` = 1, `AP[2]` = 1 for read-only, PXN, UXN, nG,
  normal memory by the stream's coherence, Device only for the doorbell.
- Every domain of a unit maps the ITS `GITS_TRANSLATER` page at its physical
  address. The ITS DeviceID, not the mapping, isolates vectors.
- **Reserved ranges**, from the IORT RMR nodes: overlaps merged; empty,
  wrapping, or covering memory the kernel allocates ones ignored and reported
  (the boot stage's map must show them reserved). Read, write and memory type
  as the RMR's flags say. A claimed stream's domain has the ranges of **all**
  its sids mapped before any entry points at it.
- Invalid to valid needs no invalidation. Table pages are freed only with the
  domain.

### 4.4 Attach and detach

A record's state is `filling`, `attached`, `detaching`, `finishing`; then it
is gone. The record, not a thread, owns what remains to be done, and it is
always on exactly one list that a job or a caller will visit:

| State | List | Who moves it on |
|---|---|---|
| `filling` | the stream's records | the attaching call |
| `attached` | the stream's records | a detach, or stream end |
| `detaching`, not yet unmapped | the stream's `unwinding` list (stream lock) | the stream's job: `reserve`, `unmap`, `flush`; again later on a full queue |
| `detaching`, with a `seq` | the unit's pending list (unit lock) | the unit's job, once `flushed(seq)` |
| `finishing` | none; counted in the stream | whoever set it |

The unit's job takes a record off the pending list under the unit lock, marks
it `finishing` and takes a pin on its stream, drops the unit lock, then takes
the stream lock to unpin, drop the memory ref, free the address range and take
the record out. **Stream end skips `finishing` records** and waits for their
count to reach zero before it frees anything, so no record is finished twice
and no domain is freed under a job. A record is reference-counted: its list
holds one reference and a caller waiting for it holds one, so it is never freed
under a waiter.

The job, not a waiting thread, watches the 1 s deadline. A wedged unit's
pending records move to an orphan list and are not looked at again.

Attach:

1. Under the stream lock check `live`, reserve the address range and a record
   in `filling`.
2. 64 pages a step: pin that step's part of the output array; under the memory
   lock check the range within size, take each page (anonymous pages are filled
   and charged; a paged hole fails; a busy slot waits), `frame_pin`; then
   `map`, count the pages in the record; write the segments. For a device write, as a writable map does: a
   paged slot is marked `SLOT_DIRTY`, and the frame's `published` mark is
   cleared.
3. The record becomes `attached`.

A wait, for a busy page or a full queue, holds no lock; the record stays
`filling` and the call stays counted in flight, so stream end waits for it. A
woken call that finds the stream `ending` unwinds.

Any failure, a cancel, or the thread's end moves the record to `detaching` on
the `unwinding` list and queues the stream's job. The abort hook
(`thread_release_op`) does only that and drops the call's in-flight count; it
never waits and never unpins.

A record holds a ref on its memory and makes shrink Busy. The pager's evict
and dirty skip pinned frames. A fixed memory is refused: its pages are not all
frames.

Detach: (1) find the record by address, `attached` → `detaching`;
(2) `reserve`, `unmap` (by address up to 32 pages, else by ASID), 64 pages a
step; `flush → seq`; onto the pending list; (3) the caller waits for the record
to leave, and the job does the rest. The address and the frames are not reused
before the sync. A caller that dies or is canceled while waiting for queue
slots, between steps 1 and 2, leaves the record on the `unwinding` list by the
abort hook.

Unconfined: the same records and pins, the segments are physical, there is no
`map`, and a record in `detaching` is finished at once: the caller's detach is
its statement that the device no longer uses those addresses, which the kernel
cannot check (decision 27).

### 4.5 Waiting on a unit

No core spins for a unit with interrupts masked beyond 10 µs. A waiting
operation saves its referenced record, or its stream, in `thread->op`, sleeps
100 µs and is reissued, as other long operations are. Jobs and destructors return
`JOB_AGAIN`. A full command queue is waited for the same way, before any table
is written. `flushed()` reads `GERROR` itself, so a command error is met
whether or not its interrupt arrives.

A sync not complete **1 s** after submission wedges the unit: state `wedged`,
`GBPA` := abort and `CR0.SMMUEN` := 0 are tried; no new streams; every
unconfirmed record stays pinned and its stream is `orphaned` when it ends. It
does not recover.

A command error (`GERROR.CMDQ_ERR`): replace the command at `CONS` with a
`SYNC`, acknowledge through `GERRORN`, then queue `CFGI_ALL`,
`TLBI_NSNH_ALL`, `SYNC`. **No sync queued before the error counts as complete
until this one has**: the command replaced may have been an invalidation.
`EVENTQ_ABT_ERR` and MSI abort bits are acknowledged and counted. `SFM_ERR`
wedges the unit.

**As built (M4):** a waiting call is reissued at once, without the 100 µs
sleep: the kernel has no sleep that resumes a call. The thread is preemptible
between tries, and only a wedging unit keeps it trying for long.
A destructor returns `JOB_AGAIN` only for the unit. Waiting for an attach in
flight or for the stream job it parks, and the last of them queues it again:
the work queues are per core, and what it waits for may be behind it.

### 4.6 End, freeze and release

Freeze is not an operation: a dead driver's stream stays `live` with its
records, held by devmgr's handle. Release is the stream's end.

| Step | Translating | Unconfined |
|---|---|---|
| 1 | `ending`: new calls Revoked; wait for calls in flight and `finishing` records | same |
| 2 | each sid: `set(reserved)` for a reserved one, else `set(abort)` | by `destroy`: go to 4. Otherwise: `orphaned`, stop |
| 3 | `TLBI_NH_ASID`, `flush`, wait | |
| 4 | finish every record, free tables and ASID, `dead` | finish every record, `dead` |

`destroy` on an unconfined stream is its holder's statement that the device is
stopped by a confirmed reset or power cut (D5).

### 4.7 Faults

The event interrupt drains at most 64 events and requeues. An event is
attributed by sid, counted per stream, and recorded in a ring of 16 per stream
(`stream_faults`); ring and counters are under the unit lock. Raising the bound
signals and quenching are work items run outside it: they take the stream lock
and do nothing if the stream is no longer `live`. Unknown sids are counted per
unit and logged once a second at most.

A stream that faults 256 times in one second is **quenched**: each sid is set
to reserved if it has a reserved domain, else abort, a fault of kind `quenched`
is recorded, and it stays so until it ends. Only that device stops, and a
scanning display keeps its framebuffer. Overflow is acknowledged (`OVACKFLG`) and counted.
An event interrupt that fires 100 times running with an empty queue, or more
than 1000 times in a second, is masked and the queue polled every 100 ms (the
board's reported storm).

### 4.8 Panic and warm boot

**Warm boot is refused** (Busy), by the kernel, while any stream is `orphaned`,
any unconfined stream is not `dead`, or any unit is `wedged` without having
acknowledged `SMMUEN` = 0 and `GBPA` abort: each means pages the next kernel
would hand out while a device can still reach them. devmgr ends its streams
first ([drivers §4.5](../../design/drivers.md)). A translating stream on an
`up` unit does not block it: the rows below cut it off. So that nothing slips
in behind the check, the kernel first latches, under each unit's lock and the
unconfined streams' list lock, that a warm boot is under way (`stream_create`
and attach are then Busy), then checks, and clears the latch if it refuses.

A panic cannot refuse. A trial or unconfirmed boot resets (kernel §4.5),
which stops devices; a panic that would warm-boot a held base under the same
conditions resets instead.

After the quiesce list and PCI bus mastering off, for each unit not `absent` or
`refused`, with no locks (other cores are stopped). Queue indices are read from
the registers, not the kernel's copies, and `CMDQ_ERR` acknowledged first.

| Unit | Left as |
|---|---|
| no reserved stream, or `wedged` | `GBPA` abort; `CR0` := 0; `IRQ_CTRL` := 0. It reads and writes no memory |
| `up` with reserved streams | claimed reserved sids back to reserved domains, claimed others abort (only the entries in the unit's sid → stream map, each cleaned if not coherent), `CFGI_ALL`, `SYNC`; `EVENTQEN`, `CMDQEN`, `IRQ_CTRL` := 0; `SMMUEN` stays. Its tables are kept memory |

A unit whose sync misses its bound gets the first row, and its kept header is
destroyed so that nothing adopts it. **If any unit then fails to acknowledge
`SMMUEN` = 0 with `GBPA` abort**, or the other row's queue and interrupt
disables, the kernel does a full reset instead of the warm jump.

**Kept memory** (D3) is made at a unit's first bring-up, for a unit with
reserved streams: stream table (all second-level tables preallocated), two
banks of reserved domains and descriptors, and a header (magic, unit base,
`STRTAB_BASE`, `STRTAB_BASE_CFG`, range bounds, bank in use, CRC-32C), each
part aligned to its size. BootInfo names the ranges (D8); the next kernel never
allocates them, so warm boot staging and relocation cannot write them. A unit
that is **refused but still enabled** may be walking them: its kept ranges are
never allocated either, and every later warm boot passes them on.

**As built (M5):** kept memory is four spans a unit: a header page, the first
level (or a linear table), the second level, and the two banks. Each is one
allocation of at most 4 MiB, so a unit with more than 16 bits of stream id is
refused. BootInfo carries every record it was given or that was made, whether
or not the unit was adopted, and the map's `KEPT` ranges stay KEPT with or
without a record. A wedged unit's header is destroyed, as a late one's is. A
unit found off whose record has the right shape is brought up in the same
memory. A unit whose start failed and that would not be stopped makes a warm
boot a full reset: what it uses is in no record. The message address registers
are zeroed before any interrupt is enabled. An IORT in which an RMR node may
have been missed leaves every unit as it is.

M04-1 must treat the GIC's LPI pending and property tables the same way:
`GICR_CTLR.EnableLPIs` may not be clearable, so the redistributors go on using
them after a warm boot.

### 4.9 Order against bus mastering, and what others must do

| Who | Must |
|---|---|
| devmgr | `stream_exclude` for each segment; then per function: reset and bus master off, `stream_create`, bus master on; end only per [drivers §4.3](../../design/drivers.md) |
| devmgr | disable ATS; enable ACS peer-to-peer redirect on every port that has it. Functions that can reach each other without crossing the unit (no ACS, or behind a PCIe-to-PCI bridge) go to one driver or none |
| M04-1 | `window_create` refusals (D4); the ITS maps each DeviceID from the IORT's sid mapping, so a device raises only its own vectors |
| M5 | warm boot carries the kept ranges |

The kernel does not depend on bus mastering for confinement: a translating
identity nobody has claimed aborts, and a claimed one starts with an empty
domain.

Between firmware's exit and §4.1 a bus master firmware left on can still write
memory. VectraOS relies on firmware stopping DMA at ExitBootServices there.

## 5. Concurrency

Order: stream (35) → memory (40) → unit (45) → frame table (leaf), the ranks
`lock.h` has. The unit lock covers the stream table, the command queue's
producer and the ASID map, and is never held across a wait, a user access or a
signal. A stream's domain tables are under the stream lock; `map` and `unmap`
take no unit lock except to queue commands. The pending list is under the unit
lock.

Calls in flight are counted in the stream; end waits for zero (§4.6). Two calls
on one record: the record's state decides, the loser gets Invalid. The job and
end meet the same way: whoever takes a record off the pending list finishes
it.

| Ordering | Protects |
|---|---|
| table entry writes, then `dsb ishst` (coherent) or clean to PoC and `dsb sy` | the unit walking a new mapping |
| command written (cleaned if not coherent), `dsb`, then `CMDQ_PROD` | the unit reading a stale slot (seen on the board) |
| `CMDQ_CONS` read, then `dsb`, then unpin | a page freed before the sync completed |
| `EVENTQ_PROD` read, barrier, (invalidate if not coherent), event read | a half-written event |

A sync covers every command queued before it, from any stream, so waiting for
one's own `seq` is enough. `seq` is a 64-bit software count; hardware indices
with their wrap bits are converted under the unit lock.

## 6. Limits

| Thing | Bound |
|---|---|
| units; sids per stream; reserved ranges; excluded windows a segment | 8; 8; 32; 32 |
| pages per attach; per step | 512; 64 |
| command queue; event queue | 256 entries; 128 entries |
| fault records per stream; events per interrupt | 16; 64 |
| kernel spin for a unit; sync deadline; register ack | 10 µs; 1 s; 100 ms |
| input addresses | 39 bits |
| ASIDs | the unit's, from 65 for streams; exhaustion is Limit |

Records and table pages are charged as §2 says, with no fixed record cap.
Contiguous memory comes from a boot-time pool (command line, default 16 MiB;
the platform record sets the board's).

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| no frame is free while a device can reach it | a host model of the unit that walks the real tables, with its own TLB, after every step; random attach, detach, end, resize, evict, lease end |
| no entry of a live stream is invalid or torn | the model checks the table after every store it is shown |
| completion means completion | a model that delays `CONS`, never answers (wedge), or errors a command |
| reserved streams never abort | bring-up, claim, release, panic and adopt with a model master reading its range between every register write |
| found state | each row of §4.1; a pending `CMDQ_ERR` at take-over; a kept header with a bad CRC; a valid header over a corrupt entry or first-level descriptor |
| a record completes without its thread | kill and cancel mid-attach and mid-detach; command queue full during detach |
| warm boot refuses | an orphaned stream; a live unconfined stream; a wedged unit |
| nothing is handed an excluded address | attach until the reach would cross a window |
| the payer outlives nothing | the first attacher exits, then another domain attaches |
| a record is finished once | the unit's job and stream end race for one record; a waiter's record finished while it sleeps |
| adopt survives its own death | die between adopt steps 4 and 5, then boot again |
| a silent unit does not cross a warm boot | a unit that never acknowledges during `stop` |
| warm boot leaves no unit using memory | after `stop`, the model faults the test on any access outside kept memory |
| a stream sees only its own | two streams, one reads the other's address |
| quench, overflow, storm | a model master that faults for ever, on a claimed reserved stream too |

QEMU arm64 `iommu=smmuv3`: a virtio-blk request aimed at an unattached address
(translation fault) and a write to a read-only attach (permission fault), each
reported, with the other device still working. amd64: the same drivers,
`unconfined`. The host model is also run under the existing model checker for
the end, detach and in-flight-call interleavings.

**As built (M5):** the model has masters that read their reserved ranges after
every register write and command, and a fence that fails any table read outside
kept memory after a stop (`kernel/base/test_smmu3.c`). QEMU arm64 runs a warm
boot and the remote loop with reserved ranges given by `test.rmr` to the scratch
disk and the network card: the unit is adopted once and twice, and both drivers
claim their streams again.

Needs the board and a person (M6): take-over of the firmware-enabled PCIe unit,
non-coherent behaviour, whether the storm occurs. The display unit is M10's.

## 8. Findings answered

F-kernel-02, F-drivers-01: §2-§4. F-drivers-04: §2, §4.6 (the kernel's half).
F-drivers-05 and F-platform-17: §4.8 (the units' half; the quiesce list is
M04-1's). F-drivers-39: attachments charged, no fixed cap.

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1 adopt trusts old tables | yes | registers checked, reserved domains rebuilt in a second bank, every entry rewritten, fixed ASIDs, CRC scope stated (§4.1) |
| 1 | 2 a dead thread's record | yes | the record owns completion; pending list and job (§4.4) |
| 1 | 3 warm boot drops pins | yes | the kernel refuses; panic resets; wedged units get row 1 (§4.8) |
| 1 | 4 addresses in bridge windows | yes | `stream_exclude`, fail-closed (D9, §4.3) |
| 1 | 5 queue left dead | yes | `GERRORN`, indices, `STRTAB_BASE_CFG`; `flushed` reads `GERROR` (§4.1, §4.5) |
| 1 | 6 feature gate, descriptor | yes | both completed (§4.1, §4.2) |
| 1 | 7 quench kills scan-out | yes | quench to reserved; reserved descriptors `R` = 0 (§4.2, §4.7) |
| 1 | 8 unconfined ignores reach | yes | attach refuses; reach and contiguous defined (§3) |
| 1 | 9, 10, 11 reserved in claimed; dirty; fixed memory | no | taken (§4.3, §4.4); a range above 2^39 refuses the unit |
| 1 | 12 ABI mismatches | no | statuses, `info` encoding, fault kinds, cancel, D7, D8, D11; attach waits on busy pages as M01-3 says |
| 1 | 13 detach ambiguous | no | by device address (D10) |
| 1 | 14, 15, 16 refused units; stop path; queue slots | no | taken (§4.1, §4.8, §3.1) |
| 1 | 17, 18 entry fields; alignment | no | taken (§4.2, §4.1, §4.8) |
| 1 | 19 driver-triggered charges | no | charged to the first attacher's account (§2) |
| 1 | 20 powered-off unit | no | deferred units; no supply cut in v1 (§4.1) |
| 1 | 21, 22, 23, 24, 25 | no | error bits (§4.5); unit lock and work items (§4.7); pin per step (§4.4); `CFGI_CD_ALL` added (§4.2); tests (§7) |
| 2 | R2-1 payer pointer dangles | yes | standing charge; who pays at create; dead payer is Budget (§2) |
| 2 | R2-2 record completion holes | yes | `unwinding` list and stream job; `finishing` state; references; job owns the deadline; orphan list (§4.4-§4.6) |
| 2 | R2-3 adopt not crash-safe | yes | header invalid across step 4; first-level descriptors compared exactly (§4.1) |
| 2 | R2-4 silent unit at warm boot | yes | full reset (§4.8) |
| 2 | R2-5 to R2-10 | no | latch before the check; D7 output; exclude details, not a waiting operation; waits hold no lock; the one abort exception; tests |
| 3 | R2-1 to R2-4 closed; no blocking finding open | | accepted |
| 3 | A1 kept ranges of a refused unit; A2 caller dies before unmap | no | taken (§4.8, §4.4) |
