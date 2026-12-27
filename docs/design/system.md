# System layer design

The layer between the kernel and every program: messages, the Node protocol,
namespaces, the network form of the tree (9P), program launch and restart, the
C/Sys surface, and the small libraries. `[changed: F-system-NN]` marks where
this differs from the Swift original; see `docs/extraction/findings/system.md`.

Sections 1-9: system interface, wire, Node, namespace, 9P, launch.
Sections 10 on: libc, dynamic linking, TLS, trace, guide, directives, settings, ndb.

Sources are under `/Users/jkane/Projects/OS/VectraOS` unless said otherwise.
"Read" = seen in code or man page; "inferred" and "unverified" are marked.

## 1. Scope and layering

```
program
  libc / fdio      POSIX descriptors, C names (not in v1, §10)
  Namespace        paths -> union of (capability, subpath)
  Node             the one tree protocol          gateway: 9P2000(.vx) over any byte stream
  Session/wire     typed messages, events, rings
  Sys              handles, memory, endpoints, signals, wait sets, processes
kernel (Athanor: domains, endpoints, badges, Memory, Signal, Doorbell, Wait_Set)
```

In: the above. Out: kernel objects (kernel area), filesystem semantics beyond
Node (fs area), the individual services, installer and updater.

Rules that bind every part:

| # | Rule |
|---|---|
| R1 | One mechanism per job (principles 1). One wire encoding, one carriage, one tree protocol, one way to start a program, one way to reconnect. |
| R2 | Nodes are for control and discovery, rings for bulk (principle 5). Every bulk path has a message path too. |
| R3 | No global root. Authority is what a process was handed. |
| R4 | The whole system is built from one tree and rebuilt together. Until an RC feature freeze (decision 30) no protocol version, baseline or compatibility rule is enforced `[changed: F-system-04]`. Stamps, fingerprints and message validation stay: they stop a mismatched build corrupting memory, which is not versioning. |
| R5 | Every wait for another process is cancellable `[changed: F-system-07]`. |
| R6 | Untrusted input (another process, the network, a volume) is copied, then validated whole, then used. |

## 2. Sys: the floor under everything

`Sys` is a thin value-level face over kernel capabilities (man/2/sys-*).

| Type | Operations | Notes |
|---|---|---|
| Handle | duplicate(rights), grant(domain, rights), attenuate, close on drop | owned, never copied. Vestra: `unique struct` with `deinit`. |
| Endpoint | create, badge(value), call(tag, msg, deadline), call_start, receive(deadline), reply(token) | msg = 32 words, last 0-3 are handles. The deadline bounds the whole call; `call_start` gives a pending call that is waited on and cancelled ([kernel §3.4](kernel.md)) |
| ReplyToken | consumed by reply; dropped = caller told canceled | Vestra: `linear` type, so a server cannot forget a caller. |
| Signal / Doorbell / Counter / WaitSet | raise, wait, ring, watch | Doorbell raises a "gone" bit when its holder dies; a Counter's status becomes `gone`. WaitSet watches 63 sources, calls in flight included; every wait takes (deadline, leeway). |
| Domain | create, map, start thread, kill, info(state, exit) | |
| Memory | create, contiguous, uncached, map, resize, paged | A server maps a client's Memory only if it cannot be resized or paged (kernel flags). There is no "sealed": a server that needs unchanging bytes trusts the producer or copies. |
| Random | kernel ChaCha20 bytes | |

One `Status` enum for the kernel, used by every layer above for transport
failures. A badge's cookie is a grant-record id minted by the launcher (§7.3),
so no instance epoch is needed: a restarted server reads the table.

One `Sys` implementation. The hosted kernel and its second transport
(`system/ipc/host`, `system/launch/host`, `system/sys/host`) are not rebuilt;
host tests run against a fake of the endpoint interface
`[changed: F-system-01]`.

## 3. The wire format

One encoding for every message and structured ring payload. Little-endian,
8-byte aligned, strict.

### 3.1 Message

At most 65,536 bytes, a multiple of 8, plus at most 3 handles.

| Offset | Size | Header field |
|---|---|---|
| 0 | 4 | transaction id (0 for events and one-way) |
| 4 | 1 | kind: 1 request, 2 reply, 3 event |
| 5 | 1 | wire format marker (1) |
| 6 | 2 | flags: bit 1 `error` (replies only); others zero |
| 8 | 8 | method ordinal |

Unknown marker, kind, flag, or a nonzero event txid: reject the message (validation, not versioning).

Ordinal = FNV-1a 64 of `"<library>.<Protocol>.<method>"` with bit 63 clear
(basis 0xcbf29ce484222325, prime 0x100000001b3). Collisions within a protocol
fail the build. A protocol may compose others; composed methods keep their
ordinals.

### 3.2 Body

Inline part (fixed by the signature, padded to 8), then out-of-line data
depth-first, each object 8-aligned.

| Type | Inline size, align | Out of line |
|---|---|---|
| intN | N/8, natural | - |
| bool | 1 (0 or 1) | - |
| enum (strict) | raw type | - |
| bytes, string (UTF-8 checked) | 16, 8: count u64, presence u64 (all ones) | bytes padded to 8 |
| vector T | 16, 8 | elements' inline parts, then each element's own data |
| handle | 4: 0 or all ones | handle in side array, in marker order |
| struct | declaration order, natural alignment | fields' |
| union (strict) | 16: tag u64 from 1, presence | case's fields as a struct |
| T? of string/vector/handle | T's, zero marker and count | |
| T? other | 8: marker | T padded to 8 |

Receivers reject: nonzero padding, bad marker, count larger than the rest of the
message, unknown tag or enum value, unconsumed bytes or handles.
Limits: no handles in vectors, unions or events; no recursive types.

Errors: flag `error`, body = i32 code + 4 zero bytes. Positive: the method's own
error enum. Negative: kernel `Status` (unknown method = `unsupported`). 0 is invalid.

### 3.3 Carriage (one only)

A client attaches a **session** to a badge or endpoint (system/ipc/runtime/Connection.swift, wire(6)):

- attach call: the protocol's schema hash (§3.5), half size, a client-made
  Memory, a Doorbell on the client's Signal. Reply: the session badge. A badge attaches lazily at first use.
- Memory = request half | reply half | 16 KiB event ring; halves 64 KiB default, 2 MiB max.
- Small messages ride in the call's 32 words; larger ones are written to the
  half and the call carries (offset, length, reply offset, reply room).
- Reply tags: inline, in-half, or refused (malformed, no such session, too big, already has a session).
- Events: the kernel's ring ([kernel §3.11](kernel.md)) with fixed-size slots; a
  large payload is a reference into the session Memory. One queue library in the
  system layer gives latest-wins state slots and counted edge events with a
  single `lost` record ([desktop §3.2](desktop.md)). Up to 64 events may be
  queued before attach.
- Several calls may be in flight on a session; the transaction id matches
  replies. Each is a kernel pending call (`call_start`), so one loop waits on
  all of them.
- Bulk protocols share one submission/completion slot header, defined once in
  the queue library, with per-protocol payloads.
- Session ends: badge's last handle closes (kernel tells the server), or the
  server drops the Doorbell (client sees "gone").
- A one-way request is carried as a call answered empty before the method runs.

**Deferred replies.** A handler may keep the reply token and answer later, on
the dispatcher thread. **Cancel** `[changed: F-system-07]`: the client cancels
its pending call. There is no wire message: the call ends at once for the
client, and the kernel sends the server a CALL_GONE notice naming the token,
so a held read is dropped. A client that must know whether a write happened
uses an operation that says so.

### 3.4 Dispatcher

One thread, one wait set: endpoints, badged connections, signals, timers,
cross-thread wakes. This is the one server model: one dispatcher thread per
server that may keep reply tokens; fibers are a library convenience over it.
A server with many clients mints badges on one endpoint, so
it never hits the 63-source limit. Handlers run on the dispatcher thread and
**must not call another service synchronously**; a forwarded or slow operation
is started with `call_start` and deferred (D135). Vestra: express this with `@without` on the handler, if the
call capability is a row (unverified that the current compiler supports it).

### 3.5 Interface definitions

One source of truth per protocol, one generator. Output: client, server
dispatch, manual page. Encode/decode is derived from the types (Vestra comptime
reflection, SPEC §10) rather than a macro plus a separate C generator. A
protocol's **schema hash** (a generated fingerprint, not a version) is exchanged
in attach; a mismatch fails the attach. No `@since`, no baselines, no version
numbers, no append-only ordinals `[changed: F-system-04]`; what is switched on
at a feature freeze is in [decisions](decisions.md).
C programs do not speak IPC; they use libc over fdio.

Decode produces non-escaping views into the server's private copy of the
message (SPEC §5.4), so strings and vectors are not allocated per message.

## 4. Node: the tree protocol

Every service publishes a tree. Text files `status` and `ctl` are its
management interface; typed protocols appear as `service` nodes.

### 4.1 Objects

| Object | Meaning | Lifetime |
|---|---|---|
| Node | file, directory or service in a server's tree | server's |
| Qid | (path u64, version u32, kind). path unique and never reused **within one server instance**; version bumps on content change | instance |
| Fid | client-numbered reference to a node on a session, with rights | until clunk or session end |
| Capability | badge naming (node, rights); attaching it gives a session whose fid 0 is that node | until last handle closes |

Change from the original `[changed: F-system-02]`: the fid is the only open
object. The original made every open node its own channel, then added fids
beside channels for read-only opens (D142), with four batch entry points
(`batch`, `openAhead`, `openFid`, `fidBatch`) and a fifth (`clone`). Here there
is one `batch`. A capability is made only to hand a node to another process or
to speak a service's own protocol (`export` op).

### 4.2 Protocol

```
protocol Node {
  call batch(ops: [Op]) -> Reply{ results: [Outcome], failure: (index, code)?, handle? }
  call attach_ring(fid, Bulk)                       // §4.5
  call memory(fid, executable: bool) -> (Memory, size)
  event changed(fid, seq, kind, name)
}
```

Each op names its fid; `walk` and `create` bind the result to a fid the client
chooses (which may be the same one). Operations run in order; the first failure
ends the batch and the reply carries the results before it and the failing
index. Effects already done stay done.

| Op | Semantics | Errors |
|---|---|---|
| walk(from, to, names[<=16]) | all names or nothing; result qids | notFound, notDirectory, badName, tooManyNames |
| stat(fid, fields) | qid, name, size, mtime ns, attributes | |
| readdir(fid, cursor, max, fields) | cursor = path of last entry given (0 = start), so removals shift nothing; page <= 256 entries / 32 KiB; `done` | notDirectory |
| read(fid, offset, max, flags) | <= 32 KiB. flags: `wait`, `pure` | isDirectory, unsupported |
| write(fid, offset, data, flags) | <= 32 KiB | unsupported, invalid |
| create(dir, to, name, kind, exclusive) | | exists, denied |
| remove(fid) | directory must be empty | notEmpty, denied |
| rename(fid, newdir_fid, name, replace) | atomic within one server volume `[changed: F-system-03]` | crossDevice, exists |
| setstat(fid, name?, mtime?, size?) | Plan 9 wstat; all or nothing | |
| setattr / delattr(fid, name, ...) | typed attributes; at most 1024 per node | |
| sync(fid) | durable on return; no-op where there is nothing to keep | io |
| watch(fid, since) | events from now, replaying after `since`; returns current seq | |
| export(fid) | capability to this node with these rights; for a service node, a connection to its protocol | |
| attenuate(fid, rights) | drop rights `[changed: F-system-06]` | |
| clunk(fid) | | |

Errors: notFound, notDirectory, isDirectory, exists, denied, badName,
tooManyNames, notEmpty, unsupported, invalid, io, tooManyOps, crossDevice,
noSpace, stale. One enum for Node and the filesystem, mapped 1:1 to errno and
to 9P strings `[changed: F-system-03]`.

Limits: 32 ops a batch; a reply that would exceed one message fails the op that
overflows it with `invalid`, checked before the op runs `[changed: F-system-12]`.

Rights: `read`, `write`, `create`, `remove`, `exec`, `attach`. Carried by fids
and capabilities; walking can only keep or lose them.

### 4.3 Names

A name is 1-255 bytes, UTF-8, without `/` or NUL, and not `.` or `..`. Servers
never see `..`; clients resolve paths lexically (Plan 9 cleanname). So a fid or
capability for a directory confines its holder to that subtree. There are no
symlinks or hard links. Names compare as bytes.

### 4.4 Waiting reads and streams

A file whose bytes come and go (console, pipe, `listen`, a plumber port):

- `read` with `wait`: the server holds the call until there are bytes; an empty
  result then means end of stream.
- `read` without `wait`: returns what is there; nothing there is `wouldBlock`.
- Same for `write` and space.

Waiting is asked for by flag, not inferred from the op being first in a batch
on the channel's own node `[changed: F-system-08]`. A held call is cancellable (§3.3).
`openAhead` becomes `walk + stat + read(pure)`: a `pure` read returns data only
if reading has no side effect and cannot wait, else an empty result.

### 4.5 Bulk

For more than one message's worth, a client attaches a ring pair to a fid
(D67): one Memory the client makes (not resizable or paged) holding SQ at 0,
CQ, data area; a Signal the client raises for the server and a Doorbell for the
client.

| Entry | Size | Fields |
|---|---|---|
| SQ | 40 | op u32 (1 read, 2 write), pad u32, tag u64, offset u64, length u64, data offset u64 |
| CQ | 16 | tag u64, status i32 (0 or Node error), count u32 |

Formats "NBSQ"/"NBCQ" v1 on the common ring. The server copies each SQ entry
out and frees the slot before acting, so a completion is never seen before its
slot is free; range-checks every entry against the data area; completes out of
order; holds stream entries until ready. Client default 16 entries x 128 KiB.
One ring a fid, gone with it. A write-behind file object must be finished
before drop (Vestra: `linear`), so a failed write is never silently lost
`[changed: F-system-13]`.

`memory(fid)` hands a file's contents as Memory (read/map; `executable` only
from a server whose files may run).

### 4.6 Watch

A watcher gets ordered changes (created, removed, modified, overflow). The
server never lets a slow reader cost it: keep at most N unsent per watcher
(N = what the event ring holds, 48 in the original), replace the rest with one
`overflow`, meaning "look again". `since` replays a bounded per-node log and
emits `overflow` if it no longer reaches back. seq and qid paths are per server
instance; after a restart the watcher gets `stale` and must re-walk, re-watch
and re-list. The client library does this and synthesizes `overflow`
`[changed: F-system-09]`.

### 4.7 Server library (NodeTree)

In-memory tree that services publish: directories, byte files, text files
(rendered on each read; `ctl` takes one command per write), Memory files
(read-only, writable fixed size, or growable to a capacity), device files
(length + read/write callbacks), service nodes, streams (shared or per-open),
and refreshable directories (/proc). Client-creatable directories are bounded:
4096 nodes, depth 32, 1 MiB a file by default. Teardown is iterative
(recursion on client-built depth overflowed stacks elsewhere, review.md).

A server implements fids and rights itself; no service is allowed to answer
`unsupported` to them.

There is **no server-side mount**: a tree does not forward batches into another
service (the original's `Remote`, forwarding threads and D135) `[changed: F-system-05]`.
Composition is done in the client's namespace (§5). The exceptions that hand out
other services (`/srv`, devmgr's driver trees) return a capability (`export`
of a mount-point node replies "continue there" with a handle) and the client
library walks on. This is inferred to suffice; see open question 1.

## 5. Namespaces

Per process, client-side, no global root (architecture §4).

```
Namespace = map(path -> Mount)          longest mounted prefix wins
Mount     = ordered [Member], 1..8      a union
Member    = (root: Capability, subpath, rights, create: bool)
```

| Call | Semantics |
|---|---|
| mount(cap, path, replace/before/after, create) | refused if sealed |
| bind(source_path, path, placement, create) | adds what source names now; allowed when sealed (attaches nothing new) |
| unmount(path) | |
| seal() | no further `mount`; inherited (Plan 9 RFNOMNT) |
| open(path) / openFile | members tried in order; only notFound/notDirectory falls through |
| create(path) | at the mount point itself: first member marked create, else cantCreate; deeper: first member holding the parent |
| list(path) | union of members' entries, first wins a name, plus directories for mount points below |
| clone() | copies handles; no IPC `[changed: F-system-05]` |

Directories that exist only because something is mounted below them (`/`,
`/svc`) are real to open, stat and list: the library synthesizes them, so a
namespace can be exported whole `[changed: F-system-10]`.

Conventional paths: `/bin`, `/lib`, `/env`, `/dev`, `/net`, `/proc`, `/data`,
`/svc/<name>` (services granted), `/srv` (session board), `/n/...` (imports),
`/mnt/term`, `/mnt/plumb`.

### 5.1 Surviving a server restart `[changed: F-system-05]`

One mechanism. A member holds the service's **durable root capability** (its
endpoint, which the launcher makes once and keeps across instances) plus a
subpath. On a `stale` or `gone` failure the library attaches a new session,
walks the subpath (the launcher mints the badge, so identity and grants
survive), and:

- retries the batch once if every op is side-effect free (walk, stat, readdir,
  read of a non-stream), or if the kernel says it never ran;
- otherwise returns `stale` to the caller.

Fids and watches from the old instance are gone (`stale`). Reconnection is
client to endpoint, with identity intact: the badge's cookie names a grant
record the launcher holds, and a restarted server asks for the table. A confined
subtree is a grant record (path, rights), not a path in the badge.

State: `attached -> (stale) -> reattaching -> attached | failed(notFound)`.

### 5.2 /srv

A board on which a session's programs post capabilities by name. A post belongs
to the posting connection (only it can withdraw), and vanishes when the posted
server dies, so a restarted server can repost. Names are exclusive (`exists`).

## 6. 9P: the tree between machines

Plan 9's 9P2000 is the core; extensions are new message types negotiated as
`9P2000.vx` (D78, D151). No `.L` (D150). The one network front door is `gate`
([services §3.3](services.md)): one program, one handshake, a service selector.
This section is only the 9P mapping behind its `export` service.

- Encoding: `size[4] type[1] tag[2] ...`, standard 9P2000 T/R 100-127.
  msize = min of both, >= 256, default offer 65560; a read/write carries <= msize-24.
- Refuse a message unless it is exactly one message: bad size, trailing bytes,
  > 16 walk names, unknown type, string with NUL or bad UTF-8.
- Owners are strings; every file `none`, files 0664, directories 0775, until
  Node grows modes. A wstat may change name, mtime, length; muid ignored
  (Linux v9fs sends it); all-"don't touch" wstat = sync. Errors are Plan 9
  strings in the spellings v9fs maps to errno.
- Security, prologue, trust list and the plain listener are defined in
  [services §3.3](services.md). An export never serves fs's `ctl`/`status`.

| vx message | Numbers | Body |
|---|---|---|
| Trename/Rrename | 128/129 | fid[4] newdirfid[4] name[s] |
| Tgetattrs/R | 130/131 | fid[4] -> n[2] n*(name[s] kind[1] value[4+v]) |
| Tsetattr/R | 132/133 | fid[4] name[s] kind[1] value[4+v] |
| Tdelattr/R | 134/135 | fid[4] name[s] |

An unknown vx T-message gets `Rerror "unknown message"` and the client stops
using it on that connection. Watch, query, lease: sketched in D151, not built.

**Mapping.** 9P fid = Node fid, one for one (the original's channel-per-fid and
three fids per imported channel go). Twalk -> walk, Topen(trunc) -> setstat
size 0, Twstat -> setstat/sync, Trename -> rename, Tflush -> cancel: **Tflush
must not wait for the flushed read** `[changed: F-system-07]`. Export runs
blocking reads and writes off the dispatcher and preserves order for writes.
Import reads ahead up to 4 blocks on files with a length, never on devices;
drops read-ahead on any write through the same import.

Unsupported on imports (as original): watch, memory (so no program runs from an
import).

pjdfstest over Linux v9fs stays the conformance check; failures needing
symlinks, special files, numeric ids, modes, atime/ns are recorded as outside
(docs/v9fs-conformance.md).

## 7. Processes and program launch

### 7.1 Starting a program (one path) `[changed: F-system-15]`

`start(executable: Memory, startup: Startup) -> Process`:

1. create domain; 2. map the root image from the parent's side, W^X (the root
loads the program and its libraries, §11.2); 3. write the startup block into a Memory, map read-only; 4. grant
handles; 5. register with the launcher (handle for faults, listing, kill);
6. start one thread with the block's address.

Executable memory comes from the server that holds the file (`memory(exec)`),
so starting a program needs no general right to make memory runnable
`[changed: F-system-17]`. bootfs, the launcher (for volume apps) and dev push
are the only producers: they copy into a new executable Memory, write it
through their own mapping, and give out handles without MAP_WRITE.

The startup block (little-endian): twelve u32 header (magic "ATHS", version,
size, handle count/offset, argument, names counts/offsets, cwd index), 16 bytes
per handle (info u32 = type | arg<<16, 0, handle u64), NUL-terminated strings.

| Handle type | Carries |
|---|---|
| nsDir(i) | a namespace member at names[i], with placement and create in the info word |
| export | the endpoint this program serves |
| srvBoard, launcher, trace region, clock, ... | granted authority |
| fd(n) | stdio |
| status | exit-record page |

There is no environment list in the block: the environment is `/env` alone
(D81), one tree per group, served by the launcher; a variable's value is
NUL-terminated list elements `[changed: F-system-18]`. Arguments start with the
program's name. cwd is a path, inherited.

A child of a shell gets its parent's namespace (copied handles) and stdio.
`posix_spawn` supports file actions for stdio; there is no fork
`[changed: F-system-19]`.

### 7.2 Ending

One exit record: `{code u64, message <= 127 bytes, cause: exit | note | fault | killed}`,
read by the parent from the process handle `[changed: F-system-20]`. The kernel
gives the code and cause (`info`, `kill(code)`); the message is written by the
runtime into a user-space status page (D72). There is no kernel exit string.

Notes (D87): a queue of 5 texts of <= 127 bytes per process. Untaken note kills
with the note as message; a process that called `notify` handles them on a
thread. `interrupt` to a terminal's foreground group must work; the original
never completed delivery on Athanor `[changed: F-system-21]`. The launcher delivers
it to a process group, which is a launcher concept. A terminal is a
system-layer protocol (two byte-stream rings and an event queue), not a kernel
object. A blocked call is
not interrupted by the kernel; the runtime cancels its pending IPC (§3.3).

### 7.3 The launcher

userboot is the first user process and starts it: the launcher is the first
service. It reads all manifests, validates them against each other (any
unknown directive, duplicate name, or use of a non-exporting service stops
boot with file and line), starts services in dependency order, supervises.
Restart policy and counters are one supervision library, used by the launcher
for services and by devmgr for drivers. It keeps each service's endpoint and
mints its badges (it holds REPLY). It holds the root lease only long enough to derive the few narrow leases that
manifests name (memory pressure for `fs`, trace) and give it to the one hardware service.
Policy and kernel backing are separate modules; policy is host-testable.

**Manifest** (one directive a line, `#` comments, `service` first; parsed by §14):

| Group | Directives |
|---|---|
| identity | service, program, arg, env, describe, group, icon |
| serving | export [per-client], srv |
| loading | loads (serve this app's `lib/` and `hot/` at `/svc/hot`, §11.7), push (may mount pushed overlays) |
| wiring | use S [as N] [optional]; mount PATH S[/sub] [before,after] [create] [optional]; grant S words |
| lifecycle | restart never,on-failure,always; early; until; shutdown FILE TEXT; app LABEL; preferences; test; stack N; priority N |
| authority | one `resource <name>` directive for every kernel right (mmio, iommu, msi, power, clock, profile, gpupriority, cpucontrol, pressure, info, tracing, debuglog, bootdata, bootfs, launcher, machine, programs) `[changed: F-system-22]` |

Volume apps (`apps/<name>/{manifest,bin,grants}`, D188) may use only the
program's-own directives; services they `use` or `mount` must be in an install
record **the app cannot write**, which also binds a hash of the program
`[changed: F-system-23]`.

**Service state.**

```
absent -> starting -> running -> exited(code) -> starting (by policy)
                 \-> failed            exited -> failed (restart limit)
stopped (app not started) <-> starting
rebuild (binary built for another system)
```

Invariants:
- An end notice carries (service, instance); an end of a non-current instance is ignored.
- A service is **ready when it answers** its first call on its export; its death also ends the wait. No separate ready protocol.
- Dependents start after their dependencies are ready; one dependency that never answers holds only its users, is logged once, and is killed after a deadline `[changed: F-system-24]`.
- Restart: policy, then at most 5 restarts in 30 s, with exponential backoff, then `failed` `[changed: F-system-25]`. `restart` by command ignores policy and is not counted. An `end`ed service is never restarted by policy.
- A restart that fails because a dependency was down is retried when another service becomes ready.
- While a service is down its endpoint is held by the launcher and answers `stale`; clients do not block forever.
- A service's end releases all it was handed before the next instance starts.
- The hardware service is never simply killed: on its fault, keep it frozen, record, ask it to quiesce, reset the machine; kill/restart of it are refused.
- A locked part of a tree (encrypted volume) must not block boot: the mount is given at once and the first use waits. With durable capabilities this is the fs server holding the walk, not launcher machinery `[changed: F-system-05]`.
- Domain ends (`domain watch`, DOMAIN_GONE notices), faults and child registrations all arrive on one endpoint, so there is no 62-service limit `[changed: F-system-26]`. A fault call carries a thread handle for the registers.
- Images that can be pushed carry the remote set ([remote-loop](../architecture/remote-loop.md)), started before anything it does not depend on.

**Faults.** The launcher is the fault handler of every domain: records
registers, backtrace, code map; ends the domain with code 0x46; policy applies.
It is the only writer of crash records (there is no `crash` service and no
hold); they are kept in memory until the volume answers.

**Its tree** (`/svc/launcher`, granted by manifest): `status` (NAME STATE
restarts N), `apps`, `about`, `memory`, `crash`, `trace/*`, `ctl` (kill,
restart, start APP [args], install, remove). A `start`-only variant exists.
`/proc/<pid>/{status,args,ctl,note,notepg,jobs}` and `cpu`, `memory`, served by
the launcher. `ctl` takes `kill`; there is no `stop` or `start` in v1.
`/svc/machine`: `ctl` takes `reboot [other]`, poweroff, warmboot; `warm/{kernel,bootfs}`.

**Per-client services** (`export per-client`): the launcher alone reaches the
root; for each user it calls `Clients.open(client, grants, server_end)` so the
service knows who asks.

**Shutdown.** Before ending anything, write each `shutdown` line, last started
first, waiting until answered or the service ends (cap 60 s), with the waiter
threads and sessions made in advance so a restart works when out of memory.
Quiesce DMA before reset or warm boot. The remote set is stopped last, and a refused warm boot or reboot restarts what was stopped or resets ([remote-loop](../architecture/remote-loop.md) R8).

Not carried: on-demand start (D99, never built; open question 2) and memory-pressure kill bands (decision 20).

## 8. fdio: POSIX over Node

Not in v1 unless the Vestra standard library uses it (§10). A descriptor = (fid, offset, flags). Paths cleaned lexically
against cwd. fds 0-2 (and any inherited) are stream rings and are never reused
for files.

| POSIX | Node |
|---|---|
| open | walk+stat+read(pure) in one batch; O_CREAT/O_EXCL = create; O_TRUNC = setstat |
| read/write/pread/pwrite | ops; after a second full-size transfer on a file with a length, attach a ring |
| stat/readdir/opendir | stat, readdir; "." and ".." listed first |
| rename | rename op, atomic replace `[changed: F-system-11]`; EXDEV across mounts |
| ftruncate, fsync | setstat, sync |
| unlink, rmdir, mkdir | remove, create |
| posix_spawn, waitpid | §7 |

Fixed answers: modes 0644/0755, no owners, links, symlinks; one timestamp.
Exit waits for all write-behind. No BSD sockets, poll or select (D178): network
is `dial/announce/listen/accept` over `/net`.

Whether an open file survives unlink is the server's property; state it in the
filesystem design (read: true on fs, false on other trees).

## 9. Budgets (system layer)

Limits are only in [platform §5](platform.md). Rows for this layer:
`kernel.ipc_rtt`, `sys.spawn_to_main`, `ns.clone_calls`, `sys.open_read_close`,
`sys.copy_64m`, `gate.tread_4k`, `services.rss`, `app.first_frame`. A row
reports; until RC1 stabilisation only a broken build blocks a merge (decision
14) `[changed: F-system-27]`.

Hardware facts in this layer: none worth keeping beyond the kernel's. The
original's arm64 short-String and closure workarounds are compiler faults and
do not carry over.

## Open questions for the owner (sections 1-9)

1. Drop server-side mounts (devmgr's and `/srv`'s forwarding) for client-side "continue there"?
2. Keep on-demand start as a goal? Recommendation: no, until a board needs it. (Pressure bands: decided, 20: no kill bands.)
3. One open object (fid) with capabilities only for delegation: recommended yes.
4. Node rights (read-only attenuation) from the first version: recommended yes. Owners and modes: recommended never, on device.
5. Replace hashed ordinals plus schema hash with declared numbers? Recommendation: keep hashes.
6. Call deadlines: recommended default deadline on control calls, none on explicit waiting reads.

## 10. C support (libc)

**Not a v1 work item** (decision 3): there is no C or C++ only because Vulkan is
delayed, and this is revisited when Vulkan returns. Kept as a note.

**Purpose.** Run ported C/C++ code (glmark2, CTS, libc++). Native Vestra programs do not link it: allocation, formatting, math, threads and files come from the Vestra libraries. Build it only when the first port is scheduled [changed: F-system-101].

**Out:** signals, locales beyond "C", wide/multibyte text, BSD sockets (D178), fork.

**Read in the original** (`system/libc`, about 11k lines of Swift + C): string, stdlib, stdio, own libm, correctly rounded strtod/printf (x87 and binary128 long double), pthreads over futexes, C locale, strftime, sscanf, FILE streams, getopt, setjmp; glibc differential tests; CPU-tier memcpy dispatch (D128).

| Concern | Clean design |
|---|---|
| Layering | libc is a thin C ABI over the native runtime: one heap, one lock/futex, one float formatter/parser, one memcpy. No second implementation of any of them |
| Files | One libc; file calls go to the native file layer (the fd table) linked in. No weak ENOENT stubs overridden by another library [changed: F-system-102] |
| stderr | `stderr` is its own descriptor for every stdio entry, including fprintf [changed: F-system-103] |
| errno | Per thread; keep Linux numbers (ports assume them; `include/errno.h`) |
| pthread objects | All-zero is a default object; static initializers are zeros (kept) |
| Thread identity | Every thread has a unique id that needs no allocation (from the thread block), so recursive/error-check mutexes never share an owner [changed: F-system-104] |
| FILE | Each stream has a lock (original has none) |
| Math | Exact functions bit-exact; transcendentals within 1 ulp; no errno or FP exceptions |

**Behaviour.** Thread exit: run key destructors (max 4 iterations, 128 keys), publish result; joiner frees record and stack; a detached thread frees its own. Mutex word: 0 free, 1 held, 2 held with waiters.

**Budgets/checks.** memcpy per tier must beat baseline on a named budget before it ships (D128; `ring.per_1000_slots`). Differential tests against a reference libc on the host, seeded.

**Hardware facts.** Dispatch table written before any initializer, then read-only (`native/dispatch.c`). x86-64-v3 copies won at tiers 2 and 3 only (`native/tiers.c`). ELF TLS: amd64 variant II; arm64/rv64 variant I, 16-byte gap on arm64 (`system/sys/floor/Thread.swift`).

**Open.** Which ports need a libc, if any? Does Vestra's `@extern("C")` plus its own runtime cover them?

## 11. Program linking and loading

**Decided by the owner, 2026-12-27:** VectraOS has shared libraries and in-process hot reload from the first version. "shared libraries and hot reload are what makes it hackable." This section is the one loader design; desktop §3.11 and storage §4.8 refer to it. `[changed: F-system-105]`

**The model is Vestra's** (decision 33). Loading, hashes, package homes, exports and the reload of modules follow `Vestra2/docs/07-dynamic-linking.md` (a second draft, not yet part of SPEC) and SPEC §13.1. VectraOS differs in two places: one set of runtime symbols in the root (§11.1), and **libraries reload too** (§11.11). As first applied, decision 33 made a library loaded with a program change only by restarting the program. The owner was not told of that and did not intend it; the requirement above wins. Everything else of docs/07 is kept: one home for each package, one interface hash, every check before anything runs, no unload, no load-time code. What Vestra must change for it is V-23 to V-30 in [vestra-requirements.md](../architecture/vestra-requirements.md).

**Purpose.** Turn ELF images into a running program, share what can be shared, and put new code into running processes while their state stays where it is. The case that must work: edit a function body in the toolkit, and every running app picks it up.

**Not goals.** No stable ABI: an interface does not outlive a compiler version, everything is rebuilt together and the loader refuses a mismatch. No lazy binding, interposition, search path, C `dlopen`, unload (§11.10) or state migration. A layout never changes under a running process (§11.11 says why). What Vestra and vestrac must provide is in [vestra-requirements.md](../architecture/vestra-requirements.md); none of it exists yet.

### 11.1 Images

One format: ELF64 `ET_DYN`, position-independent. An image holds one or more packages; a manifest gives its kind.

| Kind | Is | Loaded | Replaced while running |
|---|---|---|---|
| root (`lib/root`) | entry, the loader (`ld`), heap, thread creation, TLS, panic handler, the compiler's runtime symbols, the image registry | at start | no |
| program | the host: `main` and the loop that never returns | at start | no: `main` never returns, so new code for it would never be entered |
| library | code shared by many programs (std, ipc, ui, text, theme, ...), or an app's own packages | with the program | **yes, by generation** (§11.11), in every process that has it. `reload = "never"` in its manifest opts out |
| loadable | an extension opened by a program | at run time | no |
| reloadable | an app's live code, or an extension that is edited while it runs | at run time | yes, by opening the new file (§11.11) |

A **module** is a loadable or reloadable image. There is one heap, one thread list and one panic handler per process, all in the root, which plays the part of the executable in docs/07. The runtime symbols (`memcpy` and the rest) are defined once, in the root, and imported; docs/07 hides a set in each image, and this is the one difference. The loader, boot stage, kernel, userboot and bootfs are static, since they run before anything can serve a library, and so is the remote set ([platform §7.1](platform.md)), so that a session depends on no library. Any other program may link statically; dynamic is the default. To hot reload an app, keep `main` thin and put everything else in the app's own library or in reloadable modules; release builds are the same shape, so there is no second build path.

### 11.2 One loader, inside the process

The spawner maps only the root (a static PIE with relative relocations, parsed by `lib/elf`) and passes the program's image in the startup block. `ld` in the root maps and binds the program and its libraries. Start and run-time load are the same code, and the registry is complete from the first instruction. `[changed: F-desktop-35]` (The original bound at start in the parent and `dlopen` inside the child: two paths, and the second's objects were missing from the object list.)

Steps for any load: **read and check** (every check is made from tables in the file, on a read-only mapping, before any of it is mapped for running; §11.3-11.4); **map** segments; **bind**; seal RELRO; **publish** in the registry and emit a load event (`/proc`, debugger, trace). A failed load leaves nothing behind. Images loaded with the program are all found, checked and bound before `main`; if anything is wrong the program does not start.

### 11.3 Format, homes and exports

| Item | Rule |
|---|---|
| Lookup | two-level: an import names its image and the item, and a symbol of the same name elsewhere is never used. Load order never changes meaning. Missing is an error |
| Dependencies | a DAG; the build refuses cycles. A module may import libraries and the root, never another module |
| Binding | all at load; the table is read-only afterwards |
| Relocations | RELA only: relative, absolute, GOT, PLT, TLS module and offset. Refused by name: REL, text relocations, COPY, IFUNC, anything else |
| Initializers | **none.** Vestra statics are built at compile time (SPEC §4.3). An image with `DT_INIT`, an init or preinit array, or a fini array is refused. So loading runs no code of the loaded image `[changed: F-desktop-28]` |
| Segments | W^X; data is a private copy; RELRO is read-only before publish |
| Layout | random base per image, guard pages |

**One home for each package.** Each loaded package has one home, the image that holds its code and its `static`s; others import it from there. The build refuses a set of images that puts one package in two of them, and so does the loader. The exception: a package that declares no `static` of any kind may be copied into several images, if all copies are the same build (equal hashes over source, configuration and compiler). Two copies of a `static` guard would mint one capability twice; two builds of one type would disagree about its private fields.

**Conformances.** There is at most one conformance of a type constructor to a protocol in a program. An image lists each it defines whose type or protocol has its home elsewhere, and the loader refuses a second.

**Exports** are SPEC §13.1's: a library's manifest lists the packages it exports, and the **interface** of an exported package is every `public` item, the conformances between interface types and protocols, and whatever the bodies below reach. There is no `@export` (docs/07 dropped it). Generic functions, `comptime func`s, default arguments and `@inline(.always)` functions are **source**: each user compiles its own copy. Every other body is **opaque**: compiled once, in its image, with nothing inlined or inferred from it elsewhere. An opaque interface function that suspends declares `@stack(max: N)`, and callers count that budget and not the computed need.

**Slots.** Every call to an opaque interface function of a library goes through one word in a table of the calling image, which the loader fills. That holds for calls from inside the library too: an interface function is opaque to its own image, is never inlined into it, and a fiber that calls one counts its budget. Calls to anything else in the image are direct. A library reaches its own changeable `static`s (those that are or hold an `Atomic` or `RawCell`, and `@noinit` ones) and the accessors of its `@thread_local`s through such words as well. This is what lets the loader put a new generation under running code (§11.11). An image built `reload = "never"`, a module, the program and a static program call and address directly.

### 11.4 Interface hashes

The build writes an **interface file** for each exported package and one hash over it. Nothing is hand-maintained.

The file holds everything a user's compiled code relies on: every interface signature with its promises; every source body; every type a user can hold (kind, fields or cases with types and offsets, size, alignment, asserted conformances, the `@nopanic` and `@without` marks of its `deinit`), private parts included, down through every type held by value; protocols, conformances and `const` values; the compiler's ABI number, the target and its fiber reserve, the baseline CPU features, the profile's stack factor and whole-build settings such as `@nofp`; and the hashes of the interfaces and copied packages it builds on.

| Check | What | When |
|---|---|---|
| **interface hash** | each import records the hash it was built against. Any difference is refused, even a harmless one such as a new function | every import, at load |
| **type of a found function** | the complete type, down to layouts `[changed: F-desktop-25]` | `find` (§11.8) |
| **build stamp** | target and kernel interface (not part of docs/07: it guards the kernel boundary, [platform §7.2](platform.md)) | every image, against the running system |
| **generation record** | the library's declaration table, static table and package classes against what the process already runs (§11.11) | a new generation of a library |

The layout of a type depends only on its declaration, the target and the ABI number. The hashes guard against accidents, not forgery. A refusal names the image, the import and the two hashes, and the tools compare the two interface files to say what changed: `editor: built against another ui; rebuild it`. A system update therefore leaves installed apps "rebuild needed" until rebuilt. That is accepted: there is no ABI. A body edit that changes no interface leaves the hash alone, so one library file can be replaced by itself, for the next process that starts and under the ones that run (§11.11).

### 11.5 Thread-local storage

`@thread_local` is allowed in the program and in the images loaded with it. A loadable or reloadable image declares none: the build refuses it, and so does the loader. A new generation of a library keeps the thread-locals it had, in the same storage, and may not add one (§11.11). The thread-local layout is therefore fixed before `main`; the root creates all threads and gives each its blocks at creation, and the linker may relax accesses to fixed offsets. Access never allocates, locks or fails. A module that needs per-thread state gets it from its host. `[changed: F-desktop-72]`

### 11.6 Memory, sharing and who may make code

- No mapping is writable and executable (kernel §2.5). Loading and reloading need **no** executable-memory authority: a process maps memory that is already executable.
- Only MINT_EXEC holders make it: **bootfs** (the boot image), the **launcher** (volume apps), **dev push**. Each copies the file into a new exec Memory, finishes writing, and gives out handles without MAP_WRITE.
- Each producer keeps one object per content hash and hands the same object to everyone, so text and read-only data are shared by all processes, however started. `[changed: F-system-120]` (The original shared only among children of one starter.)
- Data, GOT and RELRO are private per process.
- The kernel synchronizes the instruction cache on the exec map, and guarantees that no core running the domain can execute a stale instruction there (kernel §3.5).

### 11.7 Who may load into whom

**A process loads only into itself.** There is no call to load into another; a debugger can read and write data but cannot make code. A process can load what its namespace serves as executable:

| Source | Served by | Reaches |
|---|---|---|
| `/lib` | bootfs | every program |
| an app's `apps/<name>/{lib,hot}` at `/svc/hot` | launcher, from files marked executable | that app only |
| a pushed overlay mounted before `/lib` or `/svc/hot` | dev push | only processes whose namespace holder has the `push` right mount it |

A manifest without `loads` gets no `/svc/hot` `[changed: F-desktop-29]`. In the language, loading takes the `Load` capability (`Load.trusted() using Extern`), so a package that must not load code forbids `Load`. Loaded code has the whole authority of the process: capability rows and `forbid` are compile-time source checks and do not confine an image at run time. So a module is as trusted as its host. Untrusted extensions remain possible as separate processes, by choice of the host, not by rule. User-built modules may enter trusted processes only as §11.14 says (decision 18).

### 11.8 Loading at run time

A library over the loader, not a kernel call.

| Operation | Semantics |
|---|---|
| `Image.open(path) using Load throws(LoadError)` | read, check, map, bind and publish. A file whose content is already loaded gives the loaded image |
| `image.find(name) throws(LoadError) -> F` | the exported function of that name, if its complete type is exactly `F`. The result is an `fn`: it may be stored anywhere and carries every promise in its type |
| `Images.changes` | a wait source of the root: a new generation of a library this process loaded is waiting |
| `Images.apply() -> Report` | checks and takes what is waiting, a set whole or not at all (§11.11). Refusals are in the report |

A module with many entry points exports one function that returns a struct of `fn`s. The types in those signatures have their home on the host's side: in an image loaded with the program, or in a copied package. `LoadError` has a case for each reason (`notFound, denied, badFormat(what), stamp, interface(import), home(package), conformance, rule(which), entryType, unresolved(symbol), declaration(name), staticChanged(name), threadLocal(name), trusted(package), epoch(package), noMemory, tooMany`).

### 11.9 Trigger

A build writes the new file under another name and renames it over the old. `vx reload <target>` (through `push`) sends **every image whose content differs** as one set, with a list of its members.

- **Libraries.** The root watches the path of every library it loaded (a Node watch, no polling) and raises `Images.changes`. The standard loops, the dispatcher (§3.4) and the kit's, wait on it and call `Images.apply()` between turns. A program with a loop of its own does the same two things; one that never does keeps the code it started with, and `vx` lists it as needing a restart.
- **Modules.** A host that reloads watches its module's path as a source on its loop, opens the new file, finds its functions and uses them from its next turn.

No thread is stopped, and there is no reload point or commit step. `vx reload` compares the new images with the generation records of what runs **before it sends**, so an edit that cannot go in live is reported on the host with its reason and the processes that must restart; `--restart` restarts them. Afterwards it reads each process's registry and reports which took the set.

### 11.10 No unload

Images are never unmapped while the process lives, retired generations of a library included. `StrConst`, `fn`, `dyn` witness tables and static spans may be stored anywhere and outlive the generation that made them (SPEC §5.4), and nothing can find them all. Old text is clean and shared; the cost is mostly data pages. The registry reports generations and bytes; past 64 generations or 256 MiB of retired images, further loads are refused until restart. A **refused** image is unmapped at once: nothing ran, so nothing points into it.

### 11.11 Hot reload

New code is mapped beside the old and both stay. Nothing is stopped, moved or rewritten, and every check is made from tables before any instruction of the new code runs. There are two forms on the one loader:

| | Replaces | Taken by | Rules |
|---|---|---|---|
| **generation** | a library loaded with the program, in every process that has it | the root, through `Images.apply()` (§11.9) | G1 to G5 below |
| **reloadable module** | an image the program opened itself | the host, through `Image.open` and `find` | docs/07's three, below |

#### Generations of a library

**The obstacle.** docs/07 makes a module safe to reload by keeping everything that matters out of it: no changeable `static`, no type it shares, no foreign conformance. A library cannot be written that way. Its packages own `static`s, declare the types every user holds, and have frames, fibers and `fn`s inside them at any moment. So a generation is made safe the other way: **the loader proves that old and new agree on everything except opaque bodies and constant data.** Then the two are one package with one home, as two copies of one build are (SPEC §13.1, copied packages), and running one beside the other is running one program.

| Obstacle | Answer |
|---|---|
| a `static` has one home | G3: new code is bound to the **old storage**. The home is the package's storage, and generations share it |
| old and new code run together | they agree on every type, signature and static (G1 to G3), so any interleaving is well typed |
| `fn`, `dyn` tables and `StrConst` outlive a generation | no unload (§11.10). They stay valid and mean the old code and data |
| generic and inlined copies live in users | they are part of the interface: editing one changes the hash (G1), so it is refused and the users are rebuilt |
| types are shared between images; a user holds a struct by value | every declaration that existed must be unchanged, private fields and private types included (G1, G2) |
| the interface hash covers private layouts of public types only | G2 adds the types no user can name: a value of one may sit in the heap behind a public one |
| frames, threads and fibers inside old code | they finish there. Their calls to interface functions go through slots (§11.3) and reach the new code; budgets are unchanged because they are in the interface |

**The checks.** A new generation is the same image name, the same packages, the same compiler and settings. Besides checks 1 to 4 below:

| | Rule | Why |
|---|---|---|
| G1 | the interface hash of every exported package is equal | every user stays bound as it was built: signatures, layouts held by value, source bodies copied into users, budgets, `const`s |
| G2 | every type and protocol of its packages, at any visibility, that an earlier generation declared under the same name has the same definition (kind, fields or cases with types and offsets, size, alignment, markers, `deinit` and its promises, requirements). New names are free. A name once used in a process keeps its meaning until the process ends | a value made by old code must be read as the same type by new code |
| G3 | every `static` whose name was used has the same type and the same class. A changeable, `@noinit` or `@thread_local` one is bound to the storage it already has. An immutable one is new in each generation. A new `static` gets storage in the generation that brings it; a new `@thread_local` is refused (§11.5); a removed one is left alone | one storage for each static, so a guard is not minted twice and no counter forks |
| G4 | the conformances it lists are the ones it listed, plus any for new types | one conformance in a program (§11.3) |
| G5 | a **trusted** package (below) is replaced only if its manifest says `reload = "asserted"` and its `epoch` is unchanged | the compiler cannot check what unchecked code relies on |

**Plain and trusted packages.** A package is *plain* if `vestra audit --unsafe` lists nothing in it: no discharge of `RawMemory`, `Mmio`, `Asm` or `Extern`, no `@asserted` marker, in opaque or source bodies. For a plain package the checks are the whole argument: its bodies are type-checked against the same declarations, and safe code cannot break memory safety whatever values it finds. A package with unchecked code is *trusted*: its safety rests on what its own bodies keep true of its private data (a length within a capacity, a lock protocol, a guard taken once), and a new body may keep something else true. No check can see that. So a trusted package is refused unless its author asserts, in the manifest, that data written by any generation is valid for every other and that old and new bodies may interleave. An edit that breaks the assertion raises `epoch`, which forces a restart. The default is refusal. (Question 44; the answer assumed here is the recommended one.) Keep unchecked code in small packages of their own, so the rest of a library stays plain.

**Taking a generation**, on the thread that calls `Images.apply()`:

1. read and check the whole set on read-only mappings; one refusal refuses the set for this process;
2. map each new image; bind its imports, and bind its static slots to the storage already there (G3) or to its own data for new statics; seal;
3. publish the generation in the registry, with a load event;
4. **rebind**: in every mapped image, retired generations included, store the new address in each slot that names an interface function, immutable `static` or witness table of the library (one atomic word each; the table is unsealed and sealed again by the root);
5. raise a `generation` event on the loop, so a kit app lays out and draws everything again.

A new process simply starts with the newest file.

**What picks the new code up, and when.**

| Thing | After a generation is taken |
|---|---|
| a call to a `public` function or method of the library, from any image, the old generation included | new code, from the next call |
| a function that was running | finishes as the old version, and the private functions it calls are the old ones |
| a thread or fiber whose loop never returns | old loop; new code at each interface function it calls. Its step should be `public` |
| `deinit` and conformance methods of the library's types | new code, on old and new values alike |
| changeable `static`s, thread-locals | same storage, same value. A changed initial value is reported and ignored |
| immutable `static`s | new value for new readers; views of the old one stay valid |
| stored `fn`s, closures and witness tables made by old code | stay valid and run old code until whoever holds them takes new ones |
| heap, handles, sessions, mappings, windows, threads | untouched |

Other threads may see an old and a new function within one operation. For plain packages that is safe for memory; it can be a wrong answer for one operation, and at worst a panic. The thread that applies the change sees none of it, because it is between turns.

**What reloads live, and what does not.**

| Edit to a library | Live | Why |
|---|---|---|
| the body of any function, method, `deinit` or conformance method that is not generic or inlined, in a plain package | yes | bodies are opaque |
| private functions: added, removed, signature changed | yes | called only within their own generation |
| the value of an immutable `static` (tables, strings, defaults) | yes | new in each generation |
| a new `static`, a new private type with its conformances | yes | nothing old can hold one |
| the same in a trusted package | if asserted (G5) | unchecked invariants |
| the initial value of a changeable `static` | loads; the running value stays | the storage is carried |
| a field, case, marker or `deinit` promise of any existing type, public or private | **no: restart** | values of the old layout are in the heap, on stacks and inside users' structs. They cannot all be found, so they cannot be converted |
| the type or class of an existing `static`; a new `@thread_local` | **no: restart** | one storage; the thread-local layout is fixed before `main` |
| anything in an interface: a `public` signature, an added or removed `public` item, a `const`, a `@stack` budget, the body of a generic, `@inline(.always)`, `comptime` or default-argument function and the private items it reaches | **no: rebuild the users, restart them** | copies are compiled into users, and the match is exact (docs/07 decision 1; question 45) |
| compiler, target, features, options, stack factor, the package list of the image | **no: restart** | another build |
| the root; `main` and its loop; a static program | **no: restart** | nothing would enter the new code |

Layout changes stay impossible, here and in the original. What changes is that they are refused with the reason before anything is sent (§11.9), and a restart is one flag.

**What a library author has to know.** Nothing for the common case: a library is replaceable unless it says otherwise.

1. A loop that never returns does its work through a `public` function.
2. To change with the library, behaviour is called, not stored: an `fn` or closure of the library kept in a long-lived object or a `static` stays the old one. `vestra audit --reload` lists the statics and types that can hold code.
3. A value meant to change live is a `static`, not a `const`.
4. A generic or inlined function is a thin shell over an ordinary one, or every edit to it costs a rebuild of its users.
5. Unchecked code lives in a small package that is asserted (G5) or accepts a restart.

#### Reloadable modules

A module is opened by its host, so a new build of it is a second image with the same packages. It obeys docs/07's three rules instead, checked by the build and again by the loader:

1. **It has no changeable or special `static`:** none that is or holds an `Atomic` or `RawCell`, and no `@thread_local`, `@noinit` or `@extern` one. All state is in what the host passes in. Constants are fine, and exist once in each generation.
2. **The types it shares with the host have their home elsewhere:** in the program or in a library loaded with it. A type of its own is a different type in each generation and cannot reach the state.
3. **It declares conformances only for its own types.**

| Thing | After a module reload |
|---|---|
| heap, handles, sessions, mappings, windows, threads | untouched |
| the host's state object, passed to the module | same object, same type |
| `static`s of the program and libraries | untouched |
| stored `fn`, `dyn`, closures into the old image | stay valid and run old code |
| a fiber suspended in old code | finishes there |

Any edit to a module reloads, trusted or not, because nothing of it outlives a call except what the rules allow. An edit to the state's type is an edit to the program or library that declares it, and follows that image's rules: `find` notices a module built against another layout and says so. A host that wants to go back keeps the previous `fn`.

#### Both

**There is no migration.** A program that wants its state across a restart writes it out and reads it back; the kit does this for apps (desktop §3.11).

A panic in new code is a panic: the process dies and supervision applies. For an app under development the launcher offers the last images that survived 10 s on restart. To go back, push the previous file: its content is already mapped, so the slots are rebound to it.

**Checks**, all before any instruction of the new code runs:

1. format, stamp, W^X, no initializers;
2. every import resolves with a matching interface hash;
3. one home for each package (§11.3); generations of one library are one home;
4. no second conformance;
5. a module declares no `@thread_local`, and a reloadable one keeps the three rules;
6. at `find`, the function's complete type matches;
7. G1: a generation's interface hashes are those it replaces;
8. G2: no declaration changed;
9. G3: no static changed type or class, and no new thread-local;
10. G4 and G5: conformances; trusted packages asserted, epoch unchanged.

**Refusal** keeps the old code running and reports: image, check number, names, both hashes and what to do (`ui: layout of ui.Node changed (field added): restart editor, tracker`). The report goes to the caller, the log, the registry and `vx reload`.

**What the argument rests on.** The interface files and generation records are what the compiler wrote (SPEC §15 already assumes that of interfaces); unchecked code keeps its contracts across generations where its package asserts it; and no discharge relies on a plain package's bodies staying the same while the program runs. The record must cover every type a later generation's code can meet: types without a name (closures, the hidden type of a `some` result) are held to be either in the interface or unreachable from another generation, and M00-2 has to prove that or add them to the record.

### 11.12 Faults of the original and their fixes

| Original | Here | Finding |
|---|---|---|
| Layout hash of top-level field names and type text; nested changes pass | exact interface match, private parts and held types included; no old bytes are reread as a new type | F-desktop-25 |
| Hot reload only in tier 0; no real app used it | one language tier; every program can | F-desktop-26 |
| `hot_frame(state, pixels...)` with one hard-coded frame struct | any exported function type | F-desktop-27 |
| Initializers ran before exports and hash were checked; refused images stayed mapped | no initializers; check, then map and run; refused is unmapped | F-desktop-28 |
| `reload` exec grant and `hot` both; 50 ms polling in the frame path | producers make code; change events | F-desktop-29 |
| Loaded images could not have TLS | still so, and now said: the host owns per-thread state | F-desktop-72 |
| Fixed 1 MiB state block; code looked up as raw C pointers by string | the host's own heap objects; `find` checks the type | F-desktop-73 |
| Only a program's own image reloaded; libraries could not be reloaded at all, and an image's globals were lost | libraries reload by generation, with their statics in place | F-desktop-73 |
| Parent-side binding and in-process `dlopen`; incomplete object list | one loader, one registry | F-desktop-35 |
| Flat global lookup, COPY relocations, program definitions win | two-level lookup | F-system-121 |
| Initializers under the loader lock (deadlock) | no initializers | F-system-105 |
| Exact build ID per library: a library could not change alone | interface hash | F-desktop-34 |

Kept from the original: bind all at load; W^X and RELRO; text filled once and never writable again; never run code of an image built for another system; write-then-rename.

### 11.13 Budgets and checks

Limits are in [platform §5](platform.md): `sys.spawn_to_main`,
`dl.bind_toolkit`, `dl.private_per_process`, `reload.edit_to_run`,
`reload.check_commit` (the time of `Image.open` and `find`, or of
`Images.apply()`), and `dl.slot_call` (what a call through a slot costs over a
direct one). They report. `reload.edit_to_run` for a library is measured to the
last process that takes it.

Tests to write: a nested-type layout change is refused; each check 1-10 has a
refusing image, and a canary proves none of its code ran; a module with a
changeable static or a thread-local is refused; old `fn`s and suspended fibers
run on after a reload; a second package home and a second conformance are
refused; fuzz the ELF, interface-table and generation-record parsers. For
generations: a body edit in a library reaches two running programs and a thread
whose loop never returns; a counter in a changeable static keeps counting
across three generations and a guard is not taken twice; a private type that
gains a field is refused, also when it is reached only through a `Box`; a
private function that changes signature is not called by old code; a changed
generic body is refused by check 7; a trusted package is refused without its
assertion and after an `epoch` change; threads call through slots while they
are rebound; a refused set leaves every member as it was; going back rebinds to
the mapped image.

### 11.14 Trusted processes, and what is open

- Decided (18): user-built (pushed) modules may load into the compositor and other trusted-path processes, only through the `push` right, with a lamp showing while any such module is loaded (images are not unloaded, so until the process restarts). A pushed generation of a library counts the same.
- Open (44): may a trusted package reload on its author's assertion? Assumed yes, opt-in (§11.11 G5).
- Open (45): should added `public` items and edits to generic bodies reload live? Assumed no for RC1 (§11.11).
- Open: is there an on-device compiler, or is `vx reload` always from a host? (desktop §7 Q9)

## 12. TLS 1.3 client

**Purpose.** HTTPS etc. for protocol services. A library in the service's process, not a file service; applications never link it (D190). Build it with its first consumer (webfs); the original has only a test user [changed: F-system-106].

**Out:** server side, TLS <= 1.2, 0-RTT, resumption, client certificates, HelloRetryRequest, revocation, CT, name constraints.

**Shape.** Sans-IO core (`bytes in -> bytes to send + plaintext`), blocking wrapper over a byte-stream transport. In Vestra: the connection owns the transport (affine), keys are zeroed on drop, and `using` rows name the CSPRNG and clock; the caller does not pass entropy bytes or a time integer [changed: F-system-107].

| Call | Semantics |
|---|---|
| connect(transport, server_name, alpn, trust) | full 1-RTT handshake; on failure sends the matching alert, then errors |
| read(max) | empty only after close_notify; EOF without it is `transport` (truncation) |
| write(bytes) | records of <= 16384 |
| close() | close_notify; idempotent |
| sans-IO | hello, receive, seal, close_notify, fatal_alert |

**Profile.** Suites AES-128-GCM-SHA256, CHACHA20-POLY1305-SHA256. Groups x25519 and secp256r1, both shares in the first flight. CertificateVerify: ecdsa_secp256r1_sha256, rsa_pss_rsae_sha256/384/512. Certificate signatures: PKCS#1 v1.5 and ECDSA with SHA-256/384/512; issuer keys RSA (1024-4096) or P-256. Worth deciding: add P-384 and AES-256-GCM (public CA chains use them; original fails with unsupportedKey).

**State machine.** start -> server_hello -> encrypted_extensions -> [certificate_request] -> certificate -> certificate_verify -> finished -> established -> closed. Keys change at ServerHello, Finished and KeyUpdate; no handshake bytes may follow any of the three in the same record [changed: F-system-108]. Unsolicited extensions are fatal. NewSessionTicket is dropped. KeyUpdate followed, answered when requested.

**Limits.** record <= 16384+256; handshake message <= 256 KiB; chain <= 8; buffered input bounded.

**Errors.** decode, unexpected_message, illegal_parameter, unsupported, bad_record_mac, record_overflow, bad_signature, certificate(untrusted | wrong_name | expired | not_yet_valid | bad_signature | not_ca | wrong_use | unsupported_key | unsupported_signature | critical_extension | malformed | too_deep), alert(n), closed, transport. Each maps to an RFC 8446 alert.

**Chain check.** Leaf first, each issued by the next, ending at or under a root in the store. Names compared as DER bytes; every cert valid at now; issuers need basicConstraints CA, keyCertSign if keyUsage present, path length; leaf EKU allows serverAuth; SAN only (never CN), `*` = whole leftmost label with at least two labels after it; unknown critical extension fails. v3 only.

**Root store.** PEM file in the image (`/lib/tls/roots.pem`); absent means trust nothing. No public roots shipped by default (owner policy).

**Secrets.** Constant-time primitives for all secret-dependent work; verification of public data need not be.

**Checks.** RFC 8448 trace byte for byte; OpenSSL s_server per group/suite/failure; committed test PKI for chain faults; Wycheproof; fuzz the record, handshake and DER parsers.

**Open.** Where does trusted time come from before the first sync (original: build backstop)? Which roots?

## 13. Tracing and profiling

**Purpose.** One timeline of user zones/flows/counters/marks and kernel samples; low enough overhead to leave trace points in. **Out:** DWARF line numbers, idle/kernel samples (until kernel can take them).

**Invariants.**
- One clock in every ring of a recording; the header states its frequency and start. Kernel and user rings both use the same counter, raw ticks [changed: F-system-109].
- One writer per ring (a thread or a CPU); no locks; readers never block writers.
- A disabled point costs one load and one branch; the enabled mask is re-read from the region so stop takes effect.
- Every lost record or unclaimed ring is counted [changed: F-system-110].
- Readers treat regions as untrusted (the traced process can write all of it).

**Format** (all LE; keep the original's version-2 layout, renumber if convenient).

| Object | Layout |
|---|---|
| record (32 B) | time u64, kind u16, cpu u16 (0xffff unknown), tid u32, a u64, b u64 |
| kinds | 64 sample(a=pc, b=flags/frame count); 65 frames(two addresses); 0x4001 mark(16 B label); 0x4002 zone(time=start, a=end, b=name); 0x4003 flow(a=id, b=name); 0x4004 counter(a=name, b=i64) |
| region header (4096 B) | magic "tdtr"@0, version@4, counter_hz@8, start@16, pid@24, ring_count@28, ring_size@32, strings_off@40, strings_size@48, strings_used@56, rings_off@64, rings_claimed@72, flags@76 (bit0 circular), categories@80 |
| string | u32 len + UTF-8, padded to 4; name id = offset + 1, 0 = none [changed: F-system-111] |
| ring | 128 B header (frequency@0, session@8, dropped@16, first_drop@24, last_drop@32, mode@40, cpu@44 (all ones for thread), magic "ring"@48, tid@52) then the common shared-memory ring, overwrite mode, slot 40 B = u64 sequence + record, format "TRC2", slot count a power of two |
| categories | bit 0 app, 1 frame, 2 audio, 3 input, 4 ipc, 5 io, 6 mark |

**Thread ids** are the kernel's (process, thread) pair in every ring, wide enough not to wrap (not 12 bits) [changed: F-system-112].

**Flow ids for IPC:** computed by both ends, nothing extra on the wire: splitmix64 finalizer over channel_id*0x9E3779B97F4A7C15 + txid. The kernel emits matching write/read records, or the flow is documented as user-only. Define against the new wire format.

**Control.** One service owns recording (the one that holds process maps): `ctl` takes `start [hz N] [pages N] [category...]` and `stop`; files `kernel.trace`, `procs`, one trace per process. Every program it starts while recording gets a region [changed: F-system-113]. Export is file copy only; no base64-over-console path [changed: F-system-114].

| procs line | Fields |
|---|---|
| `sampling <hz>` | rate |
| `process <pid> <task> <name>` | each process seen |
| `map <task> <base> <size> <offset> <image>` | executable mappings |

**Sampler behaviour (kernel).** Timer tick samples the running user thread into that core's one-shot ring; start/stop under one lock; stop waits for cores inside tick before freeing memory; hz 1..20000; <= 512 pages; max 16 cores in the original (size for the hardware instead). start and stop each force one sample. Source: `kernel/kernel/core/Sample.swift`.

**Hardware facts.** Counters: x86 RDTSC (needs invariant TSC, calibrate), arm64 CNTVCT_EL0, rv64 rdtime (`system/trace/c/include/td_trace_cpu.h`). Above 1 kHz sampling, early slice ends change scheduling (trace(8)).

**Budgets.** `trace.probe_enabled` about 20-60 ns (measured 21 KVM), disabled: 1 load + 1 branch; checked by microbenchmark.

**Open.** Frame-pointer stacks (original claims up to 16 frames; Athanor writes PC only) - want them in the rewrite? Recommended yes.

## 14. Manual page format (guide)

**Purpose.** One strict, plain-text page format, one parser used by the man command, index, doc checks and IDL docs. Sound; keep.

| Element | Rule |
|---|---|
| File | UTF-8, `man/<section>/<name>`, optional `@guide 1` first line |
| Header | directives to first blank line: page NAME 1-8 (first), summary (no full stop), names, src, keys, lang swift\|c\|rc (becomes vestra), host |
| Blocks | by line start: blank, `# `, `## `, `- `, `: ` term, two-space continuation, `\|` table row, fence, `@node id title` |
| Inline | backtick literals, `<param>`, `name(N)`, `{label\|target}`; targets name(N)[#node], #node, https/gemini/gopher URL |
| Fences | text (default), usage, swift, c, rc; <= 80 columns |
| Errors | first error with file:line; unknown anything is an error; NAME/SOURCE headings refused |

No nesting, no emphasis. Check: fuzz the parser; CI parses every page, resolves links, and checks each parser's directive table against its section 6 page. Fix when porting: allow a longer fence (four backticks) so a fence can quote a fence.

## 15. Text records (manifests, rules, ndb)

**Clean design: one lexer** [changed: F-system-115]: bytes; lines; `#` begins a comment only at the start of a word; words split on space/tab/CR; quoting is rc's `'...'` with `''` for a quote, usable in any word; `name=value` splits at the first unquoted `=`. Two grammars on it:

| Grammar | Shape | Users |
|---|---|---|
| directive | one `name args...` per line; unknown name is fatal with file:line | manifests, driver manifests, page headers |
| entry | `attr=value` pairs; an entry starts at the left margin and continues on indented lines | ndb, themes, prompt question/reply |

ndb semantics kept: `search(attr,value)`, `value(attr,value,want)` preferring the matching line; `database` entry with `file=` lists the files in order; network attributes are inherited from the most specific `ipnet` holding the address. Writer and parser must round-trip any byte string except newline (property test). Linear search is fine for tens of entries.

## 16. Settings

**Purpose.** User preferences, recorded permission grants, recent lists. **Out:** machine configuration (that is files/ndb).

| Item | Design |
|---|---|
| Storage | `/data/Settings/<Area>`, typed attributes `<Area>:<Name>` (int64, bool, string) (D113). Grants, the lock flag and pre-unlock settings are not here (see Grants) |
| Schema | declared table: name, type, default, range/choices; invalid or absent reads as default |
| Writer | one small settings service owns the directory and is the only writer; it validates, does atomic list updates, and serves a watch. Applications see a read-only view [changed: F-system-116] |
| Grants | no app namespace can write them; list and revoke through a service [changed: F-system-117]. They live with the lock flag and install records in a small trusted store outside the encrypted volume, writable only by the launcher (decision 13). From the RC1 freeze its format changes only behind a version or feature flag (decision 43) |
| Trial timer | this service owns layers and the trial timer; the compositor only asks and confirms |
| Layers | saved / in-use-until-reboot / on-trial are three fields of the service's state (value = trial ?? use ?? saved), not `:Use:<boot>` suffixed attribute names; trial reverts after 15 s unconfirmed; non-saved layers vanish on reboot by being in memory [changed: F-system-118] |
| Watch | subscribe returns current values and then changes, so there is no read-then-watch race |
| CLI | the shell writes through the service, so it cannot be shadowed by a layer |

Current settings: theme, high contrast, accent, scale, menu bar, repeat delay (150-2000 ms, 500), repeat rate (2-60, 30), layout, pointer speed (1-10), Deskbar place/clock/gauges; Recent documents/folders/apps (10 each); Deskbar pins; Grants APP.SERVICE (bool).

Failure: service restart rereads files; trials and in-use values are lost (acceptable), and followers get a fresh snapshot on reconnect.

**Open.** Should an in-use value survive a settings-service restart?
