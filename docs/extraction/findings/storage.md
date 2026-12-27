# Storage findings

Paths are in `/Users/jkane/Projects/OS/VectraOS`. `verified` = both sides read (code against code or doc); nothing was run or reproduced. `suspected` = inferred. Design sections refer to `docs/design/storage.md`.

## Integrity and recovery

### F-storage-01: intent records name no volume, timeline or predecessor
- kind: design mistake
- what: a record is matched on (txg, seq) and its checksum only (`fs/taisce/lib/IntentLog.swift:97-116`); D105's amendment says "a record names no volume" and relies on zeroing at format. If a mount ever falls back to an older superblock (media damage to both copies of the newest), txg numbers are reused and records of the abandoned timeline can follow new ones at matching seq.
- consequence: narrow (needs corruption plus a crash), but replays foreign operations into a healthy tree.
- fix: put volume uuid, a mount generation and the previous record's checksum in each record; replay only an unbroken chain.
- needs owner decision: no
- confidence: suspected

### F-storage-02: removing a key slot does not remove it from disk
- kind: bug
- what: `slot remove` writes one head and one footer slot (`fs/taisce/lib/Volume.swift:185-189`); the other six ring copies keep the old keybag until later commits, indefinitely on an idle volume. The volume key never changes.
- consequence: a revoked passphrase or swarm member can still unlock from the same disk.
- fix: rewrite all copies and flush before reporting success; document that real revocation means a new volume.
- needs owner decision: yes (online rekey or not)
- confidence: verified
- Verification (second reading, 2026-12-27): confirmed. Exploiting an old copy means reading the disk directly.

### F-storage-05: a full volume cannot be emptied
- kind: design mistake
- what: `man/4/taisce` BUGS and roadmap "site's frames": fs then commits without end; reserve is only min(128, blocks/32) (`fs/taisce/lib/Allocator.swift:141`); node destruction is one unbounded batch (`fs/taisce/lib/FileSystem.swift:1037-1064`). Writers are not held back while dirty pages wait (a 512 MiB node writing 256 MiB ran out of memory, roadmap).
- consequence: unrecoverable volume; out-of-memory under write load.
- fix: separate commit and delete reserves, worst-case reservation per operation, incremental delete/truncate, dirty-page throttle. Test by filling to the last block and deleting.
- needs owner decision: no
- confidence: verified
- Verification (second reading, 2026-12-27): confirmed; not traced to the failing allocation. `unlink` does not open the reserve.

### F-storage-24: a crafted volume makes tree walks exponential
- kind: bug
- what: `man/4/taisce` BUGS; level checks bound depth, not shared children.
- consequence: a hostile stick hangs the service.
- fix: visited set or visit budget on every untrusted walk; fuzz mount with mutated images.
- needs owner decision: no
- confidence: verified (documented; walks not re-read)

### F-storage-26: mounting always writes, so checking changes the volume
- kind: design mistake
- what: mount replays the log, destroys orphans and commits; `man/1/vx-fsck` says so; there is no read-only mount.
- consequence: a check alters evidence; a suspect disk cannot be inspected safely.
- fix: a read-only mount that replays into memory only; the checker uses it.
- needs owner decision: no
- confidence: verified

### F-storage-32: no discard in the block interface
- kind: dead or unfinished
- what: `fs/taisce/lib/BlockDevice.swift` has read, write, flush only, though NVMe accepts trim (`man/3/nvme`).
- consequence: SSD performance and wear degrade.
- fix: advisory `discard(runs)` issued after commit for blocks past the held stages.
- needs owner decision: no
- confidence: verified

## Semantics

### F-storage-03: hard links exist underneath, and remove/rename pick the wrong one
- kind: bug
- what: the library has `addLink` (`fs/taisce/lib/FileSystem.swift:273-276`) and receive can create links, but the protocol has no link call; a session's remove and wstat rename act on `names(ino).first` (`services/fs/server/Sessions.swift:229`, `:305`).
- consequence: with two names, the other one is removed or renamed.
- fix: drop hard links and symlinks; each node has one (parent, name); remove and rename take (directory, name).
- needs owner decision: yes
- confidence: verified

### F-storage-04: disk full and read-only are reported as I/O errors
- kind: bug
- what: `nodeError` maps noSpace and readOnly to `.io` (`services/fs/server/Service.swift:696-707`).
- consequence: users and programs cannot tell a full disk from a dying one.
- fix: distinct `noSpace`, `readOnly`, `corrupt`, `locked` in the protocol.
- needs owner decision: no
- confidence: verified

### F-storage-06: file names are not normalised but queries and attribute names are
- kind: contradiction
- what: `checkName` (`fs/taisce/lib/FileSystem.swift:972-977`) stores bytes as given; attribute names and query literals are NFC.
- consequence: `name ==` misses files with decomposed names; two visually identical names can coexist.
- fix: NFC-normalise every name input.
- needs owner decision: no
- confidence: verified

### F-storage-07: query evaluation hides errors and unknown fields
- kind: bug
- what: `values()` uses `try?` (`fs/taisce/lib/QueryEngine.swift:96`); fields the engine does not know (e.g. ctime) match nothing.
- consequence: corruption yields silently short results; typos yield empty ones.
- fix: propagate errors; reject unknown fields at parse.
- needs owner decision: no
- confidence: verified

### F-storage-08: queries materialise everything and then may not fit the reply
- kind: design mistake
- what: order and limit apply after full evaluation (`QueryEngine.swift:44-68`); a reply over 60000 bytes is `tooLarge` (`services/fs/server/Sessions.swift:411-422`). A general `name ~=` scans, as the name index is exact (`FileSystem.swift:87-88`, `QueryEngine.swift:259-260`).
- consequence: large result sets are unusable; latency and memory grow with matches.
- fix: query cursors; index-ordered scans; top-K for other orders.
- needs owner decision: no
- confidence: verified

### F-storage-09: live queries miss descendant and write-behind changes
- kind: bug
- what: only the changed ino and its parent are re-checked (`QueryEngine.swift:364-381`), so a directory rename leaves descendants' paths stale; mapped-write size/mtime are unseen until write-back (`man/4/fs` BUGS); events can report changes a crash then loses.
- consequence: views (file manager, search) drift from the truth.
- fix: emit `overflow` on directory rename where paths matter; evaluate against engine state; specify events as pre-durability.
- needs owner decision: no
- confidence: verified

### F-storage-16: `wstat` claims all-or-none but is not
- kind: contradiction
- what: comment and man 5 node promise atomicity (`Sessions.swift:290-292`); rename, resize and mtime are separate steps (`:328-339`); roadmap component review agrees for no-space.
- consequence: partial metadata changes on error.
- fix: `setMeta` validates and reserves first and applies in one txg; rename and truncate are separate calls.
- needs owner decision: no
- confidence: verified

### F-storage-17: admin errors are asynchronous or swallowed
- kind: design mistake
- what: `ctl` writes return before the work; results are the last four lines of `status` (`services/fs/server/Control.swift`); commit errors are dropped with `try?` (`Service.swift:119`, `:249`, `:265`) and status does not show a stopped engine.
- consequence: scripts and users believe a failed snapshot, slot change or commit succeeded.
- fix: typed synchronous calls; `status` shows read-only state and cause.
- needs owner decision: no
- confidence: verified

### F-storage-23: snapshot identity, naming and retention
- kind: bug
- what: snapshot qid collides for txgs 32768 apart (`man/4/fs` BUGS); a deleted name is reused, breaking name order (`FileSystem.swift:1169-1178`); images run `--daily 03:00` with no expiry.
- consequence: confused caches and incremental sends; the volume fills.
- fix: full-width identity; never reuse a name; `--keep N` retention.
- needs owner decision: no
- confidence: verified (retention absence: from arguments and manifests)

## Structure

### F-storage-10: a journal record and index churn for every data write
- kind: design mistake
- what: "every one" (`FileSystem.swift:462-470`, `:926-936`); size and mtime indices are delete+insert on each inode change (`:902-914`).
- consequence: write amplification; the 65536-record journal is flushed out by one busy file, forcing watchers to rescan.
- fix: coalesce per (ino, txg) with a reason mask; size/mtime indices only when declared.
- needs owner decision: no
- confidence: verified

### F-storage-11: in-place rewrite of same-txg blocks is dead in the service
- kind: two mechanisms
- what: `replaceBlocks/overwritten/abandon` (`FileSystem.swift:590-600`, `:649-680`) rewrite in place, but enabling readers pins every allocated block (`Engine.swift:205-209`, `services/fs/server/Service.swift:102`).
- consequence: a second, hosted-only path to test, with its own crash cases.
- fix: always copy-on-write.
- needs owner decision: no
- confidence: verified

### F-storage-12: two write paths
- kind: two mechanisms
- what: direct `write` versus `wroteBehind`/write-back with a `behind` list and `pending()` overlay; a direct write then marks pages dirty so they are written again (`services/fs/server/FileVMOs.swift:309-328`). Crash tests do not cover write-behind (roadmap).
- consequence: double writes; consistency rules in two places.
- fix: all writes dirty the page cache; one write-back path.
- needs owner decision: no
- confidence: verified

### F-storage-13: many overlapping caches
- kind: two mechanisms
- what: node cache, SharedCache, FileReader cache, MetadataCache, file VMOs, a 4-entry KeptListing, client FileCache, slot table.
- consequence: invalidation bugs and unbounded total memory.
- fix: one data cache (page cache), one metadata cache.
- needs owner decision: no
- confidence: suspected (SharedCache/FileReader not read in full)

### F-storage-14: D131 and the code disagree on what the pager reads
- kind: doc drift
- what: D131 (`docs/decisions/D131-page-cache.md:65`) has the pager thread read "at the last commit"; the engine publishes after every operation (`Engine.swift:208-209`).
- consequence: the rewrite cannot take the decision as the consistency spec.
- fix: specify "pager sees last written-back content of a published root" (design §4.2).
- needs owner decision: no
- confidence: verified

### F-storage-15: two client protocols, three syncs, several servers
- kind: two mechanisms
- what: Node (with wstat) and FsIPC plus rings give two ways to rename, resize and handle attributes; sync is ctl `sync`, Directory.sync (commit) and File.sync (intent log); snapshots, send, receive and unmounted are separate Node servers, so snapshots lack queries, mapping and attributes and read uncached (`man/4/fs` BUGS).
- consequence: every feature is implemented or missing per surface.
- fix: one typed protocol; a snapshot is a read-only view of the same server; two syncs.
- needs owner decision: no
- confidence: verified

### F-storage-18: unlocking lives inside the filesystem server
- kind: design mistake
- what: console prompting and swarm networking run in fs; services mounting `/data` block on it; a restart locks the volume again and the prompt competes with the shell; a headless new volume cannot be made (`man/4/fs` BUGS, D153, roadmap).
- consequence: the most crash-sensitive service carries network code; unattended nodes stall.
- fix: a `keyd` agent that obtains the key and passes it to fs, and re-supplies it after restart; volumes created by install tools.
- needs owner decision: no
- confidence: verified

### F-storage-19: encryption is whatever the disk says, with no rollback defence
- kind: design mistake
- what: no manifest passes `--encrypt` (`services/fs/*.manifest`), so a substituted plaintext volume is served; an old copy of the disk mounts; a forged newer keybag can deny service (`man/4/taisce` BUGS).
- consequence: full-disk encryption does not protect integrity against the threat it suggests.
- fix: expected encryption state in boot configuration; document rollback as out of scope.
- needs owner decision: yes
- confidence: verified

### F-storage-20: weak passphrase and key handling
- kind: design mistake
- what: PBKDF2-SHA256 (200000) is not memory-hard; the volume key is not wiped; a passphrase can be sent through `ctl` from a shell (history); unlock attempts are unlimited.
- consequence: cheap offline guessing; secrets left in memory and history.
- fix: Argon2id, wiping, secrets only through keyd's prompt, back-off.
- needs owner decision: yes (new primitive)
- confidence: verified (ctl history: suspected)

### F-storage-21: dead POSIX metadata
- kind: dead or unfinished
- what: uid, gid, mode, atime, flags and symlinks are stored but no protocol reads or enforces them; executability is an attribute instead.
- consequence: format and send stream carry fields that imply guarantees that don't exist.
- fix: drop them.
- needs owner decision: yes
- confidence: verified

### F-storage-22: receive edits the live tree and needs elaborate recovery
- kind: design mistake
- what: staging directory `.receiving`, resume marker, unstaging and divergence checks (`fs/taisce/lib/Send.swift:396-860`; `man/1/send` BUGS: partial trees left, receiver files replaced, `.receiving` name collision). Changed mapped files are copied whole on the volume thread (roadmap).
- consequence: a failed stream leaves a half-updated replica; most of Send is recovery code.
- fix: each replica is its own tree; apply into a clone and swap in one commit.
- needs owner decision: yes (changes where replicas appear)
- confidence: verified

### F-storage-25: one thread and whole-volume bitmaps do not scale
- kind: design mistake
- what: six in-memory bitmaps (about 180 MB per TB), first commit hashes the whole bitmap, commits block every request on the single volume thread, allocation is first-fit; `Allocator.save`, `prepareCommit` and fragmented replay are quadratic (roadmap). The engine supports 64 readers; fs uses one.
- consequence: stalls and memory growth on real disks.
- fix: allocation groups with per-group checksums, run lists for held blocks, commit I/O off the request path.
- needs owner decision: no
- confidence: verified (figures computed, not measured)

### F-storage-27: who evicts the page cache
- kind: contradiction
- what: D131 (`:132-139`) says the kernel evicts under pressure and fs keeps no LRU; `man/4/fs` BUGS says only fs lets pages go, and the code has its own LRU (budget RAM/8); `docs/performance.md:97` says the Athanor kernel takes no page back.
- consequence: memory pressure cannot be relieved; the refault budget measures nothing.
- fix: decide one owner; default fs with a kernel pressure signal.
- needs owner decision: yes
- confidence: verified

### F-storage-28: a failed page-in kills the client
- kind: design mistake
- what: `man/4/fs` BUGS (fault code 0x47); roadmap: "A pager FAIL faults a mapping's reader instead of returning EIO".
- consequence: one bad block or unplug kills every program touching the file.
- fix: the kernel/pager contract must deliver a handleable error; test with an injected read failure.
- needs owner decision: no (kernel area must agree)
- confidence: verified (documented)

## FAT, devices, process

### F-storage-29: fatfs gaps
- kind: dead or unfinished
- what (`services/fatfs`, `fs/fat32/lib`): no cross-directory rename; ASCII-only case folding; every writing batch is settled with flushes and FSInfo (slow: suspected); `--system` takes the first fixed ESP carrying the files, so two installs are indistinguishable; fatfs manifests have no shutdown line (fs has `shutdown ctl sync`), so a reboot may not wait; node identity follows the directory slot and changes on rename.
- consequence: updates can write the wrong ESP or be cut by reboot; some names collide.
- fix: add the rename; Unicode folding; settle on idle/sync/shutdown; select the ESP by GUID from the loader; stable session identity.
- needs owner decision: no
- confidence: verified for rename, folding, manifests and ESP choice; suspected for performance

### F-storage-30: dead code and stale comments
- kind: doc drift
- what: `fs/taisce/lib/CRC32C.swift` claims to guard the superblock but only a test uses it (roadmap: delete); the `notAVolume` error text says "both copies" (there are eight); `Volume.swift`'s header says there is no log to replay.
- consequence: an implementer reading comments gets the format wrong.
- fix: specify the format from design §3, generate or test the layout table.
- needs owner decision: no
- confidence: verified

### F-storage-31: storage budgets are not checked
- kind: dead or unfinished
- what: `docs/performance.md:86-103`: of the storage rows only `services.rss` is judged since the kernel change; `fs.refault_4k` was over its limit on KVM amd64 (149 µs); `seq_read_64m` and `fsync_p99` have no limit.
- consequence: regressions go unseen.
- fix: every budget has a running check from the day its feature lands.
- needs owner decision: yes (the two missing limits)
- confidence: verified

### F-storage-33: language workarounds not to carry over
- kind: language workaround
- what: no hashed collections in the freestanding tier (sorted arrays and linear searches: open counts, watchers, fatfs nodes), lease objects with atomics in place of weak references, deinit-object session cleanup, hosted/embedded duplicate paths, a C shim for AES.
- consequence: copying the structure copies quadratic costs.
- fix: use maps, linear handles for leases and sessions, one path with capability-passed device/clock/rng; AES through Vestra's own intrinsics if the language has them (unchecked), else a small assembly file.
- needs owner decision: no
- confidence: suspected

## Not covered

- Run nothing: no tests, builds or measurements. Test files (`fs/taisce/tests`, `services/fs/tests`, fat32 tests) not read; no crash test service.
- Read only in part or not at all: `BTree.swift` (part), `Node.swift` (start), `FileReading.swift` (part), `FileReader.swift`, `SharedCache.swift`, `Query.swift` (tail), fat32 `Format.swift`/`Names.swift`, `services/fs/server/Snapshots.swift` (start), `FilePager.swift` (part), most `crypto/lib` sources (their correctness was not reviewed), Noise/TLS.
- Device unplug handling in fs and drivers; block drivers and `drivers/block/lib` (only D106 and man pages).
- `man/1/drive` is unrelated; `man/1/vx-fat`, `man/6/crash` not read; git history only skimmed by subject.
- Vestra2 `PRIMER.md` section headings only, `SPEC.md` not read; language remarks in the design are tentative.
