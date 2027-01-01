# Services: design

Scope: network, name service, node-to-node access (9P gate, remote sessions), factotum, time, crash records, console and input, plumber, /proc, power, audio, board test.
Not here: file system services, block services, the compositor, launcher, devmgr, drivers (other documents). Where a service leans on one of those, the dependency is stated as an assumption (A-n).

Remote sessions are a first-class goal, built before the desktop ([remote loop](../architecture/remote-loop.md)). Swarm membership, unlock answering and replication are deferred (§3.4, §3.6). Services are dynamic programs like any other ([system §11](system.md)), except the remote set ([platform §7.1](platform.md)), which is statically linked in bootfs. Until a release candidate's feature freeze no protocol or format version is enforced: both ends are built together. Product prefix, ports and magic numbers: [names](../architecture/names.md).

The first release candidate is the Orange Pi 6 Plus with every base component and no GPU, NPU or VPU driver ([scope](../architecture/scope.md)).

Marks: `[changed: F-services-NN]` = differs from the Swift original; the finding says why. "(read)" = behaviour read in the original's code. "(doc)" = taken from a man page or decision only. "(proposed)" = new here, not in the original.

---

## 1. Purpose and scope

A service is a user program that serves a file tree (and, where bulk or typed calls demand it, typed sessions) and holds only the authority its manifest grants. In this page a *channel* is a session ([system §3.3](system.md)). Plan 9 is the model for the trees (`/net`, factotum, plumber, ndb, `cons`/`mouse`, `/proc`), not for their permission system.

| Service | Tree (usual mount) | Holds | Purpose |
|---|---|---|---|
| net | `/net` | one NIC data path | IPv4/IPv6, TCP, UDP, DHCP, neighbour discovery |
| ndb (cs, dns) | `/net/cs`, `/net/dns` | net, database files | dial-string translation, DNS |
| gate | `/svc/gate` | net, factotum, namespace to export | node-to-node: listen, authenticate, export, import, remote sessions |
| factotum | `/mnt/factotum` (per client) | keys | authentication without giving keys to clients |
| time | `/svc/time` | right to set the clock | wall clock |
| console | `/svc/console` | log ring, boot framebuffer | log on screen |
| input | `cons`, `kbd`, `mouse` | input devices, console write | one event stream; keyboard layout and repeat; text views |
| plumber | `/mnt/plumb` | launcher start | message routing |
| power | `/svc/power` | cpufreq writes, thermal readings, power-off | thermal and performance policy |
| audio | `/svc/audio` | audio playback lease | mixer |
| keyd | admin only; `unlock` through `gate` | trusted prompt, console, `fs` unlock capability | volume passphrases (decision 22) |
| board-test | – | read and control of most of the above | hardware acceptance run |

`/proc` and crash records belong to the launcher (§3.11). `cpu`, `9gate` and the node's other listeners are one service, **gate** `[changed: F-services-06]`.

`keyd` is its own service (decision 22). It asks for a volume passphrase with the compositor's trusted prompt when the compositor is up and on the console otherwise, also takes a typed `unlock` from an `admin` session, passed on by `gate` (decision 39), unlocks `fs` over an admin capability, and holds the key in locked memory so that a restarted `fs` needs no second prompt ([storage §4.6](storage.md)). `fs` does no console or network I/O. It is not part of the remote set.

### Assumptions on other areas

| A | Assumption |
|---|---|
| A1 | The launcher starts services from manifests, supervises them, and keeps each service's endpoint. It mints the client badges itself; a badge's cookie is a grant-record id, and a restarted service asks the launcher for the table. A client reconnects to the same endpoint with its identity intact ([system §7.3](system.md), D100). App grants and install records are in a trusted store outside the encrypted volume, writable only by the launcher. |
| A2 | A grant record carries the scope words and, for a confined subtree, a (path, rights) pair (factotum uses the words; so do net and the plumber). |
| A3 | devmgr publishes device directories (`ether0/{clone,addr,stats,…}`, `audio/0`, `thermal`, `cpus`, `rtc0/rtc`, `framebuffer`) and gives each input driver its own channel to the input service. |
| A4 | The file system offers atomic replace (write new file, sync, rename over). Required by §2.6. |

---

## 2. Common concepts and invariants

These apply to every service. The original had each service solve them separately, or not at all.

### 2.1 One server library
- One server library for every service: [system §4.7](system.md), with these file kinds. A service declares files: **text** (whole-value read, line write), **stream** (read waits for data, write waits for room), **ctl** (one command per write), **directory** (static or refreshed on walk), **typed** (hands out a session of a protocol).
- A stream is either shared or **per channel** (each open has its own reader state).
- A held call (read with no data, write with no room) is woken by `ready(file)`. `ready` wakes every held call on that file and only that file. A service that makes several files over one source must signal each; the library should make the waiter set belong to the **source object**, not the file name, so this cannot be forgotten `[changed: F-services-42]`.
- **Server model.** One dispatcher thread per server, which may keep reply tokens and answer them later. A held call is a reply token kept in a table.
- **Clients** need not block: `call_start` returns a pending call that is a wait-set source and can be cancelled, and several calls may be in flight on one session ([kernel §3.4](kernel.md)).
- **Cancel** is the kernel's. When a held call is cancelled, times out or loses its caller, the server gets CALL_GONE naming the token and drops the waiter `[changed: F-services-14]`. There is no cancel message or method. A client that must know whether a write happened uses an operation that says so.
- Errors come from the one error enum of the system layer.

### 2.2 Authority is what you were handed
- No service authorises by comparing a path string, a program name, or a conversation number `[changed: F-services-15, F-services-24]`.
- Scope is **deny by default**: a client with no scope words gets nothing beyond the harmless read-only files `[changed: F-services-01]`.
- Each mutating interface has its own grantable tree: e.g. `power/status` and `power/test` are different grants; `console/write`, `console/handoff`, `input/kbin`, `input/mousein`, `time/ctl` likewise `[changed: F-services-35, F-services-39]`.
- A client object (conversation, stream, lease, auth session, port reader) belongs to the session that made it and dies with that session. It is named in other clients' views for listing only, never openable by them.
- These are opaque handle types that only their service constructs; the kernel handle behind each is what is enforced. Conversations and leases are closed on every path (`[[nodiscard]]`, cleanup attribute, leak check in debug builds).

### 2.3 Bounds
Every queue, table and pool has a stated bound and a stated behaviour at the bound. No thread or fiber is created by a remote peer without a global and a per-peer limit `[changed: F-services-08]`.

### 2.4 Time limits on peers
Every wait takes a deadline and a leeway ([kernel §3.1](kernel.md)). Any wait on something outside this machine has a deadline: handshake (10 s), idle gate connection (keepalive or ping every 30 s, dead after 3 misses), DNS query, TCP (keepalive available and on for gate connections) `[changed: F-services-13]`. (Values proposed.)

### 2.5 Restart and device loss
- Supervision is one library (policy and restart counters), used by the launcher for services and by devmgr for drivers. Clients follow one rule, [system §5.1](system.md): reconnect and retry a side-effect-free batch once.
- Every service declares what state survives its restart: **kept** (on the volume), **rebuilt** (re-derived from others on start), or **lost** (documented).
- A service that registered something with another service (a listener in net, a tree in gate, a key in factotum) re-registers when that service restarts. Registration is by *desired state*, reconciled in a loop, never by a one-shot "asked" flag `[changed: F-services-11, F-services-12]`.
- A lost device is an ordinary state of the service (link down, no sound card), not a process exit `[changed: F-services-45]`.

| Service | Kept | Rebuilt | Lost on restart |
|---|---|---|---|
| net | static configuration | DHCP, RA, neighbours | all connections |
| ndb | database files | DNS cache | – |
| gate | listeners, trust, imports (desired state file) | sessions re-dialled | live sessions |
| factotum | node key, keys marked `keep` | – | typed passwords, "once" consents |
| plumber | user rules file | ports | held and unread messages |
| input | keymap choice | – | typed-ahead input |
| audio | volume (proposed) | device lease | streams |
| power | – | step (starts highest) | test zones |
| keyd | – | – | the held key: it asks again |

(The "kept" rows for gate, factotum, plumber are proposed; the original keeps none of them.)

What gate and net need in order to be reached (the node files: node key, trusted keys, network settings) must be readable before any volume opens. It is kept unencrypted in `\vectra\node\` on the ESP (decision 25), so anyone with the disk can impersonate the node. The boot stage reads it and it arrives in memory at userboot ([platform §3.3](platform.md)), so holding a session needs no disk driver. Changes (`trust`, settings) are written back through the ESP service; where that is not up they last until reset. (M5 writes `trust` back and not the network settings, §3.1.)

### 2.6 Persistent files
Replace files atomically: write `name.new`, sync, rename. Never overwrite in place then truncate `[changed: F-services-17]`. One mount point for the writable volume for all services: `/data` `[changed: F-services-30]`.

### 2.7 Text formats
One quoting rule (rc-style `'…'` with doubled quote), one tokeniser, one ndb tuple parser, in one library used by every ctl file, prompt, plumb attribute and start line `[changed: F-services-46]`. A ctl write is exactly one command; an unknown or unsupported command is an error, never ignored `[changed: F-services-20]`.

---

## 3. Interfaces

### 3.1 net

```
/net/
  tcp/clone  tcp/N/{ctl,data,listen,local,remote,status,err}
  udp/clone  udp/N/{…}
  ipifc/0/{ctl,status,local}
  iproute    arp    ndp    log
  ether0/…           (devmgr's, union-mounted)
  cs  dns            (ndb's, union-mounted)
```

Dial strings: `proto!host!service`; `net!` expands to the protocols a call may use; `*` means any local address.

| ctl command | State allowed | Effect | Errors |
|---|---|---|---|
| `connect addr!port` | idle | TCP: SYN, **this write is held** until established or failed. UDP: set peer | in use, unreachable, refused, timed out |
| `announce [addr!]port` | idle | TCP listener / UDP bind. The local address is honoured `[changed: F-services-19]` | address in use, not ours |
| `hangup` | any | abort; also aborts a held connect `[changed: F-services-22]` | – |
| `close` (proposed name for the original's graceful shutdown verb) | connected | send FIN | not connected |
| `keepalive [ms]` | connected | enable | – |
| `ttl n`, `tos n` | any | implemented or refused `[changed: F-services-20]` | unsupported |

Rules:
- `clone` returns a conversation **owned by that open**. `data`, `listen`, `local`, … are reached through the returned directory handle. Other clients see `N/status`, `local`, `remote` only if granted the `inspect` scope; they cannot open `data` or write `ctl` `[changed: F-services-24]`.
- A held connect is answered by the handshake's outcome. A second write to `ctl` while it is held is processed as a command, not taken as the held one `[changed: F-services-22]`.
- `listen`: opening it on an announced conversation waits for a call and yields a new owned conversation. Backlog 8 per listener; further SYNs are dropped (read).
- `data`: a read returns up to the requested bytes, 0 at peer's FIN; a write waits for send-buffer room. A bulk ring may be attached so a flowing stream needs no call per chunk (D67/D93).
- Errors are a closed set of symbolic codes with a text; the text is also left in `err`.

Grant scope words (proposed): `dial [proto!host!port-pattern]`, `listen [port-pattern]`, `inspect`, `admin` (ipifc, iproute). Default none `[changed: F-services-24]`. The word after `dial` or `listen` is its pattern unless it is one of those two words; it is never read as a scope of its own. A pushed program may wire each service once.

Protocol requirements (RFC numbers are the standard; "had" = in the original):

| Area | Requirement | had |
|---|---|---|
| TCP | RFC 9293; window scaling, timestamps, SACK as chosen; RFC 6298 RTO; RFC 6528 ISNs; RFC 5961 with challenge-ACK rate limit | mostly; no rate limit, no keepalive |
| Ports | ephemeral source ports random (RFC 6056) `[changed: F-services-26]` | sequential from 49152 |
| ICMP | echo; destination unreachable and packet-too-big delivered to the owning conversation; path MTU discovery whenever DF is set `[changed: F-services-23]` | echo only |
| IPv4 fragments | reassemble with a small bounded buffer (proposed), or clear DF and say so | none |
| Neighbours | RFC 4861 states: reachable → stale → probe; never drop a used entry on a fixed timer `[changed: F-services-27]` | freed after 120 s |
| DHCP | RFC 2131 incl. random jitter; re-verify the lease on link up (INIT-REBOOT) `[changed: F-services-27]`; address-in-use check before use unless the owner keeps the current choice | used at once, checked after |
| Loopback | `127.0.0.1`, `::1` `[changed: F-services-27]` | none |
| Interfaces | N interfaces, each a directory under `ipifc` | exactly `ether0` |

One configuration authority per interface: `ipifc/N/ctl` chooses `dhcp` or `static`; choosing one stops the other (inferred that the original let both write).

Internal structure (proposed):
- One fiber/thread owns the stack; clients and the device post work to it. No global lock shared by every conversation and the sender `[changed: F-services-25]`.
- Events carry the conversation they concern; only its waiters wake.
- One copy each way: device buffer → connection receive ring → client ring. Views over the ring; a packet buffer is returned to the device exactly once, checked in debug builds.
- Table sizes are one constant per protocol, and the number advertised equals the number that works: e.g. 64 TCP and 32 UDP conversations, TIME-WAIT kept outside the connection table `[changed: F-services-21]`. Buffers allocated per live connection (proposed 256 KiB each way, grown on demand).

`ipifc/N/status` reports only real values `[changed: F-services-29]`.

**As built in M5.**

- *Tree.* `tcp`, `udp`, `ipifc/N`, `iproute`, `arp`, `ndp` and `ctl` (the launcher's grant records); `cs` and `dns` come from ndb's union mount. Not built: `log` (net's messages go to the kernel log, which the log service serves, §3.6a) and `ether0/` (devmgr publishes a card as one port service, `/dev/net/netN`, with no tree to mount).
- *ctl.* `keepalive [ms]` is off until written (RFC 9293 §3.8.4), 30000 without a number, 0 off, otherwise 100 to 3600000; three probes unanswered end the connection. gate writes it to every connection it takes or dials. `ttl` and `tos` are refused.
- *Data path.* A read or a write of `data` is a call. No ring attaches (D67/D93): the server library and the node session have no bulk attach for a file yet, so `net.stream_calls` and `net.copies` (§5) are not checked. A connection has 64 KiB to send and 16 KiB to receive, allocated when it connects or is accepted, not 256 KiB grown on demand: 12 receive buffers are posted to a card and there is no SACK, so a wider window would be lost in part and sent again.
- *IPv4 fragments* are reassembled into at most 1480 bytes of payload (what one unfragmented datagram carries here), four datagrams at once per interface, each for 15 s; an overlap or an odd field drops the datagram. Ours go out with DF set. IPv6 fragments are dropped.
- *Interfaces.* Up to four. A card is given the lowest free `ipifc/N` when its link first comes up (at once, for a driver that reports no link changes) and keeps it, so `ipifc/0` is the first card with a wire in it, whatever its number; net learns of a later change by a link request its driver completes (`drvclass/net.h`), and asks DHCP again. `ipifc/0` is there from the start, another from when a card is given it (a card is seen within 10 s once net has run for 30 s). The node file sets interface 0; the others ask DHCP until their `ctl` says otherwise. One TCP spans them. A datagram leaves by the interface that has its source address, else the one whose network (longest first), then gateway (lowest number), leads to the destination; there are no metrics, no zone in an address (a link-local peer not yet heard from is asked on interface 0), and nothing is forwarded from one to another. Broadcasts leave by interface 0. ndb reads `ipifc/0/status` alone, so the DNS servers another interface is told of are not used.
- *Settings* changed through `ctl` are not written back: `node-net` is read-only ([M05-1](../milestones/lld/M05-1-session-trust.md) §3.4), which is followed where §2.5 says otherwise.
- *TCP* has no timestamps or SACK.

### 3.2 ndb: cs and dns

`/net/cs`: write a dial string, read back lines `clonefile address!port`, in preference order. `refresh` rereads the database. `/net/dns`: write `name type`, read answer lines. Both are per-open request/reply.

- Database: ndb(6) tuples. Files, in search order: the image's read-only base, then `/data/lib/ndb/local`. The user can change names without rebuilding the image `[changed: F-services-30]`.
- `ndb` is a service of its own beside net; a client that wants it mounts it after net (`mount /net ndb after`). It is not in the remote set: a session holds without it. Until there is a volume (M9) the database is the boot image's alone (`services/ndb/common`).
- A dial string is `proto!host!service`, proto `net`, `tcp` or `udp`; a dns type is `ip`, `ipv6`, `cname`, `ns`, `ptr`, `mx` or `txt`. A DNS server the database names for our network (`ipnet= … dns=`) comes before one the interface was told of.
- cs yields clone paths relative to the caller's `/net`, not a hard-coded `/net` (proposed; original hard-codes it, a documented BUG).
- Resolver: random id **and** random source port; accept only replies from the server asked; cache only records within the bailiwick of the question (the queried name and its CNAME chain); cache bound 512, negative caching per RFC 2308; TCP on truncation; EDNS0 advertised size 1232 (proposed) `[changed: F-services-26]`.

### 3.3 gate: one authenticated front door

One program, one port (proposed: 17019, [names](../architecture/names.md)), one Noise handshake, one trust check, then a service selector `[changed: F-services-06]`. This is the one definition of the node-to-node protocol; [system §6](system.md) holds only the 9P mapping.

```
transport   Noise_IK_25519_ChaChaPoly_SHA256; frames: 2-byte BE length + ciphertext
prologue    "vectra gate 1"          (a fixed string; no compatibility promise)
first record from initiator:  service name + arguments
services    export <tree>       9P2000 (+ vectra extensions) serving a granted tree
            <op> …              a built-in operation; a command session (`session <command>`) from M11
plain port 564 (optional, off by default): unauthenticated 9P2000 for v9fs/9front, per listener allow list
```

- Keys: the node's static key lives in factotum; gate receives transport keys only, never the private key (read; keep).
- No rekey: a connection is closed after 2^32 records in a direction or 24 h (original never rekeys). One connection carries one operation ([M05-1](../milestones/lld/M05-1-session-trust.md)).
- No version is negotiated or checked until a release candidate's feature freeze; records are still bounds- and type-checked when decoded. A push sends a consistent set from one build, and the host tool keeps the client built with each base until a newer one is committed ([remote loop](../architecture/remote-loop.md) R10, R12).

**Trust.** One static list of keys with roles, added locally or by the image build. Each service requires a role: `session` needs `terminal`; `export` needs any listed key or a per-export key list `[changed: F-services-06]`.

**ctl** (`/svc/gate/ctl`, admin scope only; M5 builds `import` and `unimport` alone, and `trust` and `untrust` are session operations): `trust KEY [role…]`, `untrust KEY`, `export NAME PATHHANDLE`, `listen`, `unlisten ADDR`, `import ADDR NAME [aname]`, `unimport NAME`. All reversible and retryable; a failed import's name is free for a new attempt `[changed: F-services-11]`.

**Export.**
- What is exported is a **directory handle** granted to gate, not a path resolved in gate's namespace. Fids hold open node handles and walk relative to them; renames by others do not retarget a fid `[changed: F-services-15]`.
- A tree that must not expose some files (the file system's `ctl`) is served as a separate subtree without them; gate has no name blacklist `[changed: F-services-15]`.
- Access mode per export: `ro` or `rw` (proposed; original: every admitted caller gets read-write).
- `Tversion` may arrive at any time and resets all fids (9P requirement); duplicate tags are a protocol error (proposed; unchecked in original).
- `Tflush` cancels gate's pending call for that tag (§2.1) and answers at once `[changed: F-services-14]`.
- Requests in flight are bounded per connection (e.g. 64); excess waits in the socket.
- 9P2000 errors are strings on the wire; keep one table code↔string at the edge only.

**As built in M5.** The export list is what gate's manifest mounts at `/export/<name>`, fixed with the image; the shipped one is `log` alone, which `vx log` already gives every listed key. Every listed key may export every name: per-export key lists, `rw`, `.vx` extensions and `ctl export` are not built. A request is `export <name>`, then 9P2000 both ways in data records, served one message at a time (so a `Tflush` finds nothing pending; no read waits). `vx export NODE NAME ls|cat|stat` is the host's side. Import is described below.

**Import.**
- A mounted remote tree has states `dialing → ready → lost → dialing…`; on loss held calls fail with `disconnected`, and new walks succeed after redial `[changed: F-services-13]`.
- Between VectraOS nodes, extensions carry what 9P lacks: rename across directories, truncate, sync, attributes, watch (D151). Without an extension the operation returns `unsupported`.
- Directory reads keep the server's cursor; no rescan from zero.

**Import as built in M5** ([M05-1](../milestones/lld/M05-1-session-trust.md) §3.5).
- `ctl import [tcp!]ADDR[!PORT] NAME [aname]`, by a session granted `admin`; ADDR is numbers, not a name. The write is held until the tree is there or fails. `unimport NAME`.
- The peer must hold the key of the trust entry named NAME with role `server`, which lets that key do nothing here. Nothing else is imported.
- The tree is `/n/NAME` of gate's own tree (`mount /n gate/n`): any program with `use gate` can read it. It is not placed in any other namespace.
- Read-only: no write, create, remove, rename, attribute or watch, and no `.vx` extensions. A file read is a pure read.
- A directory is listed again for each walk or read from its start, so the cursor rule above is not built. At most 4 imports, 1024 nodes each, paths of 16 names.
- After `ready`, a loss is dialled again each second until `unimport`. Imports are not saved: a restart of gate forgets them.

**Built-in session operations.** Served by gate and the remote set itself, so they work with no shell, volume or desktop:

| Operation | Effect |
|---|---|
| `status` | build, slot, trial and commit mode, services |
| `log` | the log ring's tail since boot, then follow, with sequence numbers |
| `push` | files into memory on the node, length and SHA-256 checked before use |
| `run` | start a pushed program |
| `restart` | restart a service or driver, or replace it with a pushed one; install a pushed program or library ([system §11](system.md)) |
| `warmboot` | start a pushed kernel and bootfs without firmware ([platform §4.4](platform.md)) |
| `update`, `commit`, `rollback` | slot update and trial ([platform §3.5, §4.2](platform.md)) |
| `reboot` | `reboot other` asks the loader to start the other OS once ([platform §4.1](platform.md)) |
| `panic-record` | the verified record of the last kernel panic |
| `unlock` | pass a volume passphrase to `keyd` (decision 39; needs `admin`). The passphrase crosses the network inside the session, and a stolen `admin` key can try passphrases; failed tries back off ([storage §4.6](storage.md)) |

The operations that change the machine need role `admin` (proposed). Replacing part of the remote set while it runs is itself a trial: the old image is kept, and restored unless the host reconnects within 30 s (proposed).

**Command session** (cpu). `session <command>` runs rc when the image has it.
- The client offers a tree it *chooses*: by default console (`/dev/cons`, `consctl`, notes) and its current working directory; `-n` adds named directories. It never exports `/` by default `[changed: F-services-05]`. The command sees it at `/mnt/term`.
- The server builds the session namespace from a **session manifest**, narrower than gate's own authority; no factotum or gate ctl unless the caller's role is `admin` `[changed: F-services-05]`.
- Exit status returns to the client on every transport `[changed: F-services-09]`.
- Interrupt from the client reaches the session's program on every transport `[changed: F-services-10]`.
- At most N concurrent sessions (proposed 8).
- The clear-text serial link exists only as a development image option with its own build flag, not as a second product transport `[changed: F-services-07]`.
- On-link restriction, if kept, is asked of net as a typed query ("is this address on-link?"), not parsed out of `/net/iproute` text.

### 3.4 swarm (deferred)

Not in the first release candidate: trust is gate's static list. Kept for when it returns: one membership file in ndb form (nodes, keys, roles), accepted only if signed by the swarm's signer with a higher `serial` `[changed: F-services-16]`, distributed over gate and applied atomically, with roles **reconciled**, not merely started `[changed: F-services-12]`.

### 3.5 factotum

Protocols: `pass`, `scram-sha-256` (RFC 5802/7677), `ed25519` (RFC 8032, server signs), `noise-ik`. McCallum-Relyea (`mcr`) returns with unlock (§3.6).

Per-client tree: `auth` (typed: `start(pattern, role)`, `publicKey(pattern)`), and with `admin` also `ctl`.

| Operation | Rule |
|---|---|
| scope | grant lines are key patterns; a request must lie **within** one. **No grant lines = no keys** `[changed: F-services-01]` |
| create key | only `ctl key …` / `ctl generate …` or a grant line marked `generate`. Looking up a public key never creates one; the node's own noise-ik key is made once: `vx` writes it at first deploy, and factotum generates one only where none exists and it can save it `[changed: F-services-02]` |
| match | exactly one key must match; two matching keys is an error naming both (proposed; original takes the first) |
| `pass` | returns the secret to the client, so it needs a grant line that says `pass`, and consent `always` by default |
| consent | `never` \| `once` (per app and key, until restart) \| `always`. A question dies with its session (original leaves it on screen) |
| scram | store salted StoredKey/ServerKey, not the password, where the user supplied it for server use `[changed: F-services-03]` |

Auth session: `start` carries the parameters; `step(peerBytes) -> (bytes, done)` (for `noise-ik` as responder, `step` then `accept`, so trust is judged before an answer exists; [M05-1](../milestones/lld/M05-1-session-trust.md) §3.3). M5 builds `noise-ik` alone, with no key generation: `vx` writes the node key. Parameters are not passed as a first "peer message" `[changed: F-services-03]`.

Lock screen: factotum is the password checker and is the compositor's lock client ([desktop §3.6](desktop.md)): it says it is ready, asks the unlock question, verifies the password itself and unlocks. It keeps reconnecting for as long as it runs (backoff to 5 s) and never gives up `[changed: F-services-04]`.

Storage: `keep` keys in `/data/lib/factotum/`, atomic replace, encrypted by the volume. The node key is the exception: it is one of the node files on the ESP (§2.5, decision 25). Slot images carry no secrets.

Secrets are zeroed on close (`memset_explicit`) and never copied into a second buffer.

### 3.6 Unlock answerer (deferred)

Not in the first release candidate; the volume keeps its key-slot type. Kept for when it returns: a McCallum-Relyea answerer (Tang's model: being on the network unlocks the disk) on its own unauthenticated listener, with a 5 s request deadline, at most 4 concurrent, a rate limit, an optional allow list and a key rotation command. A node must be able to ask **before** its own volume is open `[changed: F-services-18]`.

### 3.6a log

One service, statically linked, of the remote set (M3). Started with the log's
memory (`resource debuglog`) and its endpoint. It keeps no records of its own:
each reader goes over the kernel's ring (kernel §3.8), so a restart loses
nothing the ring holds. Tree:

| File | Content |
|---|---|
| `log` | a stream, each open its own: the records still in the ring, oldest first, then those that follow. One line a record, entry grammar (system §15): `seq= time= severity= domain= core= text=`, time in nanoseconds on the counter clock, newlines and NULs in the text shown as spaces; `lost=N` where the ring overwrote N records before the reader came to them. A read with `wait` is held (and cancellable); one without answers `wouldBlock` when it has had everything |
| `status` | `slots=`, `readers=`, `lost=` |
| `ctl` | the endpoint holder's grant records (system §4.7) |

### 3.7 time

- `status`: source, UTC text, ns since epoch. `ctl` (admin): `set YYYY-MM-DDThh:mm:ssZ`.
- Sources in order: firmware clock (at boot, by kernel), RTC driver (wait up to 20 s), NTP (proposed, Q7), manual.
- Set with sub-second precision; write back to the RTC where a driver can. Tell interested services of a step (timers/budgets use monotonic time only).
- Text format as ISO 8601 with `Z`; years ≥ 1970.
- The status read must not wait behind a driver read (original holds one lock for both).

### 3.8 console

- Reads the kernel log ring (read-only, overwrite reader) and waits on `log_watch`; the record layout is [kernel §3.8](kernel.md) (sequence, time, CPU, severity, domain id, 160 bytes of text) `[changed: F-services-34]`.
- Draws on the boot framebuffer until a compositor takes the screen via `handoff(channel)`; draws in a compositor window after; returns to the framebuffer if the window dies.
- Tree: `status`, `screen` (text), `write`, `kprint` (stream of the last 64 KiB then follow, per reader), `handoff` (compositor grant only) `[changed: F-services-35]`.
- Sends the compositor nothing until the framebuffer is released (handoff reply means "I will not draw again").
- A console restarted while a compositor owns the screen must not draw on the framebuffer (needs an ownership token from devmgr/compositor; original draws over the desktop, doc).

### 3.9 input

One service for all input devices. It gives the compositor one event stream (usage, text, modifiers, motion; [desktop §3.2](desktop.md)), owns keyboard layout and repeat, and serves `cons`, `kbd` and `mouse` as text views of the same state `[changed: F-desktop-14]`.

Keyboard tree: `kbd`, `cons`, `consctl`, `kbmap`, `layout`, `layouts`, `kbin`, `kbdin`.
- `kbin` records: `(HID usage u8, down u8)`; a writer's held keys are released when its session closes.
- `kbd` messages NUL-terminated: `k`/`K` + keys held, `c` + rune. While any `kbd` reader is open, runes go there, not to `cons`.
- `cons` cooked: ^H erase, ^W word, ^U line, newline ends, ^D end of input, line ≤256; raw while a `consctl` that wrote `rawon` is open.
- Layers: none, shift, altgr, ctl, shiftaltgr, mod4, altgrmod4. Layouts us, uk, de. Modifiers are per seat (shared across keyboards), held keys per writer.
- Delete on the console interrupts the foreground process group: the launcher delivers a note to the group, which is a launcher concept; the kernel has no signals `[changed: F-services-32]`. A terminal stream is the same protocol everywhere ([desktop §3.13](desktop.md)).
- Echo and `cons` writes go to the console through a bounded queue drained apart from input; keyboard processing never waits for the screen `[changed: F-services-33]`.

Mouse tree: `mouse`, `mousein`, `mousectl`.
- `mousein` records, one per line: `m dx dy b [msec]`, `A x y b [msec]` (pixels), `a x y b [msec]` (0…2^31 across screen). Buttons 1,2,4 = left, middle, right; 8,16,32,64 wheel, momentary.
- `mouse` reads: 49 bytes `m x y b msec ` (four 11-wide fields). Position is latest-wins; button changes are counted edges, queue 16.
- `mousectl`: `buttonmap`, `swap`, `scrollswap`, `accelerated [n]`, `linear`, `reset`, `screen W H` (window system only).

### 3.10 plumber

Tree: `send`, `rules`, one file per port, `status`.
Message (plumb(6)): lines `src dst wdir type attr ndata`, then `ndata` bytes.
Rules (plumb(6)): rulesets of `object verb arg` lines; `plumb to PORT`, `plumb app`, `plumb client`, `plumb start`; variables.

| Rule | |
|---|---|
| route | first ruleset whose patterns match wins |
| delivery | every open reader of the port gets a copy; reader queue ≤32; overflow leaves one `lost` record with a count, as in every event queue (the system layer's queue library) `[changed: F-services-36]` |
| no reader | `client`: start, hold ≤32; `app`: ask launcher, hold; `start`: start and drop; else error |
| rules | user rules file on the volume, **searched before** the built-ins, replaceable (truncate) `[changed: F-services-36]` |
| grants | `send`; `read PORT`; `rules` (admin). Default: `send` only `[changed: F-services-36]` |
| starting | only through the launcher, with the target's own manifest; the plumber loads no programs itself (proposed: drop `client`/`start` loading from the boot image) `[changed: F-services-36]` |

### 3.11 proc and crash records

Both are the launcher's `[changed: F-services-37, F-services-38]`. It is every domain's fault handler, so there is no separate crash service and no process is held for a debugger.

```
/proc/N/{status,args,ctl,note,notepg,jobs,regs}   /proc/cpu   /proc/memory
```
- The launcher learns of ends through `domain_watch` (DOMAIN_GONE on an endpoint, no source limit) and reads end code, cause, CPU time and pages with `info(domain)`; a fault call carries the thread handle for registers ([kernel §3.3, §4.3](kernel.md)).
- `status`: Plan 9 columns. Fields the kernel does not provide are not faked (Q8).
- As built in M3: N counts the services' instances from 1; `status` is one line, `name pid state cpu-ms pages priority`; `args` is the program and the manifest's arguments, quoted (§2.7); `cpu` gives `busy N`, and a second read from the start on one open waits for a change; `memory` gives `total N` and `free N` in bytes. `/proc` is mounted by manifest and shows every service; the narrower `own` scope waits for jobs.
- `ctl`: `kill`. There is no `stop`/`start`.
- `note`: any text of at most 127 bytes ([system §7.2](system.md)); `notepg` sends it to the process group.
- N is never reused within a boot (use a 64-bit sequence). Registered children have their own ([system §7.3](system.md)).
- Grant scope: `own` (the caller's job and below, default), `all`. Processes holding hardware are not killable by anyone but the launcher.
- `/proc/cpu`: `busy N` percent, sampled 1 Hz only while open; read waits for a change.

Crash records:

```
/data/crash/N
crash=user pid=… tid=… program=… time=… exception=… address=… pc=…
[registers]  [backtrace] "i 0xaddr object+0xoff"  [objects] "base size perms offset name"
attributes: Crash:Kind Program Pid Time Fault Address Count (Message for kernel)
```
| Policy | Value (read) |
|---|---|
| merge | same program, exception, object-relative pc within 10 s → count++ (also across restarts of the recorder) |
| as built | the launcher's `crash/N` (system §7.3). Objects are the code segments listed in the process's status page: a dynamic program's libraries and `ld` among them |
| keep | 32 records, 4 MiB; the one longest unseen is evicted. A merged fault raises the count and keeps the first one's detail; the 10 s run from the last one (`lib/crashlog`) |
| no volume | kept in memory; readable over a remote session |

Kernel panics: the next boot verifies the record, user space stores it as kind `kernel` and clears it, and `panic-record` (§3.3) returns it. Its layout and place are defined only in [kernel §4.5](kernel.md). On the Orange Pi 6 Plus RAM reads zero after a reset, so expect it to be lost; the serial console is the panic channel there.

### 3.12 power

Inputs (from devmgr): `cpus` (CPPC: per-CPU lowest/nominal/highest performance and frequencies, desired register), `thermal` (per zone temperature, passive, critical, polling; tenths of kelvin).

Policy (read; keep): 8 steps, start highest. Any zone ≥ critical → orderly power-off (fs commit, devmgr quiesce), retried if still up after 10 s. No zones → highest. No zone readable → lowest. Any ≥ passive → one step down. All ≥5 °C below passive → one step up. Poll at the zones' period (≤1 s); 5 s while every zone is ≥20 °C below its trip and the step is highest.
Changes (proposed): a zone that stops reading while others read counts as hot after 3 misses; step per thermal domain, not all CPUs together. Scheduling budgets are not rescaled for a slowdown unless a measurement asks for it.
Writes: desired-performance registers only through the SCMI agent / a driver (power maps nothing). Voltage raised before clock, lowered after. Refused writes are reported and not repeated.
Tree: `status` (granted widely), `test` (test builds only: `test-zone T CRIT [PASSIVE]`, `test-zone off`) `[changed: F-services-39]`.
Grants: the two devmgr files and the SCMI ctl, not all of devmgr's `/dev` `[changed: F-services-40]`.

### 3.13 audio

- `audio`: a push stream per open, s16le stereo 44100. Writes wait while the stream's queue is full.
- `new`: text control lines `speed N` (4000–192000), `chans N` (1–8), `bits 8|16|24|32`, `float`, `int`, then `data`; all later bytes are audio. Line ≤256.
- `status`, `volume` (proposed master and per stream).
- Queue per stream ≈370 ms, 64 KiB–1 MiB. Writers on **both** `audio` and `new` streams are woken when room appears `[changed: F-services-42]`.
- Scheduling: the mix thread runs at a high fixed priority with a period budget ([kernel §4.2](kernel.md)). There is no deadline class or admission `[changed: F-services-43]`.
- Mixing: f32 stereo at device rate; windowed-sinc resampler (24 zero crossings, Kaiser β 9.5, cutoff 0.96 Nyquist, 256 phases, ≤192 taps); clip; mono device gets average, extra channels silence.
- Device use: lease playback stream on first frames; period, buffer and clock as [drivers §3.10](drivers.md) states them (the clock is a kernel Counter); render 2 periods beyond the device's holding; release after 1 s silence. Count `late` periods.
- No device: drop written data at playback rate so writers progress.
- Device choice: `ctl device N`, follow hot-unplug by releasing and re-leasing (proposed).

### 3.14 board-test

A test runner, run in a session with a person present (decision 24), that executes independent small checks, each a program or function with its own deadline, and prints one verdict; a watchdog armed for the whole run reboots on a hang `[changed: F-services-44]`. Checks (read): every bound driver running; each disk has geometry; 1 MiB write/read on `/data`; USB buses enumerated; SCMI answers; display flips a test pattern; CPU levels requested and clocks move; thermal zones read; tone played; link up and IPv4 lease. GPU, VPU and NPU checks are added with their drivers, after the first release candidate. Each image lists its expected checks; a skipped expected check is a failure. Exit status 0 = pass; `reboot` argument restarts after the verdict.

---

## 4. Behaviour and state machines

### 4.1 TCP conversation
```
free ─clone→ idle ─connect→ connecting ─ok→ connected ─close/FIN→ closing → closed → free (last close of owner)
                                   └fail/hangup→ closed (err set)
idle ─announce→ announced ─SYN→ child(synReceived) → connected (returned by listen)
```
Last close by the owner: graceful close if data unsent, reap after TIME-WAIT. Link down: connections keep retransmitting until TCP gives up. Address removed: conversations using it get `unreachable`.

### 4.2 DHCP
selecting → requesting → checking → bound → renewing → rebinding → selecting; NAK → selecting; address conflict → DECLINE, wait 10 s; link up while bound → INIT-REBOOT.

### 4.3 gate connection
`accepted → handshake (10 s) → authorised? → service → open → closed`. Refusal before the responder's reply reveals nothing. Per-source limit on unauthenticated connections.

Listener (desired-state reconciliation): `wanted → announcing → listening → (net lost) → announcing`, backoff 1 s. Imports likewise.

### 4.4 auth session
`started → [needKey | needConfirm → answered] → exchanging → done | failed`. Closing the session cancels any pending question.

### 4.5 audio
`idle → (frames) leasing → playing → (1 s quiet | device lost | no period for 1 s) → idle`.

### 4.6 power
See §3.12. On restart it starts at highest and re-reads zones at once.

### 4.7 console
`framebuffer ⇄ window`, `handoff` takes the screen; a newer handoff supersedes an unfinished one.

---

## 5. Budgets and how to check them

Limits are in the one budget table, [platform §5](platform.md); they report and block no merge before RC1 stabilisation. This area's rows:

| Row | Check |
|---|---|
| `idle.wakeups` | counted from `/proc` stats on the board; includes the console (the log ring has a wake object) |
| `net.stream_calls`, `net.copies` | host test on an in-memory link counting wakes and copies: no call per chunk with a ring, one copy each way, wakeups proportional to conversations with events |
| `gate.throughput` | two-node QEMU test |
| `audio.late` | `status` after 60 s of play on an idle system |
| `crash.record_time` | test with a victim program; the fault path is not blocked |
| `boot.console`, `time.read_unblocked` | boot test: the console draws during boot; time readers do not wait for the RTC |

Every state machine in §4 and every parser (TCP, DHCP, DNS, 9P, Noise, ndb, plumb) is a library with no I/O, tested hosted against fakes and fuzzed. The original does this for much of them (read: net/lib, plumber/lib, kbdfs/lib, power/lib); keep it.

---

## 6. Hardware and external facts

| Fact | Source in original |
|---|---|
| HID keyboard page usages 0x04–0xE7; keypad and nav behaviour depends on NumLock | services/kbdfs/lib/{Keyboard,Keymap}.swift |
| ACPI CPPC `_CPC`: Sky1 highest/nominal 8192 (A720), lowest 2520, 800–2600 MHz; desired registers 32-bit in SystemMemory page 0x06590000 (SCMI fast channels) | docs/decisions/D130 |
| Sky1 thermal: 13 zones, passive 85 °C, critical 98 °C, `_TZP` 5 s, `_TMP` in 0.1 K via firmware SCMI mailbox | D130, D215 |
| Sky1 HD Audio runs at 48,000 Hz | D219 |
| RTC driver gives and takes `YYYY-MM-DDThh:mm:ssZ` | services/time |
| arm64 external abort: ESR class 0x2F, or 0x20/0x24 with status 0x10–0x17 | services/crashd/lib/CrashFile.swift |

---

## 7. Open questions for the owner

| Q | Question | Recommendation |
|---|---|---|
| Q7 | NTP client? | yes, small SNTP |
| Q8 | Plan 9 `/proc` status columns with kernel support, or a shorter honest line? | shorter line |
| Q10 | Keep the plain unauthenticated 564 listener for v9fs/9front? | yes, off by default |
| Q11 | Capability scopes on net (dial/listen patterns): wanted from day one? | yes: cheap now, hard to add later |

Settled: the node key is kept unencrypted on the ESP (decision 25); `keyd` is its own service (22).
