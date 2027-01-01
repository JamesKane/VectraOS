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
| Handle | duplicate(rights), grant(domain, rights), attenuate, close | owned by one holder, moved and not copied. |
| Endpoint | create, badge(value), call(tag, msg, deadline), call_start, receive(deadline), reply(token) | msg = 32 words, last 0-3 are handles. The deadline bounds the whole call; `call_start` gives a pending call that is waited on and cancelled ([kernel §3.4](kernel.md)) |
| ReplyToken | consumed by reply; dropped = caller told canceled | the server library checks in debug builds that every handler replies or keeps the token. |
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
| 6 | 2 | flags: bit 1 (0x0002) `error` (replies only); others zero |
| 8 | 8 | method ordinal |

Unknown marker, kind, flag, or a nonzero event txid: reject the message (validation, not versioning).
A request's txid is nonzero exactly when its method is not one-way.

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
| bits (strict: no unknown bit) | raw type | - |
| bytes, string (UTF-8 checked) | 16, 8: count u64, presence u64 (all ones) | bytes padded to 8 |
| vector T | 16, 8 | elements' inline parts, then each element's own data |
| handle | 4: 0 or all ones | handle in side array, in marker order |
| struct | declaration order, natural alignment | fields' |
| union (strict) | 16: tag u64 from 1, presence | case's fields as a struct |
| T? of string/vector/handle | T's, zero marker and count | |
| T? other | 8: marker | T padded to 8 |

A present string, bytes or vector may be empty. A union's presence is all ones,
and a case without fields adds no bytes. Handles are numbered in the order a
depth-first walk in declaration order meets their markers, which is also the
order of the out-of-line objects.

A receiver decodes its private copy of a message in place, once: a presence
marker is as wide as a pointer and becomes one (null when absent), and a handle
marker becomes 1 + the handle's index (0 when absent). The decoded body is then
an ordinary C struct; nothing is allocated. `lib/wire` does this from type
tables that the generator writes, so there is one decoder to test and fuzz.

Receivers reject: nonzero padding, bad marker, count larger than the rest of the
message, unknown tag or enum value, unconsumed bytes or handles.
Limits: no handles in vectors, unions or events; no recursive types.

Errors: flag `error`, body = i32 code + 4 zero bytes. Positive: the method's own
error enum. Negative: kernel `Status` (unknown method = `unsupported`). 0 is invalid.
A code that is not in the method's enum, or not a kernel status, is rejected.

### 3.3 Carriage (one only)

A client attaches a **session** to a badge or endpoint (system/ipc/runtime/Connection.swift, wire(6)):

- attach call: the protocol's schema hash (§3.5), half size, a client-made
  Memory, a Doorbell on the client's Signal. Reply: the session badge. A badge
  attaches lazily at first use. `lib/session` is both ends.
- Memory = request half | reply half | 16 KiB event queue; halves 64 KiB
  default, 4 KiB to 2 MiB, whole pages. It is eager, and not resizable, paged,
  contiguous or uncached, so a server that maps it cannot be made to fault.
- A badge may hold as many sessions as the server says: one by default, eight
  on a tree server, because a child handed a copy of its parent's namespace
  attaches through the same badge (§7.1). The unbadged endpoint has no limit of
  its own. A session badge's cookie has bit 63 set, so a cookie the launcher
  mints does not. A server never issues an earlier instance's session cookie
  (it counts from a random start): a client's old session badge may still reach
  the endpoint after a restart, and must be answered `no session`.
- A call's tag is a kind in the low half and a length above; handles are the
  message's last words.

| Call | Words |
|---|---|
| attach (1) | schema hash (4), half size; handles Memory, Doorbell |
| inline (2) | reply room, the message |
| in-half (3) | reply room, offset << 32 \| length |

| Reply | Words |
|---|---|
| attached (1) | handle: session badge |
| inline (2) | the message |
| in-half (3) | length, at the room the call gave |
| refused (4) | malformed 1, no session 2, too big 3, has a session 4, schema 5, no room 6, not granted 7 |

- The reply room is offset << 32 | size in the reply half (size 0: inline
  only). The client owns both halves: a call in flight keeps its stretches
  until it is finished or cancelled. A cancelled call's room may be reused at
  once, because the CALL_GONE notice reaches the server before any later call
  (kernel §3.4) and drops the held reply. A reply too big for its room is
  refused (`limit`).
- Events: the kernel's ring ([kernel §3.11](kernel.md)) with fixed-size slots; a
  large payload is a reference into the session Memory. One queue library
  (`lib/queue`) gives latest-wins state slots and counted edge events with a
  single `lost` record ([desktop §3.2](desktop.md)). Up to 64 events may be
  queued before attach.
  - 16 KiB = a ring of 64 slots of 128 bytes, 8 state slots of 256, 11 blobs of
    512. An event is a wire event message: up to 104 bytes in its ring slot,
    up to 512 by reference to a blob; a state event up to 240. Larger events
    are not carried.
  - A state slot is a sequence lock with at most one ring entry outstanding, so
    a new value replaces the unread one and the server never needs to be told
    of room. Edges leave 9 slots free for those entries and `lost`, and while a
    `lost` is unread further edges go with it.
- Several calls may be in flight on a session; the transaction id matches
  replies. Each is a kernel pending call (`call_start`), so one loop waits on
  all of them.
- Bulk protocols share one submission/completion slot header, defined once in
  the queue library, with per-protocol payloads: SQ `{op u32, zero u32, tag
  u64}`, CQ `{tag u64, status i32, count u32}` (§4.5 gives Node's payload).
- Session ends: the session badge's last handle closes (kernel tells the
  server), or the server ends it: it destroys the badge and drops the Doorbell
  (client sees "gone"). The server keeps its own handle on the badge with
  DESTROY and no CALL, so that the client's close is the last. Calls held on an
  ended session are dropped.
- A one-way request is carried as a call answered empty before the method runs.

**Deferred replies.** A handler may keep the reply token and answer later, on
the dispatcher thread. It holds the call with the carriage (`session_hold`),
which drops it, and says so, if the caller cancels or the session ends.
**Cancel** `[changed: F-system-07]`: the client cancels
its pending call. There is no wire message: the call ends at once for the
client, and the kernel sends the server a CALL_GONE notice naming the token,
so a held read is dropped. A client that must know whether a write happened
uses an operation that says so.

### 3.4 Dispatcher

One thread, one wait set: endpoints, badged connections, signals, timers,
cross-thread wakes (`lib/dispatch`). This is the one server model: one dispatcher thread per
server that may keep reply tokens; fibers are a library convenience over it.
A server with many clients mints badges on one endpoint, so
it never hits the 63-source limit. Handlers run on the dispatcher thread and
**must not call another service synchronously**; a forwarded or slow operation
is started with `call_start` and deferred (D135). In debug builds a request
handler or dispatcher callback runs marked (a thread-local count), and the
carriage's waiting call and attach panic under the mark; a program attaches
before it serves. A raw `call` made around the carriage is not caught.

### 3.5 Interface definitions

One source of truth per protocol, one generator. A protocol is described in an
interface file; a generator in C (C has no reflection) writes the types, encode
and decode, client, server dispatch and manual page. A
protocol's **schema hash** (a generated fingerprint, not a version) is exchanged
in attach; a mismatch fails the attach. No `@since`, no baselines, no version
numbers, no append-only ordinals `[changed: F-system-04]`; what is switched on
at a feature freeze is in [decisions](decisions.md).
C programs do not speak IPC; they use libc over fdio.

Decode produces views into the server's private copy of the
message, valid until the handler returns, so strings and vectors are not allocated per message.
Debug builds overwrite the copy when the handler returns.

**The file** (`*.idl`, listed by a module's `interface` directive; `vx` writes
`<module/file.h>` and a page in the §14 format):

```
library node;                  // prefixes every C name; part of every ordinal
import other/file;             // an interface file of a module depended on
const MAX_OPS = 32;
enum Error : i32 { not_found = 1, denied, }
bits Rights : u32 { read = 0x1, write = 0x2, }
struct Qid { path: u64; version: u32; }
union Op { walk(from: u32, to: u32); sync; stat: Qid; }   // tags from 1, in order
protocol Node {
    compose Other;
    call batch(ops: vector<Op>) -> (done: u32, more: Qid?) error Error;
    oneway note(text: string);
    event changed(seq: u64, name: string);
}
```

Types are `bool`, `u8` to `u64`, `i8` to `i64`, `string`, `bytes`, `handle`,
`vector<T>`, a name declared earlier (so nothing contains itself) and `T?`.
`//` comments above a declaration go to the header and the page. A method
carries at most 3 handles each way, checked at generation.

The **schema hash** of a protocol is SHA-256 over its methods in ordinal order:
each one's kind, ordinal, request, reply and error types, with every field name,
enum value and nested type. Order of methods and comments do not change it.

**What generated code needs** (`<wire/rpc.h>`): from a client's carriage
`start`, `finish`, `call` and `cancel`; from a server's `reply`. A call's result
is an `int32_t` as on the wire: 0, the method's error, or a status negated. A
server method gets a responder, which it answers or keeps (the deferred reply).
The dispatcher hands `wire_dispatch` a private copy of one request and the way
back (the reply token and three words of the carriage's); a malformed request
comes back unanswered, for the carriage to refuse.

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
| walk(from, to, names[<=16]) | all names or nothing; result qids | notFound, notDirectory, badName, tooManyNames, crossDevice (past a mount point) |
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
| export(fid) | capability to this node with these rights; for a service node, a connection to its protocol |
| post(fid, name, object, page?, signal?) | hand a directory's server capabilities under a name; the handles are the server's from then, even on refusal. Needs create. Only a directory that says so takes it (`unsupported`): `/srv` and `/proc` (§5.2, §7.3) | |
| attenuate(fid, rights) | drop rights `[changed: F-system-06]` | |
| clunk(fid) | | |

Errors: notFound, notDirectory, isDirectory, exists, denied, badName,
tooManyNames, notEmpty, unsupported, invalid, io, tooManyOps, crossDevice,
noSpace, stale, wouldBlock (§4.4). One enum for Node and the filesystem, mapped 1:1 to errno and
to 9P strings `[changed: F-system-03]`.

Limits: 32 ops a batch; a reply that would exceed one message fails the op that
overflows it with `invalid`, checked before the op runs `[changed: F-system-12]`.

Rights: `read`, `write`, `create`, `remove`, `exec`, `attach`. Carried by fids
and capabilities; walking can only keep or lose them.

What the server library settles (`lib/node`, `<node/tree.h>`):

- **Fids.** Fid 0 is the session's root and is never clunked or rebound. The
  `to` of `walk` and `create` is unused, or is the fid they start at; else, and
  for an unknown fid, `invalid`. A removed node's fid answers `notFound` until
  clunked. 4096 fids a session (`noSpace`).
- **Rights needed.** `readdir`, `read`, `watch`: read. `write`, `setstat`,
  `setattr`, `delattr`: write. `create`: create on the directory. `remove`:
  remove. `rename`: remove on the fid, create on `newdir`, and remove there to
  replace; a new `name` in `setstat` also needs remove, and create as `rename`
  does of `newdir`: it is taken from the fid, which walking can only have
  narrowed from its parent's, and the session's root is not renamed. `memory`: read, and
  exec for `executable`. `export` of a service node: attach. `walk`, `stat`,
  `sync`, `attenuate`, `clunk` and other `export`s: none. A node may allow only
  some rights; walking to or below it drops the rest.
- **Whose nodes.** A client removes, renames, times and gives attributes only to
  what clients created (else `denied`), and renames only within one
  client-creatable directory (`crossDevice`). `create` without `exclusive` binds
  what is there if the kind matches; kind `service` is `unsupported`.
- **Files.** A write past a file's capacity writes nothing (`noSpace`). A
  command is one write, less one trailing newline; empty, or with another
  newline or a NUL, is `invalid`. `setstat` size 0 on a text, ctl, device or
  stream file that can be written does nothing and succeeds (9P's truncating
  open).
- **readdir.** `max` 0 is `invalid`, over 256 is 256, and a page is cut to what
  the reply has room for.
- **Attributes that do not fit.** `stat` and `readdir` give the attributes that
  fit, in the reply or in a page's entry, and leave the others out: what one
  node carries fails nobody's call.
- **What a client takes on trust.** Nothing: a reply without a failure must have
  one result for each operation, each its operation's (`node_reply_check`), or
  the namespace library answers `io`. It reads at most 65536 entries of one
  member of a directory, and its waits keep their deadline whatever a server
  posts.
- **Replies.** A reply's room is the least of one message, the server's buffer
  and what the carriage gives the session. It carries one capability: a second
  `export` in a batch is `invalid`. More than 32 ops: none runs, and the
  failure is index 0, `tooManyOps`.
- **Held calls.** 64 a session (`noSpace`). Clunking a held call's fid ends it
  with `invalid`; removing its node, with `notFound`.
- **Bulk.** NodeTree binds a ring to a fid and runs its entries; a carriage
  that maps the client's memory (`lib/nodeserve`) is needed for
  `attach_ring`, which the tree alone answers `unsupported` (§4.5).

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
before drop (checked in debug builds), so a failed write is never silently lost
`[changed: F-system-13]`.

What the two ends settle (`<node/bulk.h>`, `lib/nodeserve`, `lib/ns`):

- **Layout.** The client writes both ring headers. SQ at 0, CQ at the next 64
  bytes, the data area at the next page; `entries` a power of two, at most 64;
  `data_size` at most 4 MiB. The Memory is eager and of a fixed size.
- **Signals.** `signal` is a Signal of this ring's own, handed with `WAIT`: the
  client raises bit 1 after publishing, or after taking a completion the server
  waits to follow. A Signal watched twice by one server wakes only the last, so
  a client that shares one hurts itself.
- **An entry** moves at most 128 KiB (a longer one is short) and needs the
  fid's right for it. A read or write with nothing to do yet is held, as with
  `wait`; held entries do not count against a session's held calls. A bad entry
  (op, range) completes `invalid`. Data is copied between the client's area
  and memory of the server's own, so a callback never reads shared bytes.
- **Bounds.** 4 rings a session and 16 a server (`noSpace`). A ring holds at
  most `entries` entries the server has taken and not yet published: a client
  that collects nothing stops being served.
- **End.** Clunking or rebinding the fid, the session's end, or a damaged ring
  cursor ends the ring: entries held are dropped without completion and the
  server closes the Doorbell (the client's gone bits).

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

A watch covers the fid's node and, of a directory, its children; an event's
name is empty for the node itself. `since` 0 means from now (sequence numbers
start at 1); a `since` above the server's last is `stale`. N is 48 and a node's
log holds 64 changes, from its first watch. A session has at most 64 watches;
watching a fid again replaces its watch, and clunking it ends it.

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

`lib/nodeserve` puts a tree on the carriage and the dispatcher: sessions, held
calls, watch events, the grant records of §5.1 and bulk rings (§4.5). The
records are also text, which a service takes as arguments and as writes to its
`ctl` from the endpoint's holder: `grant COOKIE RIGHTS PATH WORD...`,
`revoke COOKIE`, RIGHTS being letters of `rwcdxa` and each WORD a `grant` word
of the client's manifest, quoted as §15 writes it.

`export` of a file or directory asks a **minter** for a badge, naming the
exporting session's grant, the node's path and the fid's rights; the launcher
implements it (§7.3). Like a service node's connect, it may answer later: the
batch is held until it does.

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

- sends the batch again if the kernel says it never ran (`revoked`, which
  includes a refused `no session`), or if every op is side-effect free (walk,
  stat, readdir, clunk, a read marked `pure`), three attempts in all;
- otherwise returns `stale` to the caller.

The library walks from fid 0 in every batch that names a path, so any of them
can be sent again. A call on an open file cannot: its fid went with the old
session, and answers `stale`. A canceled call on an open file answers `stale`
too, since it may have run. A watch is walked and set again, and reports one
overflow; if its node is gone, it reports removed and ends.

Fids and watches from the old instance are gone (`stale`). Reconnection is
client to endpoint, with identity intact: the badge's cookie names a grant
record the launcher holds. A confined subtree is a grant record (path, rights),
not a path in the badge.

The server has a copy of the records for its endpoint. The launcher gives it
them: at start as the server's arguments, and before it hands out a new badge as
a command on the server's `ctl` (`grant COOKIE RIGHTS PATH`, `revoke COOKIE`),
written through the endpoint itself. The unbadged endpoint (cookie 0) is
the launcher's and sees the whole tree; a badge with no record is refused.

State: `attached -> (stale) -> reattaching -> attached | failed(notFound)`.

### 5.2 /srv

A board on which a session's programs post capabilities by name. A post belongs
to the posting connection (only it can withdraw), and vanishes when the posted
server dies, so a restarted server can repost. Names are exclusive (`exists`).

The board holds two kinds of name. A service whose manifest says `srv` is
posted under its name while it has an instance, and exporting `/srv/<name>`
gives a badge of its endpoint. A program posts with `post` (§4.2; `ns_post`),
handing over a badge or endpoint; exporting that name gives the capability
itself, with at most its call, inspect and grant rights. What is posted is
listed until its poster removes it, its poster's session ends, or its server
is found to have died: a closed endpoint is seen at the next export of the name
or the next post, which then replaces it (no kernel notice is asked for). A
manifest service's name cannot be posted, also while it is down.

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
size, handle count/offset, argument, names counts/offsets, cwd index), four u64 for TLS (80 bytes in
all), 16 bytes per handle (info u32 = type | arg<<16, flags u32, handle u64),
NUL-terminated strings. The header's flag word has one bit, sealed. The cwd
index is 1 + an index into the names; 0 means `/`.

| Handle type | Carries |
|---|---|
| nsDir(i) | a namespace member: mount path names[i], subpath names[i+1], create in the record's flags. Members of one path are a union in record order |
| export | the endpoint this program serves |
| srvBoard, launcher, trace region, clock, ... | granted authority |
| program, image(i) | `ld`'s: executable Memory for the program, and for a library at names[i] (§11.2) |
| fd(n) | stdio |
| status | the page the two sides share (`<urt/startup.h>`): u32 length and 128 bytes of exit message; the notes queue (§7.2); the list of the code mapped, and what `ld` measured |
| notes | the signal raised when a note is queued |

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
runtime into a user-space status page (D72), which the launching side made and
reads with `vx_exit_read` (`lib/launch`). A panic writes its first line there.
There is no kernel exit string.

Notes (D87): a queue of 5 texts of <= 127 bytes per process. A note to a
process that has not called `notify` (`vx_notify`) ends it: the sender writes
the note as the exit message, marks the page and kills with code 1, and the
reader reports cause `note`. A process that called it handles them, one at a
time, on a thread the runtime makes for that. The queue is in the status page
(sender writes, receiver takes; the signal wakes); a sixth waiting note is
refused. The sender is whoever holds the process's domain, page and signal: the
parent (`vx_note_post`) and the launcher, once registered. The page is the
receiver's to write, so a sender trusts nothing in it but what it bounds. `interrupt` to a terminal's foreground group must work; the original
never completed delivery on Athanor `[changed: F-system-21]`. The launcher delivers
it to a process group, which is a launcher concept: a service's process and
what it and its programs registered (`/proc/<pid>/notepg`). A terminal is a
system-layer protocol (two byte-stream rings and an event queue), not a kernel
object. A blocked call is
not interrupted by the kernel; the runtime cancels its pending IPC (§3.3).

### 7.3 The launcher

userboot is the first user process and starts it: the launcher is the first
service (`services/launcher`). userboot holds it and ends when it does, so the
launcher's end is the system's. It reads all manifests, validates them against each other (any
unknown directive, duplicate name, or use of a non-exporting service stops
boot with file and line), starts services in dependency order, supervises.
Restart policy and counters are one supervision library, used by the launcher
for services and by devmgr for drivers. It keeps each service's endpoint and
mints its badges (it holds REPLY). It holds the root lease only long enough to derive the few narrow leases that
manifests name (memory pressure for `fs`, trace) and give it to the one hardware service.
Policy and kernel backing are separate modules; policy is host-testable.

**What it starts from.** Manifests are the boot image's `manifests/<name>`,
programs its `bin/<name>`. A service's is `services/<name>/manifest`. Exactly
the service with `resource bootfs` is loaded from the image itself; every other
program, and `lib/`, comes from bootfs as executable Memory (§7.1), so each of
them depends on bootfs without saying so. A bad manifest or set stops boot with
`launcher: FILE:LINE: message`.

**What a manifest's words hand over.**

| Words | The service gets |
|---|---|
| use S as N | a badge of S at `/svc/N`, with all rights |
| mount PATH S[/sub] | a badge confined to `sub`, at PATH |
| use or mount `proc` | `/proc`: read, and register its children; writable with `resource launcher` |
| use or mount `srv` | `/srv`: walk, export, post and withdraw |
| env, or use `env` | `/env`: a file for each variable, NUL-terminated |
| resource bootfs | the boot image, and MINT_EXEC |
| resource debuglog | the log's memory |
| resource launcher | `/svc/launcher` |
| resource machine | `/svc/machine` |
| resource node-key, node-trust, node-net | one node file, each in at most one manifest (M5) |

The other `resource` names are accepted and hand nothing over yet (M4 on).

Without `loads` no connection the launcher hands a program carries the `exec`
right, so no server gives it executable Memory: it has what it was started
with (§11.7) `[changed: F-desktop-29]`. A program that starts others from files
says `loads` and mounts `/bin` and `/lib`.

A server reads the words of the session whose request it is running with
`nodeserve_word`; a session with none is granted nothing. One client's words for
one service are at most 256 bytes, each word's NUL counted.

**Manifest** (one directive a line, `#` comments, `service` first; lexed by §15, parsed and checked by `lib/manifest`):

| Group | Directives |
|---|---|
| identity | service, program, arg, env, describe, group, icon |
| serving | export [per-client], srv |
| loading | loads (serve this app's `lib/` as executable, §11.7), push (may mount pushed overlays) |
| wiring | use S [as N] [optional]; mount PATH S[/sub] [before\|after] [create] [optional]; grant S words |
| lifecycle | restart never,on-failure,always; early; until; shutdown FILE TEXT; app LABEL; preferences; test; stack N; priority N |
| authority | one `resource <name>` directive for every kernel right (mmio, iommu, msi, power, clock, profile, gpupriority, cpucontrol, pressure, info, tracing, debuglog, bootdata, bootfs, launcher, machine, programs, node-key, node-trust, node-net) `[changed: F-system-22]` |

Volume apps (`apps/<name>/{manifest,bin,grants}`, D188) may use only the
program's-own directives; services they `use` or `mount` must be in an install
record **the app cannot write**, which also binds a hash of the program
`[changed: F-system-23]`.

The rules of a set, beyond the directives:

- `arg` adds its words; `env` takes one `NAME=value`, no name twice; `describe` and `app` join their words; `shutdown FILE TEXT` takes a path within the service's tree and needs `export`; every other directive is said once. `stack` is 4 to 1024 pages (4 if not said), `priority` 0 to 255, `group` `desktop` or `system`. `preferences` and `test` need `app` and exclude each other. `until` cannot go with `app` or with a `restart` other than `never`: when every `until` service has ended, the launch ends with the first non-zero code of theirs.
- `use` and `mount` name a service that exports and is no app, or one of the launcher's own trees (`env`, `proc`, whose names no manifest may take); `/svc/launcher` and `/svc/machine` come from `resource` alone. `optional` leaves out a service that is not there; it does not excuse one that exports nothing. Dependencies, optional ones included, may not form a cycle.
- A per-client service may be used or mounted: either way the user gets its own tree, with its `grant` words. `grant` of a service not used or mounted, or not per-client, is an error.
- One manifest may say `resource mmio`: its service is the hardware service.
- Start order: each service after what it uses; `early` ones (and what they use) first, then the remote set, then the rest; apps are not started. `early` orders the starts, it does not make others wait.
- A volume app needs `app`, has the name of its directory and a program of one name, and may not say `resource`, `group`, `early`, `until`, `push`, `priority` or `shutdown`. It may use `env` and what its install record grants.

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
- The launcher keeps a down service's endpoint; clients do not block forever. While a restart is due, or the next instance is starting, calls wait on the endpoint and the new instance takes them, so a client's next batch succeeds. Once the service is to stay down (`failed`, ended, not to be restarted) the launcher takes the calls and answers each as a server answers a session it does not know (§3.3): the client's call never ran.
- A service's end releases all it was handed before the next instance starts.
- The hardware service, once ready, is never simply killed: on its fault, keep it frozen, record, ask it to quiesce, reset the machine; kill/restart of it are refused.
- A hardware service that does not start (the launch fails, or it ends, faults or stays silent before it is ready) has driven no device: the machine is not reset. It is retried under the restart limit whatever its `restart` says, then `failed`, and what does not depend on it goes on.
- A locked part of a tree (encrypted volume) must not block boot: the mount is given at once and the first use waits. With durable capabilities this is the fs server holding the walk, not launcher machinery `[changed: F-system-05]`.
- Domain ends (`domain watch`, DOMAIN_GONE notices), faults and child registrations all arrive on one endpoint, so there is no 62-service limit `[changed: F-system-26]`. A fault call carries a thread handle for the registers.
- Images that can be pushed carry the remote set ([remote-loop](../architecture/remote-loop.md)), started before anything it does not depend on.

**How `lib/super` reads these.** (Numbers proposed.)

- A dependency holds its users only until it is ready or has ended once: after that they start and its endpoint answers `stale`. A service that exports nothing is ready once started.
- Every exporting service that has not answered 10 s after its start is killed, and its policy applies; after 2 s, if it holds users, that is logged, once until it next answers.
- `on-failure` restarts anything but an exit with code 0. Backoff is 100 ms, doubled for each restart still inside the 30 s window; the sixth end within it leaves the service `failed`. A `restart` command clears the count. `end` is the command that ends a service for good; `kill` leaves the policy to decide. A start that fails counts as an end; a binary for another system is `rebuild` and is not retried.
- A service that ended while something it cannot do without was not running is started again, with a clean count if it had `failed`, when all of that is ready.
- The hardware service takes its `shutdown` line with 5 s to answer, then the machine is reset; if, having been ready, it ends in any way, the machine is reset.
- A ping, and the first call that says a service is ready, is a call with no session: every server's carriage refuses it at once, and that is the answer. The launcher starts it and does not wait.
- Shutdown writes the lines one at a time, 60 s each, then ends the other services, then the remote set. The hardware service is left running.

**Faults.** The launcher is the fault handler of every domain: records
registers, backtrace, code map; ends the domain with code 0x46; policy applies.
The code map is the list in the process's status page: the launch writes the
image it mapped (`ld` for a dynamic program), and `ld` the program and each
library, also those `dlopen` adds. It is the program's to write, so the
launcher bounds it and a record's object names are no proof of anything.
It is the only writer of crash records (there is no `crash` service and no
hold); they are kept in memory until the volume answers.

**The loop never waits for a service.** Telling a server of a badge on its
`ctl`, getting a program from bootfs and writing a shutdown line are one worker
thread's, one job at a time with a 5 s limit on each call, so that a server
which hangs or faults meanwhile is still dealt with.

**Its tree** (`/svc/launcher`, granted by manifest): `status` (NAME STATE
restarts N), `apps`, `about`, `memory`, `crash/N`, `trace/*`, `ctl` (kill,
restart, start APP [args], install, remove). A `start`-only variant exists.
As built in M3: `status`, `crash/N` and `ctl` kill, restart and start (no
arguments); `/svc/machine/ctl` takes `poweroff` only.
`/proc/<pid>/{status,args,ctl,note,notepg,jobs}` and `cpu`, `memory`, served by
the launcher. `ctl` takes `kill`; there is no `stop` or `start` in v1. Writing
`ctl`, `note` or `notepg` needs `write` on `/proc`. As built in M3 there is no
`jobs`, and the hardware service takes a note only if it handles notes, and is
never killed by one.

**Registration.** A program that launches another registers it before its first
thread runs: `post` on `/proc` with the name, the child's domain (manage and
inspect), status page and notes signal (`vx_proc_register`, `lib/launch`). The
child joins the process group of the service at the root of the poster's chain,
is listed with its own pid and `status`, `args` (its name only), `ctl`, `note`
and `notepg`, and leaves when it ends. The launcher binds its faults: a fault
is recorded as a service's is and ends it; no restart policy applies. At most
64 at once (`noSpace`). Registration is the parent's to do: a child not
registered is not listed, takes no `/proc` command and leaves no crash record.
`/svc/machine`: `ctl` takes `reboot [other]`, poweroff, warmboot; `warm/{kernel,bootfs}`. What the launcher keeps of a registration it checks first: the status page is eager Memory of a fixed size with no pager, and the notes handle a Signal, or the post is `invalid`.

**Per-client services** (`export per-client`): the launcher alone reaches the
root; each user's grant record carries its words, on the `ctl` line and in the
start arguments, so the service knows who asks and what for ([M05-1](../milestones/lld/M05-1-session-trust.md), S8).

**Shutdown.** Before ending anything, write each `shutdown` line, last started
first, waiting until answered or the service ends (cap 60 s), with the waiter
threads and sessions made in advance so a restart works when out of memory.
Quiesce DMA before reset or warm boot. The remote set is stopped last, and a refused warm boot or reboot restarts what was stopped or resets ([remote-loop](../architecture/remote-loop.md) R8).

Not carried: on-demand start (D99, never built; open question 2) and memory-pressure kill bands (decision 20).

## 8. fdio: POSIX over Node

Not in v1 (§10). A descriptor = (fid, offset, flags). Paths cleaned lexically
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

**Not a v1 work item** (decision 3): this is a POSIX-style libc for **ported** C/C++ programs, delayed with Vulkan. Kept as a note.
delayed, and this is revisited when Vulkan returns. Kept as a note.

**Purpose.** Run ported C/C++ code (glmark2, CTS, libc++). Native programs use VectraOS's own C runtime and libraries ([platform §7.3](platform.md)), which are not POSIX. Build this only when the first port is scheduled [changed: F-system-101].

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

**Open.** Which ports need a libc, if any?

## 11. Program linking and loading

Shared libraries with a traditional dynamic loader. New code takes effect when a program or service restarts (decision 47: in-process hot reload is out). This section is the one loader design; storage §4.8 refers to it. `[changed: F-system-105]`

**Purpose.** Run programs from ELF images, share what can be shared, and let a program load plugins.

**Not goals.** No stable ABI before a release: a mismatch is refused. No replacement of code in a running process, no state migration.

### 11.1 Images

| Image | What it is |
|---|---|
| `ld` | the dynamic loader, a static PIE: what the spawner maps |
| program | PIE with `main`, naming the libraries it needs |
| library (the C runtime, ipc, ui, text, theme, an app's own) | ELF shared object with a public header |
| plugin | shared object a program opens with `dlopen` |
| static program: userboot, bootfs, the remote set ([platform §7.1](platform.md)) | everything linked in |

The kernel, loader and boot stage are freestanding. Everything else is dynamic by default: a `module` that says no `kind` is a `program`, and `static` is said by userboot, bootfs, the remote set and the test programs that userboot runs before there is a launcher or bootfs to load libraries from.

### 11.2 One loader, inside the process

The spawner maps only `ld`, parsed by `lib/elf`, and passes the program's image in the startup block. `ld` maps the program and its libraries, relocates and binds them, runs their initializers in dependency order and calls `main`. Loading at start and `dlopen` are the same code, and the list of loaded images is complete from the first instruction `[changed: F-desktop-35]`. (The original bound at start in the parent and `dlopen` inside the child: two paths, and the second's objects were missing from the object list.)

**What `ld` is handed.** Executable Memory for the program and for every library it may load, each named by a path (`lib/libfoo.so`) in the startup block (§7.1). A `DT_NEEDED` name `libfoo.so` is `lib/libfoo.so`; `dlopen` takes such a name or a path. `ld` stays mapped, and the C runtime calls it through a table (`lib/ldabi`): before any initializer it finds the runtime's `vx_ld_attach` among the exports and hands it the table, stamped with the hash of that interface. The spawner maps `ld` at a random place. The list is `vx_images` in `lib/launch`. A launcher with a namespace fills it from bootfs with `memory(exec)` (`vx_images_from_ns`), and then needs no MINT_EXEC; userboot, which starts bootfs, fills it from the boot image itself and is the producer for that.

### 11.3 Format

ELF64, position-independent, built `-fPIC`. All symbols are bound at load (no lazy binding). `ld` accepts a listed set of relocations for each architecture and refuses any other by name, with copy relocations, indirect functions and text relocations. Segments are W^X, data is a private copy, RELRO is read-only after binding, each image has a random base and guard pages. Libraries export only what their public header declares (`-fvisibility=hidden` otherwise), and `ld` refuses two loaded images that export one name `[changed: F-system-121]`. The compiler's runtime symbols (`memcpy` and the rest) are each image's own, hidden.

| Accepted | arm64 | amd64 |
|---|---|---|
| base + addend | `RELATIVE` | `RELATIVE` |
| symbol + addend | `ABS64`, `GLOB_DAT`, `JUMP_SLOT` | `64`, `GLOB_DAT`, `JUMP_SLOT` |
| offset from the thread pointer | `TLS_TPREL64` | `TPOFF64` |
| TLS descriptor | `TLSDESC` | `TLSDESC` |

Every relocation lies in a writable segment. Libraries are built with TLS descriptors on both arches (`-mtls-dialect=gnu2` on amd64), so `DTPMOD`, `DTPOFF` and `__tls_get_addr` do not exist; `ld` answers descriptors itself. Also refused: `DT_INIT`, `DT_FINI`, `DT_REL`, `DT_RELR`, pre-initializers, an executable stack, a segment whose address or file offset is not on a page, and read-only memory longer than its file bytes. Read-only segments are mapped straight from the file's Memory.

An import is looked up in the image itself, what it needs (directly or not) and the program; never in a library that happens to be loaded, so unloading cannot leave an image bound to something gone.

### 11.4 Checks

`ld` makes every check on a read-only mapping, before any code of the image can run `[changed: F-desktop-28]`.

| Check | Against |
|---|---|
| ELF format, relocations, W^X | §11.3 |
| architecture and kernel interface stamp, an ELF note ([platform §7.2](platform.md)) | the running system |
| **interface hash** of each library the image was built against, an ELF note | the hash the library carries |

Also: every import resolves, no exported name is exported twice, static TLS is used only of images loaded at start, every thread-local relocation is of an image, and every initializer and finalizer is in its image's code. A program refused at start exits with `0x1D00 | reason` (`lib/ldabi`) after a log line naming the image; a refused `dlopen` returns null, and `vx_dlerror` says why. All of a load is checked before any of it is bound, and a refused load is unmapped whole.

An image lists in its `needs` note each shared library it was built against, and each library carries its own hash (`interface` note). A contract that is no library (a host's plugin header) works the same way: the header is a module of its own, the host's `module` file says `provides` and the plugin's says `requires` ([M00-1 §3.4](../milestones/lld/M00-1-targets-and-output.md)).

The interface hash is over the library's public headers with macros and inline bodies kept and comments removed. The build writes it (no C compiler does). It stops a stale program calling a changed library, so it is in force from the start and is not versioning. An edit inside a `.c` file leaves it alone: the library can be replaced on disk and programs pick it up at their next start. An edit to a public header means rebuilding the users.

### 11.5 Thread-local storage

The C runtime creates threads and gives each the TLS blocks of the images loaded at start, at fixed offsets from the thread pointer. A library opened later may use TLS through the usual dynamic TLS model. `[changed: F-desktop-72]`

The static area is laid out once, at start: the program's block first, where its linker put it, then the libraries'. Its size never changes, so a library opened later that uses static TLS (the initial-exec model) is refused. Such a library's block is made for every thread when it is opened, and for every new thread when it is made, so the descriptor's resolver only reads the thread's vector (one entry per image, 32) and never allocates. A thread the runtime did not make has no TLS.

### 11.6 Memory, sharing and who may make code

- No mapping is writable and executable (kernel §2.5). Loading needs **no** executable-memory authority: a process maps memory that is already executable.
- Only MINT_EXEC holders make it: **bootfs** (the boot image), the **launcher** (volume apps), **dev push**. Each copies the file into a new exec Memory, finishes writing, unmaps its writable mapping (the kernel publishes shared code once only then), and gives out handles without MAP_WRITE.
- Each producer keeps one object per content hash and hands the same object to everyone, so text and read-only data are shared by all processes. `[changed: F-system-120]`
- Data, GOT and RELRO are private per process.
- The kernel synchronizes the instruction cache on the exec map, and no core running the domain can then execute a stale instruction there (kernel §3.5).

### 11.7 Who may load into whom

**A process loads only into itself.** A debugger can read and write data but cannot make code. A process can load what its namespace serves as executable:

| Source | Served by | Reaches |
|---|---|---|
| `/lib` | bootfs | every program |
| an app's `apps/<name>/lib` | launcher, from files marked executable | that app only |
| a pushed overlay mounted before them | dev push | only processes whose namespace holder has the `push` right mount it |

A manifest without `loads` gets no executable access to any file, its app's included, beyond start-up `[changed: F-desktop-29]`. Loaded code has the whole authority of the process, and a bug in it can corrupt anything the process holds, so a plugin is as trusted as its host. Untrusted extensions are separate processes.

### 11.8 Plugins

`dlopen`, `dlsym` and `dlclose` with their usual meaning, in the C runtime, over paths that §11.7 allows. The §11.4 checks apply: a plugin is built against its host's plugin header and carries that header's interface hash. `dlclose` unmaps when the last reference goes; after that, the caller's pointers into the plugin are invalid, as in any C program. The C names are `vx_dlopen`, `vx_dlsym`, `vx_dlclose` and `vx_dlerror` (`<urt/dl.h>`).

No loader lock is held while an initializer or finalizer runs. A thread that needs an image another thread is initializing waits for that image alone; the initializing thread itself goes on. An initializer that waits for a thread that needs the same image still waits for ever, as anywhere. A library found while it is being finalized is loaded afresh. Libraries' finalizers run at `dlclose` only, not when the program exits.

### 11.9 Changing code on a running machine

Build, push ([remote loop](../architecture/remote-loop.md)), restart. The supervisor restarts services and drivers behind the same endpoint and clients reattach (§5.1); an app is closed and started again. A pushed library reaches a program when that program next starts. `vx` sends every image whose content differs as one set, and reports which running programs still have the old ones.

### 11.10 Faults of the original and their fixes

| Original | Here | Finding |
|---|---|---|
| Initializers ran before exports and hash were checked; refused images stayed mapped | check, then map and run; refused is unmapped | F-desktop-28 |
| Exact build ID per library: a library could not change alone | interface hash of the public headers | F-desktop-34 |
| Parent-side binding and in-process `dlopen`; incomplete object list | one loader, one list | F-desktop-35 |
| Initializers under the loader lock (deadlock) | initializers run with no loader lock held | F-system-105 |
| Flat global lookup, COPY relocations, program definitions win | each exported name is defined by one image; no COPY | F-system-121 |

Kept from the original: bind all at load; W^X and RELRO; text filled once and never writable again; never run code of an image built for another system; write-then-rename.

### 11.11 Budgets and checks

Limits are in [platform §5](platform.md): `sys.spawn_to_main`, `dl.bind_toolkit`, `dl.private_per_process`. They report. As measured in M3 (no toolkit exists, so the program is the loader test's own, with `liburt` among its images): `dl.bind_toolkit` is the time from `ld`'s start until everything is loaded and bound, before initializers, the best of eight starts; `dl.private_per_process` is the pages of the writable segments of what is loaded, `ld`'s own data not counted. Tests: each refusal of §11.4 has a refusing image, with a canary that proves none of its code ran; initializer order; TLS in threads started before and after a `dlopen`; fuzz the ELF parser and whatever `ld` reads.

### 11.12 Trusted processes

Decided (18): user-built (pushed) images may load into the compositor and other trusted-path processes, only through the `push` right, with a lamp showing while any is loaded.

## 12. TLS 1.3 client

**Purpose.** HTTPS etc. for protocol services. A library in the service's process, not a file service; applications never link it (D190). Build it with its first consumer (webfs); the original has only a test user [changed: F-system-106].

**Out:** server side, TLS <= 1.2, 0-RTT, resumption, client certificates, HelloRetryRequest, revocation, CT, name constraints.

**Shape.** Sans-IO core (`bytes in -> bytes to send + plaintext`), blocking wrapper over a byte-stream transport. In C: the connection owns the transport, keys are zeroed on close (`memset_explicit`), and the CSPRNG and clock are passed in as interfaces; the caller does not pass entropy bytes or a time integer [changed: F-system-107].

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

**Built in M4** (`lib/trace`): the region, the writer and the reader; a ring is taken and given back by a thread's whole 64-bit id, and a thread that finds none is counted (`refused`, header). A record's `tid` is the id's low half, the thread's slot; the whole id is in its ring's header, and in the kernel's switch and sample records (`b`). Kernel rings have no process id and no frames yet. Not built: the recording service, its files, and the runtime taking a ring at a thread's start and end.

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
| Header | directives to first blank line: page NAME 1-8 (first), summary (no full stop), names, src, keys, lang c\|rc, host |
| Blocks | by line start: blank, `# `, `## `, `- `, `: ` term, two-space continuation, `\|` table row, fence, `@node id title` |
| Inline | backtick literals, `<param>`, `name(N)`, `{label\|target}`; targets name(N)[#node], #node, https/gemini/gopher URL |
| Fences | text (default), usage, c, rc; <= 80 columns |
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
