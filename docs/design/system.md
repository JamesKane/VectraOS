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
| Layering | libc is a thin C ABI over the native runtime: one heap, one lock/futex, one float formatter/parser, one memcpy. No second implementation of any of them (each image still links its own hidden copy of the runtime symbols, §11.1) |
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

**The rules are Vestra's.** `Vestra2/SPEC.md` §13 to §13.5 (with §15 and §16) says what an image is, what is checked, what may be loaded and what may be replaced; `docs/07-dynamic-linking.md` there gives reasons, and SPEC wins where they differ. VectraOS uses Vestra's start function, records, import tables and the package `image`, and has no checks or records of its own for what they cover. This section keeps only what is VectraOS's.

**State of the text.** Per SPEC §16, all of dynamic linking is specified and **none of it is built**, and the latest wording of §13.1 and §13.3 to §13.5 is **unreviewed**. Everything below rests on that text and moves with it. What Vestra provides and what VectraOS owes it: [vestra-requirements.md](../architecture/vestra-requirements.md).

**Purpose.** Run programs from ELF images, share what can be shared, and put new code into running processes while their state stays. The case that must work: edit a function body in the toolkit, and every running app picks it up.

**Not goals.** No stable ABI: everything is rebuilt together and a mismatch is refused. No unload, no state migration, no layout change under a running process, no C `dlopen`.

### 11.1 Images

The target is VectraOS's, one for each architecture. It names the root as its `system` (SPEC §13.3), sets `replaceable-libraries = true` (§13.5) and fixes the `guard-size` that the root gives every stack. Thread-locals are on.

| Image | In the manifest (SPEC §13.2) | Replaced while running |
|---|---|---|
| root (`lib/root`): entry, loader (`ld`), heap, threads, TLS, panic handler, image registry, the `image` package | the target's `system`: a `program` with an `entry` and `exports` | no: it is a program |
| program: `main` and the loop | `program` with `main`, `uses`, and `exports` if it opens images | no |
| library (std, ipc, ui, text, theme, ..., an app's own packages) | `library` with `exports` | **yes** (§11.11), unless it says `replaceable = false` |
| loadable: an app's live code, an extension | `loadable` with `host` and `entries` | a new build is opened beside the old (§11.8) |
| stand-alone program: userboot, bootfs, the remote set ([platform §7.1](platform.md)) | `program` with an `entry`: everything linked in, its own panic handler | no |

The kernel, loader and boot stage are built for freestanding targets. Any other program that must depend on no library can stand alone too; dynamic is the default.

Consequences for the layout of packages:

- **What the root exports never reloads.** The root has no `uses`, so every package it needs is linked into it and, if it has a `static`, has its home there. Keep it small. What should be editable live goes in a replaceable library.
- **A copied package never changes live**: the comparison wants equal hashes of copies. Do not use `copies` for code meant to be edited.
- **No module-level `asm`, `objects` or `linker-script` in a replaceable library** (SPEC §13.5). In user space, module-level `asm` is wanted only for the process and thread entry points and the note entry: all go in the root. System calls and counter reads are `asm` inside functions, which is allowed. No planned library needs an object file or a linker script; one that does goes in the root or says `replaceable = false`.
- Runtime symbols (`memcpy` and the rest) are each image's own, hidden, as SPEC §13.1 has it.

The guidance for a kit app: keep `main` thin and put the rest in the app's library or in `loadable` images. A release build is the same shape, or links a `loadable` image's packages into the program (SPEC §13.4).

### 11.2 One loader, inside the process

The spawner maps only the root, a static PIE with relative relocations, parsed by `lib/elf`, and passes the program's image in the startup block. `ld` in the root maps the program and its libraries, relocates and binds them, and calls the program's `vestra_start` (SPEC §13.1). Start and run-time load are the same code, and the registry is complete from the first instruction. `[changed: F-desktop-35]` (The original bound at start in the parent and `dlopen` inside the child: two paths, and the second's objects were missing from the object list.)

**What the root owes** is SPEC §13.3's list. How VectraOS meets it:

| Owed | In VectraOS |
|---|---|
| `vestra_start` once, on a guarded stack, after everything is mapped, relocated and bound; no code of the program or a Vestra library before | `ld` runs on the process's first thread and then calls it on a stack with the target's guard. No initializers are run |
| nothing unmapped while the program runs | §11.10 |
| ELF shared objects; the relocations of `vestra build --relocations` | §11.3 |
| thread-local blocks before Vestra code runs on a thread | §11.5 |
| the one `@panic_handler` | in the root |
| what becomes of other threads when `vestra_start` returns | the root ends the process with the status returned, and every thread with it. On -1 it reports the text at `vestra_start_error` in the exit record and the log, and `main` has not run |

Then each step of a load is followed by **publish** in the registry, with a load event (`/proc`, debugger, trace).

### 11.3 Format and packaging

One format: ELF64, position-independent. `ld` applies exactly the relocations that `vestra build --relocations` lists for the target and refuses any other by name. It also refuses what SPEC says a Vestra image has not: copy relocations, indirect functions, text relocations, `DT_INIT`, init and fini arrays. So loading runs no code of the loaded image. `[changed: F-desktop-28]` Segments are W^X, data is a private copy, RELRO is read-only before publish, each image has a random base and guard pages. The words of import tables that a replacement may change stay writable, or `ld` makes them so for the change.

Who owns a symbol, how a call reaches another image and which calls go through the import table are SPEC §13.1, §13.3 and §13.5.

### 11.4 Who checks what

| Check | Made by |
|---|---|
| ELF format, relocations, W^X | `ld`, on a read-only mapping before anything is mapped for running |
| compiler, target and settings, interface hashes, one home for each package, conformances | `vestra_start`, from the records (SPEC §13.1) |
| the kernel interface stamp, VectraOS's own, an ELF note ([platform §7.2](platform.md)) | `ld`, for every image |
| a `loadable` image | `Image.check` and `Image.adopt` (SPEC §13.4) |
| a new generation of a library | `Image.describe` and `Image.compare` (SPEC §13.5) |

A system update therefore leaves installed apps "rebuild needed" until rebuilt. That is accepted.

### 11.5 Thread-local storage

The root creates all threads and gives each the blocks of the images loaded with the program, at fixed offsets from the thread pointer (SPEC §13.3). Access never allocates, locks or fails. A `loadable` image declares no `@thread_local`, and a new generation gets no block of its own (§13.4, §13.5). `[changed: F-desktop-72]`

### 11.6 Memory, sharing and who may make code

- No mapping is writable and executable (kernel §2.5). Loading and replacing need **no** executable-memory authority: a process maps memory that is already executable.
- Only MINT_EXEC holders make it: **bootfs** (the boot image), the **launcher** (volume apps), **dev push**. Each copies the file into a new exec Memory, finishes writing, and gives out handles without MAP_WRITE.
- Each producer keeps one object per content hash and hands the same object to everyone, so text and read-only data are shared by all processes. `[changed: F-system-120]`
- Data, GOT and RELRO are private per process.
- The kernel synchronizes the instruction cache on the exec map, and no core running the domain can then execute a stale instruction there (kernel §3.5).

### 11.7 Who may load into whom

**A process loads only into itself.** A debugger can read and write data but cannot make code. A process can load what its namespace serves as executable:

| Source | Served by | Reaches |
|---|---|---|
| `/lib` | bootfs | every program |
| an app's `apps/<name>/{lib,hot}` at `/svc/hot` | launcher, from files marked executable | that app only |
| a pushed overlay mounted before `/lib` or `/svc/hot` | dev push | only processes whose namespace holder has the `push` right mount it |

A manifest without `loads` gets no `/svc/hot` `[changed: F-desktop-29]`. In the language, loading takes `Load` (SPEC §13.4). Loaded code has the whole authority of the process: capability rows and `forbid` are compile-time checks and do not confine an image. So a loaded image is as trusted as its host. Untrusted extensions are separate processes. A pushed build enters a trusted process only as §11.14 says (decision 18).

### 11.8 Loading at run time

`loadable` images, their restrictions, their entry points and `find` are SPEC §13.4. There is one kind: it has **no state of its own**, and what it works on is passed in by its host. VectraOS has no other reloadable or stateful extension inside a process.

`Image.open` exists only on systems the compiler knows, so the root exports its own open function (`Images.open(path) using Load -> Image` here), written with `Image.check` and `Image.adopt` as SPEC §13.4 directs: check the bytes; map, relocate and leave writable what `adopt` fills in; map the text executable; `adopt`. It meets every promise that `adopt` asks of its caller. Each open gives a new `Image`; only the text pages are shared. Its errors are `LoadError`'s and the file's.

A host that reloads watches the file's path as a source on its loop, opens the new build, finds the functions again and uses them from its next turn. To go back it keeps the previous `fn`. The state's type has its home in a package that the host or a library loaded with it exports; an edit to it is an edit to that image.

### 11.9 Trigger and policy

A build writes the new file under another name and renames it over the old. `vx reload <target>` (through `push`) sends **every image whose content differs** as one set, with a list of its members.

- **Libraries.** The root watches the path of every library it loaded (a Node watch, no polling) and raises `Images.changes`. The standard loops, the dispatcher (§3.4) and the kit's, wait on it and call `Images.apply()` between turns. A program that never does keeps the code it started with, and `vx` lists it as needing a restart.
- **The author's word** (SPEC §13.5, decision 44). **Reloading is the vouching.** "The user knows what they are doing, if they are reloading a library." A library with unchecked code reloads like any other: there is no assertion key and no epoch. A new file reaches a watched path only through a push, and the root takes it with `Load`. `vx reload` reports which libraries with unchecked code (as `vestra audit` lists it) it replaced.
- **Checked before sending.** `vx` compares the new libraries with those running, through `Image.describe` and `Image.compare` in a Vestra host program, so an edit that cannot go in live is reported with its reason and the processes that must restart; `--restart` restarts them. It **counts refusals by reason** (decision 45). The root's own comparison is the one that decides. Afterwards `vx` reads each process's registry and reports which took the set.

No thread is stopped, and there is no reload point or commit step.

### 11.10 No unload

Images are never unmapped while the process lives, replaced generations included: `StrConst`, `fn`, `dyn` tables and static spans may point into them for ever. Old text is clean and shared; the cost is mostly data pages. The registry reports generations and bytes; past 64 generations or 256 MiB of retired images, further loads are refused until restart. A file refused before it became part of the program is unmapped at once.

### 11.11 Hot reload

A library is replaced by **generation**, as SPEC §13.5 says. What may differ: bodies of opaque functions, values of immutable `static`s, private items that are new. State stays where it is, and new code is led to it through the import tables.

**Taking a set**, in `Images.apply()`, on the thread that calls it, and never while an open is under way:

1. For each library, `describe` the new file and `compare` it with **every** earlier generation in this process. The root keeps their descriptions. One refusal refuses the whole set, and nothing has been mapped.
2. Map and relocate the new images beside the old, and bind them as SPEC §13.5 says (a word that stays takes the first generation that has the item, a word that follows the newest). No thread-local block is added. Make the text executable last, when the data is final: that map is also the barrier that every core needs before the next step (kernel §3.5).
3. Change the words that follow, in every image, older generations and `loadable` ones included, each by one atomic store.
4. Call `Image.replaced` for each new generation, publish it in the registry, and raise the `generation` event, so that a kit app lays out and draws everything again.

A new process simply starts with the newest files. To go back, push the previous files.

| After a replacement | |
|---|---|
| a call to an opaque function of the library's interface, from any image, old generations included | new code, from the next call. So also `deinit` and conformance methods called this way |
| a function that was running; a thread whose loop never returns | the old body; new code at each interface function it calls |
| lasting and thread-local `static`s | same storage, same value |
| immutable `static`s, witness tables, reached by name from then on | the new ones; views of the old stay valid |
| stored `fn`s, `dyn` values and constants that hold an address | the generation they came from |
| heap, handles, sessions, mappings, windows, threads | untouched |

One operation may use old and new bodies while words change and while old functions run. It may give a wrong answer or panic. A panic is a panic: the process dies and supervision applies. For an app under development the launcher offers, on restart, the last images that survived 10 s.

**What needs a restart** (all refused with the reason, before anything is mapped):

| Edit | Refused because |
|---|---|
| an added or removed `public` item, a signature, a `const`, a `@stack` budget; the body of a generic, `@inline(.always)`, `comptime` or default-argument function that the interface holds, and what it reaches | the interface hash differs (decision 45: restart for now) |
| the definition of any type or protocol, private and local ones included; what a conformance binds; the closure behind a `some` result; a new conformance for an interface type or protocol that the library does not own both of | live values |
| a lasting `static` removed or renamed, or its type, attributes or initial value changed; any change to the `@thread_local`s | one storage |
| anything in a copied package; compiler, target, settings, features, options, the packages of the library, the libraries it uses | another build |
| the root, a program, a stand-alone program | not replaceable |

`vestra audit` lists a library's unsafe code and its `capability struct`s. A reload is outside SPEC §15 whether or not the library has unsafe code: safe code can change what old state means. The person who reloads judges that.

**What a library author has to know.** A library is replaceable unless it says otherwise.

1. A loop that never returns does its work through a function of the interface.
2. To change with the library, behaviour is called, not stored: an `fn` kept in a long-lived object stays the old one.
3. A value meant to change live is an immutable `static`, not a `const`. A changed initial value of state needs a restart, and a `static` no longer used stays in the source until then.
4. A generic or inlined function is a thin shell over an ordinary one.
5. No module-level `asm`, object files or linker script; no `@section`, `@symbol`, `@visibility` or `@weak` on a lasting `static`, and no `sym:` operand that names one.

### 11.12 Faults of the original and their fixes

| Original | Here | Finding |
|---|---|---|
| Layout hash of top-level field names and type text; nested changes pass | complete definitions are hashed and compared (SPEC §13.1, §13.5) | F-desktop-25 |
| Hot reload only in tier 0; no real app used it | one language tier; every program can | F-desktop-26 |
| `hot_frame(state, pixels...)` with one hard-coded frame struct | any entry-point type that `find` accepts | F-desktop-27 |
| Initializers ran before exports and hash were checked; refused images stayed mapped | no initializers; check, then map and run; refused is unmapped | F-desktop-28 |
| `reload` exec grant and `hot` both; 50 ms polling in the frame path | producers make code; change events | F-desktop-29 |
| Exact build ID per library: a library could not change alone | interface hashes and the comparison | F-desktop-34 |
| Parent-side binding and in-process `dlopen`; incomplete object list | one loader, one registry | F-desktop-35 |
| Loaded images could not have TLS | still so for `loadable`: the host owns per-thread state | F-desktop-72 |
| Fixed 1 MiB state block; code looked up as raw C pointers by string | the host's own heap objects; `find` checks the type | F-desktop-73 |
| Only a program's own image reloaded; libraries could not be, and an image's globals were lost | libraries are replaced with their state in place | F-desktop-73 |
| Initializers under the loader lock (deadlock) | no initializers | F-system-105 |
| Flat global lookup, COPY relocations, program definitions win | each symbol is defined by one image; no COPY | F-system-121 |

Kept from the original: bind all at load; W^X and RELRO; text filled once and never writable again; never run code of an image built for another system; write-then-rename.

### 11.13 Budgets and checks

Limits are in [platform §5](platform.md): `sys.spawn_to_main`,
`dl.bind_toolkit`, `dl.private_per_process`, `reload.edit_to_run`,
`reload.check_commit` (the time of an open and `find`, or of
`Images.apply()`), and `dl.table_call` (what a call through an import table costs
over a direct one). They report. `reload.edit_to_run` for a library is measured
to the last process that takes it.

Tests of the loader and of VectraOS's use of the rules (the compiler has its own
for the rules): each refusal of §11.4 and of the restart table has a refusing
image, and a canary proves that none of its code ran; a body edit in a library
reaches two running programs and a thread whose loop never returns; a counter in
a lasting `static` keeps counting across three generations and a guard is not
taken twice; old `fn`s run on; threads call through words while they change; a
refused set leaves every member as it was; a `loadable` image opened after a
replacement binds to the newest; fuzz the ELF parser and whatever `ld` reads.

### 11.14 Trusted processes, and what is open

- Decided (18): user-built (pushed) images may load into the compositor and other trusted-path processes, only through the `push` right, with a lamp showing while any is loaded (images are not unloaded, so until the process restarts). A pushed generation of a library counts the same.
- Decided (44, 45): §11.9 and the restart table. How often added items and generic bodies get in the way is taken back to the compiler team once `vx` has counts.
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
