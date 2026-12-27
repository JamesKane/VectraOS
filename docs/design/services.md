# Services: design

Scope: network, name service, node-to-node access (9P gate, cpu, swarm), factotum, time, crash records, console and input, plumber, /proc, power, audio, board test.
Not here: file system services, block services, radharc, launcher, devmgr, drivers (other documents). Where a service leans on one of those, the dependency is stated as an assumption (A-n).

Marks: `[changed: F-services-NN]` = differs from the Swift original; the finding says why. "(read)" = behaviour read in the original's code. "(doc)" = taken from a man page or decision only. "(proposed)" = new here, not in the original.

---

## 1. Purpose and scope

A service is a user program that serves a file tree (and, where bulk or typed calls demand it, typed channels) and holds only the authority its manifest grants. Plan 9 is the model for the trees (`/net`, factotum, plumber, ndb, `cons`/`mouse`, `/proc`), not for their permission system.

| Service | Tree (usual mount) | Holds | Purpose |
|---|---|---|---|
| net | `/net` | one NIC data path | IPv4/IPv6, TCP, UDP, DHCP, neighbour discovery |
| ndb (cs, dns) | `/net/cs`, `/net/dns` | net, database files | dial-string translation, DNS |
| gate | `/svc/gate` | net, factotum, namespace to export | node-to-node: listen, authenticate, export, import, remote sessions, unlock answering |
| swarm | `/svc/swarm` | the membership file | membership, roles |
| factotum | `/mnt/factotum` (per client) | keys | authentication without giving keys to clients |
| time | `/svc/time` | right to set the clock | wall clock |
| crash | `/svc/crash` | exception channel, `/data/crash` | crash records |
| console | `/svc/console` | log ring, boot framebuffer | log on screen |
| kbdfs | `cons`, `kbd` | console write | keys to characters |
| mouse | `mouse` | – | pointer state |
| plumber | `/mnt/plumb` | launcher start | message routing |
| proc | `/proc` | launcher's handles | process view and control |
| power | `/svc/power` | cpufreq writes, thermal readings, power-off | thermal and performance policy |
| audio | `/svc/audio` | audio playback lease | mixer |
| board-test | – | read and control of most of the above | hardware acceptance run |

`cpu`, `9gate`, the swarm's ports and the unlock answerer are one listener service here, called **gate** `[changed: F-services-06]`.

### Assumptions on other areas

| A | Assumption |
|---|---|
| A1 | The launcher starts services from manifests, restarts them, hands each the handles it was granted, and lets a mount reconnect to a restarted instance (D100). |
| A2 | A manifest grant can carry scope words that the launcher passes to the served service at the time it opens a client's tree (factotum uses this; so should net, proc, plumber). |
| A3 | devmgr publishes device directories (`ether0/{clone,addr,stats,…}`, `audio/0`, `thermal`, `cpus`, `rtc0/rtc`, `framebuffer`) and gives each input driver its own channel to kbdfs/mouse. |
| A4 | The file system offers atomic replace (write new file, sync, rename over). Required by §2.6. |
| A5 | The kernel delivers a fault to a user-space holder and can keep the faulting thread stopped until released (§3.11). If not, crash records are launcher-written and nothing is held. |

---

## 2. Common concepts and invariants

These apply to every service. The original had each service solve them separately, or not at all.

### 2.1 One server library
- A service declares files: **text** (whole-value read, line write), **stream** (read waits for data, write waits for room), **ctl** (one command per write), **directory** (static or refreshed on walk), **typed** (hands out a channel of a protocol).
- A stream is either shared or **per channel** (each open has its own reader state).
- A held call (read with no data, write with no room) is woken by `ready(file)`. `ready` wakes every held call on that file and only that file. A service that makes several files over one source must signal each; the library should make the waiter set belong to the **source object**, not the file name, so this cannot be forgotten `[changed: F-services-42]`.
- **Cancel** is part of the node protocol: a held call can be withdrawn by its caller, and closing the channel withdraws all of them. The gate maps a 9P `Tflush` to it `[changed: F-services-14]`.
- Vestra: a suspending server handler on a fiber replaces both "return nil and be woken" and the original's thread per blocking request. A held call is then a parked fiber; cancel is a `throws(Cancelled)` from the suspension point (SPEC §12.6, §12.7).

### 2.2 Authority is what you were handed
- No service authorises by comparing a path string, a program name, or a conversation number `[changed: F-services-15, F-services-24]`.
- Scope is **deny by default**: a client with no scope words gets nothing beyond the harmless read-only files `[changed: F-services-01]`.
- Each mutating interface has its own grantable tree: e.g. `power/status` and `power/test` are different grants; `console/write`, `console/handoff`, `kbdfs/kbin`, `mouse/mousein`, `time/ctl` likewise `[changed: F-services-35, F-services-39]`.
- A client object (conversation, stream, lease, auth session, port reader) belongs to the channel that made it and dies with that channel. It is named in other clients' views for listing only, never openable by them.
- Vestra: these are capability values; a `capability struct` with a private field cannot be minted outside its service (SPEC §8.1). Conversations and leases are `linear` handles so a path that forgets to close does not compile (SPEC §5.5).

### 2.3 Bounds
Every queue, table and pool has a stated bound and a stated behaviour at the bound. No thread or fiber is created by a remote peer without a global and a per-peer limit `[changed: F-services-08]`.

### 2.4 Time limits on peers
Any wait on something outside this machine has a deadline: handshake (10 s), idle gate connection (keepalive or ping every 30 s, dead after 3 misses), DNS query, TCP (keepalive available and on for gate connections) `[changed: F-services-13]`. (Values proposed.)

### 2.5 Restart and device loss
- Every service declares what state survives its restart: **kept** (on the volume), **rebuilt** (re-derived from others on start), or **lost** (documented).
- A service that registered something with another service (a listener in net, a tree in gate, a key in factotum) re-registers when that service restarts. Registration is by *desired state*, reconciled in a loop, never by a one-shot "asked" flag `[changed: F-services-11, F-services-12]`.
- A lost device is an ordinary state of the service (link down, no sound card), not a process exit `[changed: F-services-45]`.

| Service | Kept | Rebuilt | Lost on restart |
|---|---|---|---|
| net | static configuration | DHCP, RA, neighbours | all connections |
| ndb | database files | DNS cache | – |
| gate | listeners, trust, imports (desired state file) | sessions re-dialled | live sessions |
| swarm | membership file | roles applied | – |
| factotum | node key, keys marked `keep` | – | typed passwords, "once" consents |
| plumber | user rules file | ports | held and unread messages |
| kbdfs, mouse | keymap choice | – | typed-ahead input |
| crash | records | – | held processes |
| audio | volume (proposed) | device lease | streams |
| power | – | step (starts highest) | test zones |

(The "kept" rows for gate, factotum, plumber are proposed; the original keeps none of them.)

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

Grant scope words (proposed): `dial [proto!host!port-pattern]`, `listen [port-pattern]`, `inspect`, `admin` (ipifc, iproute). Default none `[changed: F-services-24]`.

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
- One copy each way: device buffer → connection receive ring → client ring. Vestra: `Span`/`MutSpan` views over the ring; packet buffers are `linear` and returned to the device by consuming them.
- Table sizes are one constant per protocol, and the number advertised equals the number that works: e.g. 64 TCP and 32 UDP conversations, TIME-WAIT kept outside the connection table `[changed: F-services-21]`. Buffers allocated per live connection (proposed 256 KiB each way, grown on demand).

`ipifc/N/status` reports only real values `[changed: F-services-29]`.

### 3.2 ndb: cs and dns

`/net/cs`: write a dial string, read back lines `clonefile address!port`, in preference order. `refresh` rereads the database. `/net/dns`: write `name type`, read answer lines. Both are per-open request/reply.

- Database: ndb(6) tuples. Files, in search order: the image's read-only base, then `/data/lib/ndb/local`, then `/data/lib/ndb/swarm`. The user can change names without rebuilding the image `[changed: F-services-30]`.
- cs yields clone paths relative to the caller's `/net`, not a hard-coded `/net` (proposed; original hard-codes it, a documented BUG).
- Resolver: random id **and** random source port; accept only replies from the server asked; cache only records within the bailiwick of the question (the queried name and its CNAME chain); cache bound 512, negative caching per RFC 2308; TCP on truncation; EDNS0 advertised size 1232 (proposed) `[changed: F-services-26]`.

### 3.3 gate: one authenticated front door

One program, one port (proposed: 17019), one Noise handshake, one trust check, then a service selector `[changed: F-services-06]`.

```
transport   Noise_IK_25519_ChaChaPoly_SHA256; frames: 2-byte BE length + ciphertext
prologue    "vectra gate 1"
first record from initiator:  service name + arguments
services    export <tree>   9P2000 (+ vectra extensions) serving a granted tree
            session <command>   run a command on this node with the caller's offered tree at /mnt/term
plain port 564 (optional, off by default): unauthenticated 9P2000 for v9fs/9front, per listener allow list
```

- Keys: the node's static key lives in factotum; gate receives transport keys only, never the private key (read; keep).
- Rekey or close after 2^32 messages or 1 h (proposed; original never rekeys).
- Unlock answering (§3.6) is deliberately **unauthenticated** and so is a separate listener with its own rate limit.

**Trust.** One list: the swarm membership file (roles included) plus locally added keys, kept in `/data/lib/gate/trust`. Each service requires a role: `session` needs `terminal`; `export` needs any member or a per-export key list `[changed: F-services-06]`.

**ctl** (`/svc/gate/ctl`, admin scope only): `trust KEY [role…]`, `untrust KEY`, `export NAME PATHHANDLE`, `listen`, `unlisten ADDR`, `import ADDR NAME [aname]`, `unimport NAME`. All reversible and retryable; a failed import's name is free for a new attempt `[changed: F-services-11]`.

**Export.**
- What is exported is a **directory handle** granted to gate, not a path resolved in gate's namespace. Fids hold open node handles and walk relative to them; renames by others do not retarget a fid `[changed: F-services-15]`.
- A tree that must not expose some files (the file system's `ctl`) is served as a separate subtree without them; gate has no name blacklist `[changed: F-services-15]`.
- Access mode per export: `ro` or `rw` (proposed; original: every admitted caller gets read-write).
- `Tversion` may arrive at any time and resets all fids (9P requirement); duplicate tags are a protocol error (proposed; unchecked in original).
- `Tflush` cancels the outstanding request (§2.1) and answers at once `[changed: F-services-14]`.
- Requests run on fibers, bounded per connection (e.g. 64 in flight); excess waits in the socket.
- 9P2000 errors are strings on the wire; keep one table code↔string at the edge only.

**Import.**
- A mounted remote tree has states `dialing → ready → lost → dialing…`; on loss held calls fail with `disconnected`, and new walks succeed after redial `[changed: F-services-13]`.
- Between VectraOS nodes, extensions carry what 9P lacks: rename across directories, truncate, sync, attributes, watch (D151). Without an extension the operation returns `unsupported`.
- Directory reads keep the server's cursor; no rescan from zero.

**Remote session** (cpu).
- The client offers a tree it *chooses*: by default console (`/dev/cons`, `consctl`, notes) and its current working directory; `-n` adds named directories. It never exports `/` by default `[changed: F-services-05]`.
- The server builds the session namespace from a **session manifest**, narrower than gate's own authority; no factotum or gate ctl unless the caller's role is `admin` `[changed: F-services-05]`.
- Exit status returns to the client on every transport `[changed: F-services-09]`.
- Interrupt from the client reaches the session's program on every transport `[changed: F-services-10]`.
- At most N concurrent sessions (proposed 8).
- The clear-text serial link exists only as a development image option with its own build flag, not as a second product transport `[changed: F-services-07]`.
- On-link restriction, if kept, is asked of net as a typed query ("is this address on-link?"), not parsed out of `/net/iproute` text.

### 3.4 swarm

Membership file, ndb form:

```
swarm=NAME  serial=42  signer=<ed25519 public key>
sys=board  key=<64 lower-hex>  roles=cpu,file  ip=192.168.0.24  export=…
sys=dev    key=<64 lower-hex>  roles=terminal
sig=<ed25519 signature over everything above>
```

- A node accepts a new file only if signed by the swarm's signer and `serial` is greater than its own `[changed: F-services-16]` (owner decision Q2).
- Distribution is over gate (`push` service), applied atomically (§2.6), then: cs told to refresh, `nodes/` rebuilt, roles **reconciled** (started and stopped) `[changed: F-services-12]`.
- `file` role: swarm tells gate the desired export; it re-asserts whenever gate restarts.
- Tree: `status`, `nodes/<sys>`, `ctl` (`apply <file>`, admin).

### 3.5 factotum

Protocols: `pass`, `scram-sha-256` (RFC 5802/7677), `ed25519` (RFC 8032, server signs), `noise-ik`, `mcr` (McCallum-Relyea unlock).

Per-client tree: `auth` (typed: `start(pattern, role)`, `publicKey(pattern)`), and with `admin` also `ctl`.

| Operation | Rule |
|---|---|
| scope | grant lines are key patterns; a request must lie **within** one. **No grant lines = no keys** `[changed: F-services-01]` |
| create key | only `ctl key …` / `ctl generate …` or a grant line marked `generate`. Looking up a public key never creates one; the node's own noise-ik and unlock keys are generated once at first boot `[changed: F-services-02]` |
| match | exactly one key must match; two matching keys is an error naming both (proposed; original takes the first) |
| `pass` | returns the secret to the client, so it needs a grant line that says `pass`, and consent `always` by default |
| consent | `never` \| `once` (per app and key, until restart) \| `always`. A question dies with its session (original leaves it on screen) |
| scram | store salted StoredKey/ServerKey, not the password, where the user supplied it for server use `[changed: F-services-03]` |

Auth session: `start` carries the parameters; `step(peerBytes) -> (bytes, done)`. Parameters are not passed as a first "peer message" `[changed: F-services-03]`.

Lock screen: factotum is the password checker; it keeps trying to open the window system's `lock` file for as long as it runs (backoff to 5 s), never gives up `[changed: F-services-04]`.

Storage: node keys and `keep` keys in `/data/lib/factotum/`, atomic replace, encrypted by the volume (owner decision Q3). Nothing secret in the boot image in product images.

Vestra: the secret-holding types are not `Copy` and zero themselves in `deinit`; session handles are `linear`.

### 3.6 Unlock answerer

A node holding the answering key replies to a McCallum-Relyea request. Anyone on the LAN can get an answer; by design that means "being on this network unlocks the disk" (Tang's model). Add: request deadline 5 s, at most 4 concurrent, rate limit, allow list of requesting keys optional, key rotation command. A node must be able to reach the point of asking **before** its own volume is open: its asker identity, if any, cannot live only on that volume `[changed: F-services-18]`.

### 3.7 time

- `status`: source, UTC text, ns since epoch. `ctl` (admin): `set YYYY-MM-DDThh:mm:ssZ`.
- Sources in order: firmware clock (at boot, by kernel), RTC driver (wait up to 20 s), NTP (proposed, Q7), manual.
- Set with sub-second precision; write back to the RTC where a driver can. Tell interested services of a step (timers/budgets use monotonic time only).
- Text format as ISO 8601 with `Z`; years ≥ 1970.
- The status read must not wait behind a driver read (original holds one lock for both).

### 3.8 console

- Reads the kernel log ring (read-only, overwrite reader). Assumption for the kernel document: records carry sequence, time, CPU, severity, program id and whole lines (at least 120 bytes) and a wake object `[changed: F-services-34]`. The original has 64-byte slots, 40 bytes of text, no severity, polled every 100 ms.
- Draws on the boot framebuffer until a compositor takes the screen via `handoff(channel)`; draws in a compositor window after; returns to the framebuffer if the window dies.
- Tree: `status`, `screen` (text), `write`, `kprint` (stream of the last 64 KiB then follow, per reader), `handoff` (compositor grant only) `[changed: F-services-35]`.
- Sends the compositor nothing until the framebuffer is released (handoff reply means "I will not draw again").
- A console restarted while a compositor owns the screen must not draw on the framebuffer (needs an ownership token from devmgr/compositor; original draws over the desktop, doc).

### 3.9 kbdfs and mouse

kbdfs tree: `kbd`, `cons`, `consctl`, `kbmap`, `layout`, `layouts`, `kbin`, `kbdin`.
- `kbin` records: `(HID usage u8, down u8)`; a writer's held keys are released when its channel closes.
- `kbd` messages NUL-terminated: `k`/`K` + keys held, `c` + rune. While any `kbd` reader is open, runes go there, not to `cons`.
- `cons` cooked: ^H erase, ^W word, ^U line, newline ends, ^D end of input, line ≤256; raw while a `consctl` that wrote `rawon` is open.
- Layers: none, shift, altgr, ctl, shiftaltgr, mod4, altgrmod4. Layouts us, uk, de. Modifiers are per seat (shared across keyboards), held keys per writer.
- Delete interrupts the console's foreground process group, through a real group-note mechanism; if the kernel has none, the feature is not declared `[changed: F-services-32]`.
- Echo and `cons` writes go to the console through a bounded queue drained by its own fiber; keyboard processing never waits for the screen `[changed: F-services-33]`.

mouse tree: `mouse`, `mousein`, `mousectl`.
- `mousein` records, one per line: `m dx dy b [msec]`, `A x y b [msec]` (pixels), `a x y b [msec]` (0…2^31 across screen). Buttons 1,2,4 = left, middle, right; 8,16,32,64 wheel, momentary.
- `mouse` reads: 49 bytes `m x y b msec ` (four 11-wide fields). Each reader gets current state when changed plus every button change, queue 16.
- `mousectl`: `buttonmap`, `swap`, `scrollswap`, `accelerated [n]`, `linear`, `reset`, `screen W H` (window system only).
- Whether kbdfs and mouse survive the compositor's needs at all is Q6 (one input service would remove two processes).

### 3.10 plumber

Tree: `send`, `rules`, one file per port, `status`.
Message (plumb(6)): lines `src dst wdir type attr ndata`, then `ndata` bytes.
Rules (plumb(6)): rulesets of `object verb arg` lines; `plumb to PORT`, `plumb app`, `plumb client`, `plumb start`; variables.

| Rule | |
|---|---|
| route | first ruleset whose patterns match wins |
| delivery | every open reader of the port gets a copy; reader queue ≤32, oldest dropped and counted `[changed: F-services-36]` |
| no reader | `client`: start, hold ≤32; `app`: ask launcher, hold; `start`: start and drop; else error |
| rules | user rules file on the volume, **searched before** the built-ins, replaceable (truncate) `[changed: F-services-36]` |
| grants | `send`; `read PORT`; `rules` (admin). Default: `send` only `[changed: F-services-36]` |
| starting | only through the launcher, with the target's own manifest; the plumber loads no programs itself (proposed: drop `client`/`start` loading from the boot image) `[changed: F-services-36]` |

### 3.11 proc and crash records

`/proc` is served by whatever holds the process handles (the launcher). One owner, one library `[changed: F-services-37]`.

```
/proc/N/{status,args,ctl,note,notepg,jobs,regs}   /proc/cpu   /proc/memory
```
- `status`: Plan 9 columns. Fields the kernel does not provide are not faked: either the kernel provides system time, start time and priority, or the line is shortened (Q8).
- `ctl`: `kill`, `stop`, `start` (`stop`/`start` only if the kernel can).
- `note`: only the notes the kernel can deliver; others are refused.
- N is never reused within a boot (use a 64-bit sequence).
- Grant scope: `own` (the caller's job and below, default), `all`. Processes holding hardware are not killable by anyone but the launcher `[changed: F-services-37]`.
- `/proc/cpu`: `busy N` percent, sampled 1 Hz only while open; read waits for a change.

Crash records (one writer: the crash service, or the launcher — one of them, Q5) `[changed: F-services-38]`:

```
/data/crash/N
crash=user pid=… tid=… program=… time=… exception=… address=… pc=…
[registers]  [backtrace] "i 0xaddr object+0xoff"  [objects] "base size perms offset name"
attributes: Crash:Kind Program Pid Time Fault Address Count (Message for kernel)
```
| Policy | Value (read) |
|---|---|
| merge | same program, exception, object-relative pc within 10 s → count++ (also across restarts of the recorder `[changed: F-services-38]`) |
| keep | 32 records, 4 MiB, oldest evicted |
| hold (if built) | ≤4 processes, ≤30 s, `release PID`; else kill at once |
| notice | one per new record (if built) |

Kernel panics: the next boot publishes the reserved-region record (header magic, version, state, length, CRC-32C, sections message/registers/backtrace/log) as a record of kind `kernel`. Exactly one on-media format, defined by the kernel document; crash(6)/crashlog(6) describe the file and the RAM record respectively.

### 3.12 power

Inputs (from devmgr): `cpus` (CPPC: per-CPU lowest/nominal/highest performance and frequencies, desired register; or devicetree operating points with clock and supply), `thermal` (per zone temperature, passive, critical, polling; tenths of kelvin).

Policy (read; keep): 8 steps, start highest. Any zone ≥ critical → orderly power-off (fs commit, devmgr quiesce), retried if still up after 10 s. No zones → highest. No zone readable → lowest. Any ≥ passive → one step down. All ≥5 °C below passive → one step up. Poll at the zones' period (≤1 s); 5 s while every zone is ≥20 °C below its trip and the step is highest.
Changes (proposed): a zone that stops reading while others read counts as hot after 3 misses; step per thermal domain, not all CPUs together; tell the kernel the slowdown so budgets scale (Q9).
Writes: desired-performance registers only through the SCMI agent / a driver (power maps nothing). Voltage raised before clock, lowered after. Refused writes are reported and not repeated.
Tree: `status` (granted widely), `test` (test builds only: `test-zone T CRIT [PASSIVE]`, `test-zone off`) `[changed: F-services-39]`.
Grants: the two devmgr files and the SCMI ctl, not all of devmgr's `/dev` `[changed: F-services-40]`.

### 3.13 audio

- `audio`: a push stream per open, s16le stereo 44100. Writes wait while the stream's queue is full.
- `new`: text control lines `speed N` (4000–192000), `chans N` (1–8), `bits 8|16|24|32`, `float`, `int`, then `data`; all later bytes are audio. Line ≤256.
- `status`, `volume` (proposed master and per stream).
- Queue per stream ≈370 ms, 64 KiB–1 MiB. Writers on **both** `audio` and `new` streams are woken when room appears `[changed: F-services-42]`.
- Mixing: f32 stereo at device rate; windowed-sinc resampler (24 zero crossings, Kaiser β 9.5, cutoff 0.96 Nyquist, 256 phases, ≤192 taps); clip; mono device gets average, extra channels silence.
- Device use: lease playback stream on first frames, period 256 frames, render 2 periods beyond the device's holding, release after 1 s silence. Count `late` periods.
- No device: drop written data at playback rate so writers progress.
- The mix thread runs under an admitted deadline reservation of one period; if the kernel has none, say so, don't claim it `[changed: F-services-43]`.
- Device choice: `ctl device N`, follow hot-unplug by releasing and re-leasing (proposed).

### 3.14 board-test

A test runner that executes independent small checks, each a program or function with its own deadline, and prints one verdict; a watchdog armed for the whole run reboots on a hang `[changed: F-services-44]`. Checks (read): every bound driver running; each disk has geometry; 1 MiB write/read on `/data`; USB buses enumerated; SCMI answers; GPU/VPU/NPU firmware booted; display flips a test pattern; CPU levels requested and clocks move; thermal zones read; GPU power cycle; tone played; link up and IPv4 lease. Each image lists its expected checks; a skipped expected check is a failure. Exit status 0 = pass; `reboot` argument restarts after the verdict.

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
`started → [needKey | needConfirm → answered] → exchanging → done | failed`. Closing the channel cancels any pending question.

### 4.5 audio
`idle → (frames) leasing → playing → (1 s quiet | device lost | no period for 1 s) → idle`.

### 4.6 power
See §3.12. On restart it starts at highest and re-reads zones at once.

### 4.7 console
`framebuffer ⇄ window`, `handoff` takes the screen; a newer handoff supersedes an unfinished one.

---

## 5. Budgets and how to check them

| Budget | Value | Check |
|---|---|---|
| idle wakeups, 60 s, excluding network traffic | 0 (D215); original measured 5,582 with thermal poll and NIC interrupts | counted from `/proc` stats on the board; no automated check exists |
| console | no periodic wake: log ring has a wake object | wakeup count with console running |
| net | a flowing stream: no call per chunk with a ring; one copy each way; wakeups proportional to conversations with events | host test on an in-memory link counting wakes and copies |
| gate node-to-node throughput | original ≈138 MB/s (D151, doc); target line rate (proposed) | two-node QEMU test |
| audio | `late` = 0 while idle system plays 60 s | `status` |
| crash | record written within 1 s of fault without blocking the fault path | test with a victim program |
| time to usable | console draws during boot; time waits for RTC without blocking readers | boot test |

Every state machine in §4 and every parser (TCP, DHCP, DNS, 9P, Noise, ndb, plumb, mcr) is a library with no I/O, tested hosted against fakes and fuzzed. The original does this for much of them (read: net/lib, plumber/lib, kbdfs/lib, power/lib); keep it.

---

## 6. Hardware and external facts

| Fact | Source in original |
|---|---|
| HID keyboard page usages 0x04–0xE7; keypad and nav behaviour depends on NumLock | services/kbdfs/lib/{Keyboard,Keymap}.swift |
| ACPI CPPC `_CPC`: Sky1 highest/nominal 8192 (A720), lowest 2520, 800–2600 MHz; desired registers 32-bit in SystemMemory page 0x06590000 (SCMI fast channels) | docs/decisions/D130 |
| Sky1 thermal: 13 zones, passive 85 °C, critical 98 °C, `_TZP` 5 s, `_TMP` in 0.1 K via firmware SCMI mailbox | D130, D215 |
| Orange Pi RV2: 1 GHz operating point unavailable (PLL2 D3 off) | man/8/power |
| Sky1 HD Audio runs at 48,000 Hz | D219 |
| RTC driver gives and takes `YYYY-MM-DDThh:mm:ssZ` | services/time |
| arm64 external abort: ESR class 0x2F, or 0x20/0x24 with status 0x10–0x17 | services/crashd/lib/CrashFile.swift |

---

## 7. Open questions for the owner

| Q | Question | Recommendation |
|---|---|---|
| Q1 | Merge cpu, 9gate, swarm listeners and unlock into one gate? | yes (unlock keeps its own unauthenticated port) |
| Q2 | Swarm membership: any member may push, or a signing key? | signing key with serial |
| Q3 | Secrets at rest before volume encryption exists: accept plaintext node key? | accept for dev images only |
| Q4 | Is "on the LAN" sufficient to unlock a stolen disk's volume (Tang model)? | make it opt-in per volume |
| Q5 | Crash records: a separate crash service that holds the process (needs A5), or launcher-written records only? | launcher writes; drop hold until a debugger exists, then add |
| Q6 | Keep kbdfs and mouse as two services speaking Plan 9 text, or one typed input service with text views? | one input service, same files |
| Q7 | NTP client? | yes, small SNTP |
| Q8 | Plan 9 `/proc` status columns with kernel support, or a shorter honest line? | shorter line |
| Q9 | Should the kernel be told CPU slowdown so admitted budgets scale? | yes, with the kernel document |
| Q10 | Keep the plain unauthenticated 564 listener for v9fs/9front? | yes, off by default |
| Q11 | Capability scopes on net (dial/listen patterns): wanted from day one? | yes: cheap now, hard to add later |
