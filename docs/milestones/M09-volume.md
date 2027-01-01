# M9: Volume (high-level design)

## Goal

Programs keep data: a Taisce volume, encrypted, served by `fs`, unlocked by
`keyd`, on virtio-blk in QEMU and on the board's NVMe. Grants, install records
and the lock flag live in the trusted store and have their first users. A
program installed on the volume runs with no more authority than its record.

## Scope

| In | Out |
|---|---|
| `taisce` library, `fs`, `keyd`, the storage part of `crypto` ([storage](../design/storage.md) §1.1, §6) | send, receive, replicas, swarm key slot (the format and slot type are kept, storage §3.9, §4.6) |
| attributes, indices, queries, live queries, watch, snapshots (storage §3.3-3.6, §3.9) | online rekey (storage Q3), compression, RAID, repairing fsck |
| encryption, Argon2id passphrase slots (storage §4.6, Q6); `unlock` over an `admin` session (39) | trusted-prompt passphrase dialog (M10; `keyd` uses the console here) |
| `vx disk`, `vx fsck` (check and free-space rebuild) | on-device installer (decision 6) |
| trusted store users, volume apps ([system](../design/system.md) §7.3, §16 Grants) | settings service (M11); USB and SD volumes, `ramdisk` if no test needs it (M12) |
| `factotum` kept keys on the volume ([services](../design/services.md) §3.5) | format or version checks on disk (M13) |
| the rest of 9P `export` and `import`, and of `net`, moved from M5 (owner, 2027-01-01): see below | |

**Moved from M5.** 9P: writing through `export` and `import`, per-export key
lists, `ctl export`, the `.vx` extensions (rename, truncate, sync, attributes,
watch), saved imports, import by host name, and an import seen outside `gate`'s
own `/n` ([services §3.3](../design/services.md)). `net`: `/net/log` and
`ether0`, TCP SACK, IPv6 fragments, route metrics
([services §3.1](../design/services.md)).

## Needs

| From | What |
|---|---|
| M2 | pager operations (`dirty`, `evict`, `fail`), pressure signal (consistency R-18 to R-20) |
| M3 | launcher, namespaces, Node server library, exec Memory by MINT_EXEC |
| M4 | block class, virtio-blk, SMMUv3 |
| M5 | ESP service (`fatfs`) for `\vectra\store\`, `gate` sessions, `push` |
| M7 | NVMe driver and its write gate on the board |
| M8 | service restart and reconnect ([system](../design/system.md) §5.1) |

## Parts and how they fit

```
apps ── Node + fs query/admin protocol ──> fs ── taisce ── block class ── virtio-blk | nvme
                                           ^ unlock(key), admin capability
                                        keyd ── console, gate `unlock` (M10: trusted prompt)
launcher ── trusted store (ESP, \vectra\store\)        launcher ── /data/apps (programs, manifests)
```

| Part | Design | Note |
|---|---|---|
| `taisce` | storage §2, §3.1-3.6, §4.3, §4.4 | pure library over a block device; all crash and hostile-input tests run on the host |
| `fs` | storage §2.3, §3.7, §4.1, §4.2, §4.5 | one page cache, one write path (decision 20) |
| `crypto` | storage §4.6, §6 | BLAKE3, AES-XTS (CPU instructions, constant-time fallback), Argon2id; published vectors |
| `keyd` | storage §4.6; services §1 (decision 22) | holds the key in locked memory across `fs` restarts |
| trusted store | desktop §2.2 invariant 8; system §16 | launcher is the only writer; atomic on FAT32 |
| volume apps | system §7.3, §11.7 | launcher copies to exec Memory; `fs` mappings are never executable |

## Interfaces others rely on

| Interface | Users |
|---|---|
| Node tree of `/data`, `memory(fid)`, rings (storage §3.7) | every program; M10-M12 |
| query cursor, live query events, `watch(since)` (storage §3.5, §3.6) | tracker, deskbar (M11) |
| block device contract with `discard` (storage §4.9) | M12 removable disks |
| `keyd` asker: one interface, console and `gate` `unlock` now, compositor prompt later | M10 |
| grant lookup and record, install record with program hash, lock flag | M10 (lock), M11 (prompt answers, apps) |
| atomic replace on `/data` (services §2.6) | factotum, plumber, settings |

## Order of work

1. `crypto` with vectors; `taisce` format, commit, intent log, replay, free space, on the host with every-write-prefix crash tests and a fuzzer for hostile volumes.
2. `fs` read and write over virtio-blk, plaintext first; then mapping, the page cache and pressure.
3. Attributes, indices, queries, watch, snapshots.
4. Encryption and `keyd`; locked-volume boot (remote-loop R4, R5).
5. Trusted store, install records, volume apps, factotum kept keys.
6. Board: volume on NVMe; budgets reported.

## Findings to close

F-storage-01, -02, -03, -04, -05, -06, -07, -08, -09, -10, -11, -12, -13, -14,
-15, -16, -17, -18, -19, -20, -21, -22 (format only; receive is deferred), -23,
-24, -25, -26, -27, -28, -30, -31, -32, -33;
F-system-23, -117; F-desktop-02; F-services-17, -30.
(F-storage-29 is fatfs: M5 for the ESP, M12 for removable media.)

## Low-level designs

| id | Title | Must settle | Reviewer |
|---|---|---|---|
| M09-1 | Taisce on disk and commit | layouts; allocator groups and held/deferred/retired blocks; commit and intent-log flush order; mount choice and replay; space reserves; snapshot deadlists; validation of everything read; room for subvolumes and the swarm slot | Fable: crash consistency |
| M09-2 | `fs` cache, pager and concurrency | writer and reader epochs, lock order, asynchronous commit, write-back against mapped stores, truncate under mapping, throttling and eviction, page-in failure, `fs` restart and unplug | Fable: shared memory and lock order |
| M09-3 | Keys, unlock and volume creation | key derivation and tweak use, keybag and slot removal, superblock authentication, expected-encryption configuration, `keyd` memory and the `fs` capability, secret lifetime, who owns serial input, `unlock` over an `admin` session, formatting the board's partition over a session | Fable: cryptography and trust |
| M09-4 | Trusted store and volume apps | record layout and atomic update on FAT32, path to the ESP service, grant identity (badge), program hash binding, what a damaged store means (locked, no grants) | Fable: trust and crash consistency |

Notes, no LLD (the design page settles it, or a mistake is cheap to fix):

- **M09-5 Queries, watch and the second protocol**: [storage §3.5 to §3.7](../design/storage.md); one server, one owner. Watch: cursor lifetime, ordering bounds, live-query membership and overflow, journal trimming, admin capability split.

## Hardware sessions

Prepared and passed in QEMU first; run by `vx` with serial captured.

| Session | The person |
|---|---|
| H9-1 create and serve | once, boots the host OS to create the volume partition (38; recorded with its reason); confirms the partition GUID shown before the first write; formatting then runs over a session; types the new passphrase twice on the serial console; watches the other systems' partitions stay untouched |
| H9-2 crash and unlock | cuts power at moments `vx` names during a write load (several rounds), powers on, types the passphrase; finally boots the other OS to confirm it still starts |
| H9-3 budgets | powers on and unlocks; no other hand needed for `fs.*` and `crypto.aes_xts_4k` figures |

## Exit: show

- QEMU, arm64 and amd64: the every-prefix crash test with write-behind and replay; a fuzzed volume never traps; delete succeeds on a full volume.
- A locked volume boots to a remote session with `/data` waiting; unlock releases
  the waiters. This is also the locked-volume fault of
  [remote-loop §8](../architecture/remote-loop.md), moved here from M5.
- Restarting `fs` needs no second passphrase and open programs continue by re-walking.
- A volume app cannot raise its own grants by writing anything on `/data`.
- A live query reports add, rename and remove.
- Board: files survive update, warm boot and a power cut; budget rows recorded.

## Risks and unknowns

- Largest new on-disk code; the host test surface must exist before the server.
- The debug-build checks on transactions and node views (storage §2.3) are assumed to be enough; unverified.
- NVMe shared with other systems: the write gate (drivers §3.10) is the only protection.
- The 4 GiB-class memory targets for page cache (RAM/8) and Argon2id cost are unmeasured.
- Rollback by replaying old disk contents is not defended (storage §1.2).

## Questions

None. Decided: the owner creates one partition for the volume from the host OS,
once; its GUID goes in the node files and the NVMe write gate, and formatting
is done over a session by the code pushed to the board (38). A typed `unlock` on
an `admin` session is a third way to unlock, beside the trusted prompt and the
console; the passphrase then crosses the network inside the session, and a
stolen `admin` key can try passphrases (39).
