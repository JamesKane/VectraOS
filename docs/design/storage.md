# Storage: design

Scope of this document: the clean design for the rewrite. `[changed: F-storage-NN]` marks a departure from the Swift original; see `docs/extraction/findings/storage.md`.
Evidence tags: **(code)** read in the original; **(inf)** inferred or proposed, not run; **unverified** not checked. Nothing was built or run. Paths are relative to the original tree.
No compatibility with the original on disk, wire or source. FAT32, GPT and UEFI rules bind.

---

## 1. Purpose and scope

### 1.1 Components

| Component | Job | Original |
|---|---|---|
| `taisce` library | the native filesystem: CoW B+trees, snapshots, attributes, queries, send/receive; no OS dependencies (runs on a block device interface, hosted tests included) | `fs/taisce/lib` |
| `fs` service | serves one Taisce volume: files, attributes, queries, mapping, sync, snapshots, streams | `services/fs` |
| `keyd` (new) | unlocks an encrypted volume and hands `fs` the key | inside `fs` in the original |
| `fatfs` service | FAT32 partitions (ESP, removable sticks) | `services/fatfs`, `fs/fat32` |
| `bootfs` service | read-only tree over the boot image | `services/bootfs` |
| `ramdisk` service | a memory disk of the block class | `services/ramdisk` |
| `crypto` library | primitives, test vectors, hardware acceleration | `crypto/` |

### 1.2 Out, deliberately

| Out | Note |
|---|---|
| RAID, mirroring, multi-device volumes | one volume = one block device |
| compression, dedup, reflink of single files | (code: none) |
| POSIX permissions, uid/gid, mode bits, atime | stored but never enforced or surfaced in the original `[changed: F-storage-21]`; access control is by which directory capability a process holds |
| hard links, symlinks | `[changed: F-storage-03]` |
| repairing fsck | only a checker and a free-space rebuild |
| defence against an attacker who replays old disk contents (rollback) | documented, not solved `[changed: F-storage-19]` |
| FAT12/16, exFAT, formatting or repairing FAT | (code: man 4 fatfs) |
| online rekey of an encrypted volume | open question Q3 |
| swarm unlock, send and receive, replicas | deferred past v1. The key-slot type and the subvolume format are kept so they can be added (§3.9, §4.6) |
| an on-device installer | `vx disk` on a host creates the volume and the slots; updating a running machine over a remote session is in ([platform](platform.md)) |
| upgrading a development volume | before the release-candidate freeze a volume of another build's format is refused, not converted (§3.1) |

---

## 2. Concepts and invariants

### 2.1 Core objects

| Object | Meaning |
|---|---|
| Block | 4 KiB. Unit of allocation, checksum and encryption |
| Node block | 16 KiB (4 blocks), a B+tree node |
| Pointer | `{block u64, hash [16] (BLAKE3-128 of target), birth u64 (txg that wrote it)}`, 32 bytes. Every tree and data reference carries the target's hash: a Merkle tree from the superblock down |
| txg | commit group number, monotonic per volume |
| Tree | B+tree named by a tree id; the **catalog** maps tree id → root pointer |
| Inode number (`ino`) | u64, never reused in a volume |
| Generation | u64 `version` in the inode, bumped on every change |
| Snapshot | a saved catalog root plus its txg, time and name |
| Deadlist | blocks a later tree dropped that a snapshot still needs, keyed (freed txg, birth, block) |

### 2.2 Invariants

1. A block reachable from a durable superblock, a snapshot, or a held intent record is never overwritten.
2. **Always copy-on-write**: a data or node block is never rewritten in place, even inside one txg `[changed: F-storage-11]`. Exception: a node already copied in this txg and not yet written to disk may be edited in memory.
3. Every block read from disk is verified against its pointer's hash (keyed when encrypted) before use. A mismatch is `corrupt`, never silently skipped `[changed: F-storage-07]`.
4. A commit is atomic: after any crash the volume is exactly at some commit, plus a prefix of the intent records made after it.
5. A node's children are one level below it (checked on every walk); depth ≤ 32. A walk over untrusted structure keeps a visited set or a visit budget so a DAG cannot cost exponential time `[changed: F-storage-24]`.
6. Delete, truncate and `unsnap` always succeed on a full volume (space reserve, §4.4) `[changed: F-storage-05]`.
7. If a write or flush of commit or intent data fails, the engine stops: the volume is read-only until remount, and `status` says so `[changed: F-storage-17]`.

### 2.3 Ownership and concurrency

| Owner | Holds |
|---|---|
| engine (one writer) | the dirty trees, allocator, intent buffer. All mutation is serialised through it |
| readers (N) | immutable view of a published root, pinned by an epoch; blocks freed while a reader may see them are *held* |
| fs server | sessions, fids, watches, live queries, mapped-file pages |
| client | its own sessions and fids; nothing on disk |

- Block life: `allocated → freed → held (previous durable group uses it) → deferred → retired (reader epochs pass) → free`. (code: `Allocator.swift`, `Epochs.swift`)
- Commit I/O must not block reads: readers use the published root; the writer prepares a commit and submits I/O asynchronously while further operations accumulate into the next txg `[changed: F-storage-25]` (inf). The original does everything on one volume thread.
- Lock order: (1) engine write lock, (2) page-cache index, (3) per-file page lock. No lock is held across a client reply. (inf)
- Every path through a transaction commits or aborts, and bytes borrowed from the node cache pin the node until released; debug builds check both. Block device, clock and random source are passed in as interfaces, which replaces the original's hosted/embedded dual paths.

### 2.4 Limits (code unless noted)

| Item | Limit |
|---|---|
| volume | 2^52 blocks; txg 2^62 |
| file | 2^50 bytes |
| extent | ≤128 blocks (512 KiB), per-block BLAKE3-128 and birth |
| name | ≤255 bytes, UTF-8, no `/`, NUL, `.` or `..`; Taisce **normalises to NFC on every input** (create, lookup, rename, query literal) `[changed: F-storage-06]` |
| attribute name | NFC, `namespace:name` |
| attribute value | ≤2048 inline; chunks of 3072; ≤16 MiB |
| tree key / value | ≤1024 / ≤3072 |
| index string key | first 512 bytes (a match must re-check the value) |
| label | ≤64 bytes |
| change journal | 65536 records retained |
| per client grant | 4096 fids, 256 watches, 64 live queries, 1024 mapped files |
| watch queue | 1024, then one `overflow` event |
| Node protocol | 32 ops per batch, 32 KiB inline I/O, 16 names per walk |

---

## 3. Interfaces and formats

### 3.1 On-disk layout (code: `Superblock.swift`, `Store.swift`, `IntentLog.swift`)

```
[ sb ring: 4 blocks ][ free-space metadata ][ intent log ][ data ... ][ sb ring: 4 blocks ]
```
- Intent log: 1% of the volume, clamped to 256..4096 blocks (1–16 MiB).
- Reserve for metadata-only progress: §4.4.

**Superblock** (4 KiB, little-endian, plaintext):

| Field | Note |
|---|---|
| magic, format stamp | new values. The stamp identifies the on-disk layout the writing build uses; mount requires it to equal this build's (the original mounts versions 5, 6, 7: drop) |
| txg, block count, uuid, label | |
| catalog root pointer | 32 bytes |
| next ino | |
| free-space root checksum | §3.2 |
| intent log start/length, **mount generation** | mount generation new `[changed: F-storage-01]` |
| flags: encrypted | |
| keybag | 4 slots × 256 bytes |
| authenticator | keyed BLAKE3 when encrypted (at a fixed offset near the end) |
| checksum | plain BLAKE3 over the block |

Write: slot `txg % 4` at the head and the same slot at the footer. Mount takes the newest valid copy of all eight.

**No versioning before the freeze** (decision 30). Until a release candidate's feature freeze no format version
or feature flags are enforced, and the layout may change in any build. A volume whose stamp does not match is
refused safely: nothing is written, `status` says why, and the volume is reformatted on purpose (`vx disk`).
There is no upgrade path and nothing reformats it automatically. Checksums, hashes and bounds validation of
everything read apply from the first build. Version and feature checks on disk are switched on at the freeze
([decisions](decisions.md)). From then on the on-disk format changes only behind a version or feature flag, so
later builds read an RC1 volume (decision 43).

### 3.2 Free space `[changed: F-storage-25]` (inf; proposal)

The original keeps two whole-volume bitmaps alternating by `txg % 2`, hashes the whole bitmap on the first commit, and holds ~180 MB of bitmaps in memory per TB. Replace with:
- allocation groups of 32768 blocks (128 MiB), one 4 KiB bitmap block each, two on-disk slots;
- a group table (per group: live slot, bitmap hash, free count), itself in two slots, its hash in the superblock;
- a commit writes only dirty groups and table pages, each into the slot the previous commit does not use;
- the in-memory "held/deferred/retired" sets are lists of runs, not further whole bitmaps;
- allocation: group by free count, then extent first-fit within it.
`rebuild-free-space` recomputes all of it from the trees (snapshots and deadlists included).

### 3.3 Trees and keys

| Tree id | Content |
|---|---|
| catalog | tree id → root pointer |
| 1 | filesystem (per subvolume, §3.9) |
| 2 | orphans (unlinked while open) |
| 3 | attribute index registry |
| 4 | change journal |
| 16..19 | built-in indices: name, type (size, mtime only if declared) `[changed: F-storage-10]` |
| ≥32 | declared attribute indices |
| `0xFFFF_FFFF_FFFF_FF00` | snapshots |
| `..FF01` | deadlists, keyed (freed txg, birth, block) |

Filesystem tree key: `(ino big-endian, kind u8, sub)`.

| kind | sub | value |
|---|---|---|
| inode | – | inode record |
| dirent | u64 FNV-1a hash of name | bucket of (name, ino, type) |
| attribute | name | kind byte + value, or overflow flag + length |
| attribute chunk | name, chunk u32 | ≤3072 bytes |
| extent | file block u64 | start block, per-block {hash, birth} |
| name | – | the node's single (parent ino, name) `[changed: F-storage-03]` |

**Inode**: type (file, directory), flags, size, mtime, ctime, btime, parent, version. Times are u64 ns since the epoch.

Directory listing order is name-hash order; a cookie is the hash (entries sharing a hash are returned together). Lookup compares names within the bucket.

### 3.4 Attributes and indices

Kinds: `string, int64, uint64, double, time, bool, bytes, ref, type`. Index keys are order-preserving encodings; strings are cut at 512 bytes with `0x00` escaped.
- Declare an index on an attribute (name + kind) before queries can use it; declaration backfills.
- An attribute whose kind differs from the index's is not indexed; a query over it says so.
- Reserved namespace `sys:` (e.g. `sys:sent-*`) is writable only by the service.
- Executability is the attribute the original calls Program:Executable, not a mode bit (code: D-record/man; unverified detail).

### 3.5 Queries

Grammar: keep man 6 `query`'s (comparisons, `~=` globs, `and`/`or`/`not`, parentheses, depth ≤64).

| Rule | |
|---|---|
| plan | `and` takes the smallest indexed candidate set and filters; `or` needs every arm indexed; `not`/`!=` never drive a plan; otherwise `needsIndex` |
| unknown field | `invalid` at parse, not silently empty `[changed: F-storage-07]` |
| read error during evaluation | the query fails with `corrupt`/`io` `[changed: F-storage-07]` |
| results | a cursor: `open(query, order, limit) → cursor; next(cursor, max) → page, end`; ordering by an indexed key is taken from the index; other orders are bounded by `limit` (top-K), else `tooLarge` `[changed: F-storage-08]` |
| name | `name ==` and prefix globs use the name index; a general `name ~=` scans the index, not the tree |

**Live queries** `[changed: F-storage-09]`:
- events `added(ino, path)`, `removed(ino)`, `renamed(ino, path)`, `changed(ino)`, `overflow`;
- membership is re-checked from the change journal for the node; a directory rename that affects a path predicate or reported path invalidates descendants: emit `overflow` (re-run) rather than walk the subtree;
- size/mtime predicates see the engine's state, which includes accepted writes (§4.2), not only written-back ones;
- events describe applied, not yet durable, state; a crash may lose a reported change. Stated in the interface.

### 3.6 Change journal

One record per `(ino, txg)` carrying a reason mask, not one per write `[changed: F-storage-10]`. A reader resumes with `since(cursor)`; if trimmed it gets `overflow`.

### 3.7 fs service tree and protocol

```
/svc/fs/
  status          text: volume, state (ok | read-only: why | locked | refused: why), space, snapshots, last errors
  volume/         the live tree
  snap/YYYY/MMDD[.N]/   read-only views of the same server
  replica/<sys>/  received replicas (with replication, deferred)
```

`fs` serves files with the system's **Node** protocol ([system](system.md) §4), through the one server library.
Query, snapshot and (later) send are a second typed protocol, exported as service nodes `[changed: F-storage-15]`.
Every operation is a typed call that returns its error. No text `ctl` whose result is read later
`[changed: F-storage-17]`; a shell command wraps the calls. A client may have several calls in flight on a
session.

| Group | Operations | Semantics |
|---|---|---|
| walk/open | `walk`, `create`, `clunk`, `attenuate`, `export` | the fid is the only open object; servers never see `..`, so a capability for a directory reaches nothing above it |
| I/O | `read`, `write`, `attach_ring` | rings for bulk |
| map | `memory(fid)` | pager-backed; size tracks the file; never executable (to run a program from the volume, the launcher copies it) |
| names | `remove`, `rename` | one `rename` for same- and cross-directory; atomic within the volume; replaces a file or empty directory `[changed: F-storage-03, F-storage-15]` |
| metadata | `stat`, `setstat`, `setattr`, `delattr` | validated and space-reserved first, then applied in one txg or not at all `[changed: F-storage-16]` |
| durability | `sync(fid)` (intent log); `syncAll` on the second protocol (commit) | two, not three `[changed: F-storage-15]`; directory sync = `sync` of the directory |
| watch | `watch(fid, since)` | [system](system.md) §4.6: ordered changes, `overflow` when the reader falls behind |
| query | declare, open, next, watch | §3.5; second protocol |
| admin (separate capability) | snapshot, unsnap, rebuildFreeSpace, addSlot, removeSlot; later send, receive | second protocol |

Errors are one enum for Node and the filesystem, distinct and propagated to the client `[changed: F-storage-04]`:
the system's list ([system](system.md) §4.2) plus `tooLarge, needsIndex, corrupt, locked, busy, readOnly,
wouldBlock`.

Names compare as bytes in Node. Taisce normalises names to NFC before storing and looking them up; that is a
property of this server, not of the protocol.

### 3.8 Invocation

`fs [--format LABEL] [--encrypt required|forbidden|any] [--check] [--snapshot HH:MM --keep N] DEVICE...`
- Choice of volume: skip read-only devices and whole disks that carry partitions; serve the first with a Taisce volume. Format only a blank device (first and last 1 MiB all zero), and only with `--format`.
- With no volume, the tree still opens and every operation returns `io` with the reason in `status`.
- The expected encryption state is configuration, not read from the disk; a plaintext volume where encryption is `required` is refused `[changed: F-storage-19]`.
- `--check` and any read-only mount write nothing: replay goes into memory only `[changed: F-storage-26]`.
- A device is selected by partition identity (GPT unique GUID, from `BootInfo`, which user space
  reads in the boot-facts page), not "first found".

### 3.9 Subvolumes, snapshots, send and receive

**Subvolume** `[changed: F-storage-22]`: a filesystem tree with its own indices, named in the catalog. The live tree is one; each replica is another.

**Snapshot** of a subvolume:
- take: commit; record (txg, time, catalog root, name); commit.
- name `YYYY/MMDD[.N]`; N never reuses a deleted name (keep a per-day high-water mark) `[changed: F-storage-23]`.
- delete: free the deadlist entries born after the previous snapshot; goes by commit, never through the intent log.
- identity of a node in a view is (snapshot txg as u64, ino) with no truncation `[changed: F-storage-23]`.
- retention is part of the schedule (`--keep`); never an unbounded daily series `[changed: F-storage-23]`.

Send and receive are deferred past v1; the design below fixes what the on-disk format must allow.

**Send stream** (to any byte sink): records `(kind u8, len u32, body)`: `header{format stamp, source uuid, from, to}`, `node`, `name`, `attribute`, `data` (≤16 blocks), `gone`, `end`. Only blocks whose hashes differ are sent. The source and base snapshots are pinned while the stream is open.

**Receive** `[changed: F-storage-22]`:
1. replica `<sys>` must be at `from` (or not exist, for a full stream);
2. clone the replica's current tree (share all blocks), apply records into the clone, keeping a source-ino → local-ino index;
3. on `end`, one commit swaps the catalog entry and records `(source uuid, to)`, then snapshots it;
4. any failure or disconnect: drop the clone. Nothing to resume, undo or unstage.
Replicas are read-only, so no divergence check is needed.

---

## 4. Behaviour and state machines

### 4.1 Mount

```
read 8 superblock copies → pick newest valid
  none valid → notAVolume
encrypted? → wait for key (§4.6) → verify authenticator
verify free-space root hash
  mismatch → refuse read-write; allow read-only; offer rebuild (no silent fallback to older txg)
hold blocks used by the previous group (if its metadata verifies)
replay intent log (§4.3) → read-write mount: purge orphans, commit, bump mount generation
                          → read-only mount: replay in memory only
```

### 4.2 Write path `[changed: F-storage-12, F-storage-13]`

One path. Every write, whether a protocol write or a store through a mapping, dirties pages of the file's page cache; write-back turns dirty pages into new blocks (CoW) and extent updates in the current txg.

- Size and mtime are updated in the inode when a write is accepted (protocol writes) or at write-back (mapped stores).
- Pager reads see the last written-back content; write-back never publishes a root that a reader could see half-updated.
- `fs` uses the kernel's pager operations on each file's paged Memory ([kernel](kernel.md) §3.5):
  `dirty(range)` fetches the written set and write-protects it again, `evict(range)` drops clean pages, and
  `fail(range)` reports an unreadable page. If `fs` dies, unfilled pages fail the same way.
- One data cache: the page cache. One metadata cache: decoded/verified node blocks, budget max(8 MiB, RAM/64). No second shared cache, listing cache or per-reader block cache `[changed: F-storage-13]`.
- `fs` owns the cache and its eviction (decision 20). It holds the cache to a target (proposed RAM/8, within a
  domain budget set well above it, since the pages are charged to `fs`) and shrinks it when the kernel's
  machine-wide pressure signal fires (`pressure_bind`, [kernel](kernel.md) §2.4). No process is killed for
  memory `[changed: F-storage-27]`.
- Writers are throttled when dirty pages exceed a limit (e.g. 1/16 of RAM) so commit keeps up (inf; the original ran out of memory: roadmap "site's frames").
- Read-ahead 64 KiB doubling to 512 KiB.
- A failed page read reaches the faulting thread as a distinct fault at its fault endpoint, with a resume
  verdict, so it can be handled instead of killing the process `[changed: F-storage-28]`.

### 4.3 Commit, intent log, replay

**Commit** (1 s after the first change, or >4096 pending blocks, or `syncAll`):
1. write dirty data and node blocks; 2. write dirty free-space pages into the unused slots; 3. flush; 4. write superblock head slot and footer slot; 5. flush. Failure at any step → engine stopped.

**fsync**: 1. flush file data already written; 2. append one record (the logical ops since the last commit or fsync) to the intent log; 3. flush. The first flush stops a record landing before its data. Log full → commit instead. Blocks named by records are pinned until commit.

**Intent record** `[changed: F-storage-01]`: `{magic, volume uuid, mount generation, txg, seq, previous record's checksum, next ino, ops..., checksum (keyed)}`. Replay accepts records in order only while uuid, generation and txg match the superblock and the chain holds. Format zeroes the region.

Replay is linear in ops (the original is quadratic on fragmented records).

A snapshot delete is never logged.

### 4.4 Space `[changed: F-storage-05]`

- Two reserves: a **commit reserve** that only commit may use, and a **delete reserve** that only remove/truncate/unsnap may use, sized from the worst case: (tree depth × node size × trees touched per op) × ops per batch, and at least 1% (min 16 MiB) (inf).
- Each operation reserves its worst case before changing anything; else `noSpace` with no effect.
- Deleting or truncating a large file proceeds in bounded steps (e.g. 256 extents per step), the node parked on the orphan list; a crash resumes it.
- A commit with nothing changed does not write; a failed-for-space commit does not retry in a loop.
- `status` reports free, reserved and held blocks.

### 4.5 fs service

```
starting → choosing → (locked →) serving ⇄ read-only(stopped engine) 
                   ↘ no-volume
shutdown: stop new writes → write back → commit → exit
```
- While locked, the tree is mounted at once and the first use waits; boot continues for everything that does
  not need `/data`, remote sessions included ([remote-loop](../architecture/remote-loop.md) R4).
- Shutdown waits for every storage service's commit (fs and fatfs) before the machine stops.
- **Restart**: sessions end. Clients hold no on-disk state, so the client library reconnects and re-walks by
  path ([system](system.md) §5.1); a request that crashes `fs` must not be replayed. (The original closes
  every file on `/data`: roadmap.) (inf)
- **Unplug**: a device error stops the engine (read-only, errors to clients); removal closes the volume and reports it. Cached pages remain readable only if already resident. (inf; unplug handling in fs not read)

### 4.6 Encryption (code: `Keybag.swift`, `Sealing.swift`)

| Item | Design |
|---|---|
| volume key | 32 random bytes; derived by BLAKE3 `derive_key` with distinct contexts into an XTS key (64 B) and a checksum key (32 B) |
| data | AES-256-XTS, data unit 4 KiB, tweak = block number. Integrity comes from the keyed Merkle hashes, not XTS |
| plaintext on disk | superblock rings only |
| superblock | authenticated with the checksum key; verified after unlock |
| slots | up to 4: passphrase, or (deferred) swarm. Each wraps the volume key; its tag is keyed BLAKE3 over the slot bytes except the tag |
| passphrase slot | Argon2id (salt 32 B, parameters stored in the slot) `[changed: F-storage-20]`; original: PBKDF2-SHA256, 200000 rounds |
| swarm slot (deferred; the slot type is reserved) | McCallum–Relyea over Edwards25519: request 64 B (member key + X), answer 32 B, backoff 1 s → 30 s, address ≤56 B |
| slot removal | rewrite **every** superblock copy before reporting success `[changed: F-storage-02]`; it does not change the volume key (documented: a holder of old disk bytes and the old secret can still unlock) |
| key hygiene | volume key and derived keys wiped on unmount; secrets never pass through a shell argument or ctl line; failed unlocks back off |

**keyd** `[changed: F-storage-18]` (decision 22, [services](services.md) §1): a service that asks for the passphrase with the compositor's trusted prompt when it is up and on the console otherwise, or is given it by `gate` from an `admin` session (decision 39; a warm boot forgets the key, and this spares a visit to the board), and calls `fs.unlock(key)` over an admin capability. `fs` reads slots and tells keyd which kinds exist; `fs` never does networking or console I/O. On `fs` restart, keyd holds the key (locked memory) and supplies it again, so there is no second prompt. A new volume is created on the host by `vx disk`, with its slots, not by `fs` prompting. On the 6 Plus the owner creates the volume's partition from the host OS once (decision 38); the same formatting code is then pushed to the board and run over a session, so re-formatting needs no host-OS boot.

Grants, the lock flag and install records are not kept on the encrypted volume: they are in a small trusted
store outside it, on the ESP (`\vectra\store\`), writable only by the launcher ([system](system.md)).

### 4.7 fatfs (FAT32) (code: `services/fatfs`, `fs/fat32/lib`; man 6 fat32)

`fatfs [--read-only] [--system] PARTITION...`

Not the service that writes the boot disk: that is `esp`, which only overwrites file data ([M05-3](../milestones/lld/M05-3-esp-update-trial.md)). `fatfs` comes with the volume and removable media.

- FAT32 only (≥65525 clusters). Never formats or repairs.
- Write order: data → flush → FAT (both copies) → flush → directory entry → flush. A crash leaks clusters; it never cross-links.
- Volume dirty bit: **cleared = dirty**. Cleared before the first write, set again when idle. A volume found dirty is served, reported, not repaired.
- Allocation works in steps of 2048 clusters.
- Serves the same file protocol subset: walk, open, read, write, truncate, create, remove, rename including **across directories** `[changed: F-storage-29]`; no attributes, queries, mapping or watch. Unsupported calls say `unsupported`.
- Names: compare case-insensitively with the Unicode simple case fold, preserve case; generate 8.3 aliases and LFN checksums per the spec `[changed: F-storage-29]` (original folds ASCII only).
- Node identity must not change on rename (keep a session table; do not derive it from directory slot) (inf).
- Batch the settle (flush, FSInfo) on idle or `sync`, not after every request batch (inf); `sync` and shutdown force it `[changed: F-storage-29]`.
- `--system` mounts the ESP the loader booted from (identified by GUID), not the first with `EFI/vectra`.

### 4.8 bootfs and ramdisk

**bootfs** (code): read-only tree over the boot image. `memory()` gives a shared, non-writable, non-executable copy, except under `bin/` and `lib/`: there bootfs, which holds MINT_EXEC, copies the file into a new executable Memory, writes it through its own mapping and hands out handles without MAP_WRITE, one object per file, the same one to every process so text is shared (system §11.6). `commands/` aliases programs that have a man section 1 page. No state to keep; restart is free. bootfs is statically linked. It is started with the boot image and the endpoint it serves; its root has `status`, and `ctl` for the grant records of its endpoint (system §5.1), which only the endpoint's holder writes.

**ramdisk SIZE** (code): a block-class unit `sdZ0` (`ctl`, `data`), 4096-byte sectors, a VMO; `flush` answers at once. Contents die with the process.

### 4.9 Block device contract

`read(block, n)`, `write(block, bytes)`, `flush()` (everything answered before is durable), `discard(runs)` `[changed: F-storage-32]`, plus sector count, read-only flag, has-cache flag. `discard` is advisory and issued only after the commit that freed the blocks, and past the held/deferred stages. The sd ctl line `flush` carries the barrier (D106); NVMe supports trim in the driver already (man 3 nvme).

---

## 5. Budgets

The limits live in one table, [platform](platform.md) §5; this page names rows and gives none. Each row gets a
boot test or host bench from the day its feature lands `[changed: F-storage-31]`, runnable on demand. Rows
report, and block no merge before or after RC1 stabilisation (decision 42).
([decisions](decisions.md) P11). In the original only
`services.rss` is still judged by a running check. Figures are from D105, D131, D153 and `docs/performance.md`,
and are measurements, not limits.

| Row | Measure | Original measured |
|---|---|---|
| `fs.read_4k` | median of 2000 cached reads | |
| `fs.refault_4k` | median of 200 evict-then-touch | 149 µs KVM amd64; ~45–52 µs board |
| `fs.seq_read_64m` | 64 MiB cold read over ring | (Q4) |
| `fs.live_update` | median of 20, attribute set → event | |
| `fs.fsync_p99` | p99 of 100 one-byte fsyncs; hardware only | (Q4) |
| `fs.commit_64_p99` | p99 of 20 × (64 files of 512 B + dir sync) | |
| `fs.readers_4_x100` | 4 threads vs 1, mapped reads | |
| `fs.list_100k` | 100k entries listed warm, hardware/KVM | |
| `crypto.aes_xts_4k` | median of 1000 blocks, with AES instructions | |
| `services.rss` | all services' private bytes, page cache excluded | |

Crash safety is a test, not a budget: every write prefix over the flush semantics, including write-behind and
intent replay, must pass; like every test it blocks no merge before RC1 stabilisation. The original's crash tests do not cover write-behind (roadmap).

---

## 6. Facts worth keeping

| Fact | Source |
|---|---|
| A commit needs two flushes (before and after the superblock); fsync needs two when it wrote data | `fs/taisce/lib/Engine.swift:312-350,813-823`; D105 amendment |
| `flush` on a disk without a write cache answers at once; the barrier waits for writes still in flight | D106 |
| virtio-blk negotiates FLUSH, BLK_SIZE, RO; a flush is sent only after earlier writes complete | D106 |
| NVMe: flush only where something may be written; Write Zeroes and trim must lie wholly in the partition | man 3 nvme |
| Shared-memory size/generation table (seqlock) needs ARM64 and RISC-V fences | `services/fs/lib/Mapped.swift` |
| amd64 baseline (ivybridge) flags do not enable AES-NI: detect at run time; ARMv8 AES likewise; else constant-time bitsliced | `crypto/accel/` |
| Shrinking a mapped file must zero old bytes up to the old size within capacity | `services/fs/server/FileVMOs.swift:394-411` |
| AES, SHA, BLAKE3, ChaCha20-Poly1305, X25519, Ed25519, PBKDF2 are checked by CAVP/Wycheproof vectors and a 9front libsec differential oracle; McCallum–Relyea has no published vectors; no timing harness | `crypto/README.md`, `crypto/lib` |

**Crypto inventory** (D89, D138: keep a primitive only with a user): needed by storage: BLAKE3 (+keyed, derive_key), AES-256-XTS, ChaCha20, SHA-256, HMAC, a password KDF, Edwards25519 (McCallum–Relyea), constant-time compare. Others (GCM, P-256, ECDSA/RSA verify, X25519, ChaCha20-Poly1305) belong to networking/TLS areas.

---

## 7. Open questions for the owner

| # | Question | Recommendation |
|---|---|---|
| Q1 | Drop hard links, symlinks, uid/gid/mode/atime? Decided (17) | yes: dropped |
| Q2 | Who ages the page cache, and does it count in `services.rss`? Decided (20) | `fs`, with a kernel pressure signal; not counted |
| Q3 | Is online rekey needed after removing a slot? | no; rekey = send to a new volume (once send exists) |
| Q4 | Limits for `fs.seq_read_64m` and `fs.fsync_p99`? | set from first measurement on a board, ×1.5 |
| Q5 | Pin the expected encryption state in boot configuration? (needs per-kind-of-disk images) | yes |
| Q6 | Add Argon2id (new primitive, needs vectors)? | yes |
| Q7 | Replicas as separate read-only subvolumes instead of `recv/<sys>` directories? | yes |
| Q8 | Keep fsync's two flushes, or use FUA where the device has it? | keep two; revisit with `fs.fsync_p99` |
