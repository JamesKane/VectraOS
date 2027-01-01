# LLD M05-1: Session, trust and factotum

Milestone: [M5](../M05-remote-loop.md). Reviewer: Fable, because it is
cryptography and trust.
Status: accepted (round 2).

## 1. Scope

How a host reaches a node and is believed: the cryptography, the handshake, the
records, the trust list and roles, what `gate` holds and what `factotum` holds,
keys, limits. Design: [services §3.3, §3.5](../../design/services.md),
[remote loop §2, §4](../../architecture/remote-loop.md).

Not here: what `push`, `run` and `warmboot` do with what they receive (M05-2,
M05-4); `update` (M05-3); the network stack (M05-5); the 9P messages of
`export` and `import` ([system §6](../../design/system.md)).

### 1.1 Changes to the design pages

Made in the change that accepts this LLD.

| # | Change | Why |
|---|---|---|
| S1 | One connection carries one operation. There is no multiplexing and no cancel message: closing cancels | Removes a protocol layer; a handshake is cheap |
| S2 | No rekey. A connection is closed at 2^32 records in a direction or after 24 h | With S1 a connection is short; a log follow reconnects |
| S3 | M5 builds `factotum` with `noise-ik` alone, and no `ctl` or saved keys. `pass`, `scram-sha-256` and `ed25519` come with their users | Nothing in M5 asks |
| S4 | M5 does not generate a node key. A node without one does not listen, and says so on the console. `vx` writes the key into the image | A key made on the node is unknown to the host, which IK needs before it can speak |
| S5 | `session <command>` and its namespace wait for `rc` (M11), with F-services-05, -09 and -10 | No shell to run |
| S6 | The launcher holds the node files in memory, serves each to who is granted it, and is the only writer of them through `esp` | One owner; a warm boot passes on what is current |
| S7 | Connection lifetime of S2 replaces "rekey or close after 1 h" (services §3.3) | |
| S8 | A per-client service learns its client's words from the grant record: the `ctl` line and the start arguments carry them after PATH. There is no separate `Clients.open` call (system §7.3) | The records and the badge already say who asks |
| S9 | Three `resource` names, `node-key`, `node-trust` and `node-net`, each in at most one manifest (system §7.3) | A node file reaches exactly one service |
| S10 | The trust list is changed remotely (`trust`, `untrust`), as session operations. `/svc/gate/ctl` has `import` and `unimport` alone (§3.5), no `trust` | One way in for trust, with one set of rules |
| S11 | A request is the operation and its arguments; there is no `session` prefix (services §3.3). The auth session has `step` and `accept`, so trust is judged before an answer exists (§3.5) | §3.3 |

## 2. Types and ownership

| Object | Holds | Owner and life |
|---|---|---|
| node key | X25519 private key, 32 bytes | used by `factotum` alone, read once at start. Copies also sit in the launcher, which serves it (§3.4) |
| trust list | at most 32 entries: public key, roles, name | `gate`; written through the launcher |
| handshake | Noise symmetric state, ephemeral private key | `factotum`, one auth session per connection; dies with it |
| transport keys | two 32-byte keys, two nonce counters, handshake hash | `gate`, with the connection; zeroed at close |
| connection | socket, state, operation, deadline | `gate` |
| host key | X25519 private key | a file of the host user, mode 0600, made by `vx key` |
| known nodes | name, address, node public key | the host user's file, written by `vx` when it builds an image |

`gate` never has the node's private key. `factotum` never has a socket. Neither
key is ever logged, put in a panic record or given to a pushed program.

**Copies of the node key.** The launcher holds it for as long as it runs, to
pass it to a restarted `factotum` and to a warm boot. The other copies are
wiped: the boot stage wipes the loader's buffers once it has packed them, the
kernel wipes BootInfo's pack after copying it for userboot (as it does the
entropy), userboot passes the Memory to the launcher and keeps none.
`factotum` wipes a handshake's state and keys once `accept` is answered. The
launcher never hands out the pack, only one file's bytes. A process killed by a
fault wipes nothing: its pages must be zeroed before reuse, which the kernel
does for new Memory and a test shows.

**Libraries, pure and tested on the host**, used by both ends:

| Library | Contents |
|---|---|
| `lib/crypto` | X25519 (RFC 7748), ChaCha20-Poly1305 (RFC 8439), HMAC and HKDF over the existing SHA-256. Written by us, portable C, no secret-dependent branch or index |
| `lib/noise` | the `Noise_IK_25519_ChaChaPoly_SHA256` state machine, both roles |
| `lib/gatewire` | framing, records, operation arguments, the trust list's text |

## 3. Interfaces

### 3.1 On the wire

TCP, port 17019. Every message is a 2-byte big-endian length and that many
bytes. Prologue `vectra gate 1`.

| Message | Direction | Bytes | Contents |
|---|---|---|---|
| 1 | host to node | exactly 96 | `e, es, s, ss`; empty payload |
| 2 | node to host | exactly 48 | `e, ee, se`; empty payload |
| 3 on | both | 17 to 65,535 | one record, sealed |

Message 1 carries **no data**: it can be replayed. A node acts on nothing until
it has opened a record from the host, which proves the host has the keys of
*this* handshake.

A record's plaintext is a type byte and a body:

| Type | Name | From | Body |
|---|---|---|---|
| 1 | request | host, first and once | operation and arguments, each NUL-terminated, at most 4 KiB, at most 32 |
| 2 | reply | node, once | status u32, then text |
| 3 | data | as the operation says | bytes |
| 4 | end | whoever sends data | empty: the data is whole |
| 5 | exit | node | status u32 of a program run |
| 6, 7 | ping, pong | either | empty |

A connection closed before `end` is a truncated transfer. A type out of place,
a second request, or a record that does not open closes the connection with no
reply.

### 3.2 Operations and roles

A key has any of the roles `terminal`, `admin` and `server`; `admin` includes `terminal`. `server` marks a node to import from (§3.5) and allows nothing inbound: a key with no other role is treated as unlisted.

| Operation | Role | Data |
|---|---|---|
| `status`, `log`, `panic-record` | terminal | node to host |
| `push`, `run` | admin | host to node; node to host |
| `warmboot`, `reboot [other N]` | admin | none; the reply is sent before acting |
| `update`, `commit stamp=S`, `rollback` | admin | `update`: host to node |
| `trust KEY ROLES NAME`, `untrust KEY` | admin | none |
| `export`, `import` (item 7 of the milestone) | any listed key, or the export's own list | 9P |

`update-loader` is an operation too: role `admin`, data host to node.

`commit`, `rollback` and `reboot` all go to the launcher, which tells `esp`
who asked: `commit host` or `commit auto`, `rollback`, `other N`.

`commit` names the build stamp the host means to keep: the running kernel's, as
`status` gives it. Another is refused, so a late `commit` cannot keep a system
the host never reached. `gate` sends it to the launcher, which owns the
deadline: for a trial the launcher has `esp` write the record (M05-3 §3.3); for
a warm boot it only ends the deadline, since nothing on the disk changes. So
`commit` is also how a host confirms a warm boot (remote loop §5).

`untrust`, and a `trust` that takes a role away, close that key's connections.
Removing or demoting the last `admin` key is refused.

`update`, `update-loader`, `warmboot`, `commit`, `rollback`, `reboot`, `trust`
and `untrust` are served one at a time over all connections; a second is `busy`.

**While a boot is unconfirmed, and after a warm boot even once confirmed**,
`trust` and `untrust` change memory only, and the reply says so (a warm boot
writes nothing, R1). Node files are shared by both slots, and a system not yet
proved must not rewrite the file its predecessor needs to let anyone in. The
trust list's text changes only as the slot record would.

### 3.3 gate and factotum

`factotum` says `export per-client` and `gate`'s manifest says
`use factotum` and `grant factotum proto=noise-ik role=server`. M5 builds this
in the launcher and `lib/nodeserve` (S8): the words travel in the grant record
and the server reads those of the session's cookie. `factotum` compares
`start`'s protocol and role with them and answers `denied` to a session with no
words that allow it; a program with `use factotum` and no `grant` gets nothing.
The auth session:

| Call | Takes | Gives |
|---|---|---|
| `start` | protocol, role, prologue | a session |
| `step` | message 1 | the host's public key; no bytes to send |
| `accept` | nothing | message 2, the two transport keys, the handshake hash |

Closing the session without `accept` forgets the handshake. `gate` looks the key
up between the two calls, so an unknown host gets no byte back. `factotum` asks
nothing about trust: that is `gate`'s list alone.

For the node as initiator (`import`): `start` with the peer's key and the
prologue, an empty `step` for message 1, `step` with message 2 for the keys,
under a grant `role=client`.

### 3.4 Keys and node files

| File (M05-3 §3.4's two copies) | Body | Served to |
|---|---|---|
| `key` | 32 bytes | `factotum` |
| `trust` | lines `key=<64 hex> role=<roles> name=<name>` | `gate`, read and write |
| `net` | network settings (M05-5) | `net` |

userboot gives the launcher the node files' Memory. The launcher serves each
file, decoded, to the one service whose manifest names its resource (S9):
`resource node-key` (read), `resource node-trust` (read, write), `resource
node-net` (read). A `trust` write is the whole list in one write. It changes the
launcher's copy at once and, on a confirmed cold boot, is then written through
`esp`;
if that fails the change lasts until reset, and the reply says so.

`vx` makes the node key when it builds a node's first image, and puts the host
user's public key in `trust` with `admin`. A test image gets keys made for that
run, under the build directory. No key is committed to the repository.

A name is 1 to 32 of `a-z`, `0-9`, `-` and `.`. A line of `trust` that does not
parse is skipped and reported, and the next rewrite drops it. A key on two lines
is refused: neither counts. A list with no usable line means no one is let in.

### 3.5 Import

`/svc/gate/ctl` takes `import [tcp!]ADDR[!PORT] NAME [aname]` and `unimport
NAME` from a session whose grant has the word `admin`; gate's manifest says
`export per-client` for that. The endpoint's holder still writes grant records
to the same file.

For an import, gate dials through `net` (`grant net ... dial tcp!*!*`), has
`factotum` make the initiator's handshake with the key of the trust entry NAME
of role `server`, sends `export <aname>` (aname is NAME when not given) and
speaks 9P2000 in data records. Only the holder of that key can make message 2.
The trust list is consulted at each dial, and an entry that goes or changes ends
the connection. The peer's replies are untrusted input: `lib/nineclient` checks
each for size, tag, type, count, qid and name, and any fault closes the
connection.

The host's side is `vx serve NODE DIR [ADDRESS:]PORT`, on loopback unless an
address is given: a responder that lets in the named node's key alone and serves
DIR read-only, following no symbolic link.

The states and what is not built are in [services §3.3](../../design/services.md).

## 4. Behaviour

### 4.1 A connection

`accepted → message 1 → looked up → message 2 → request → open → closed`

| Step | Fails as |
|---|---|
| message 1 of the right size within 10 s of accept | close |
| the connection is still unconfirmed until its first record opens (§6) | |
| `factotum` opens it | close |
| the key is in the list | close, and count it |
| the first record opens and is a request, within the same 10 s | close |
| the role allows the operation | reply `denied`, close |
| the operation | reply with its status, then data, `end`, close |

Closing for any reason cancels the operation: a `push` drops its staging, an
`update` is abandoned (M05-3), a `log` stops. An operation that has begun to act
(a record write, a warm boot) completes.

An open connection with nothing sent for 30 s sends `ping`; three unanswered and
it is closed.

`factotum` draws each ephemeral key from the kernel's generator. A draw blocks
until the generator is seeded ([kernel §3.10](../../design/kernel.md)) and
cannot be cancelled, so `factotum` makes one before it reports ready, and `gate`
starts after it.

**Directions.** Noise's first split key seals host-to-node, the second
node-to-host.

Refusals are counted, and logged at most once in 10 s with the count: the log
ring is small and holds what `vx log` is for.

### 4.2 Restarts

`factotum` or `gate` restarted by the launcher reads its files again. Live
connections are lost; nothing else is. The launcher's ping is answered by each
one's dispatcher, and `gate` answers it only if its last calls to `factotum` and
`net` came back within their deadlines, so the heartbeat of platform §4.5 stops
if either hangs. A node with no key or no address is not hung: it answers, and
`status` and the console say what is missing.

## 5. Concurrency

`gate` and `factotum` are each one thread with a dispatcher; no call blocks it.
`gate`'s calls to `factotum`, `net`, the log and `esp` are asynchronous and each
has a deadline. A connection's records are sealed in the order they are queued,
so a nonce is used once; counters are 64-bit and never set.

## 6. Limits

| Thing | Bound |
|---|---|
| unconfirmed connections (no record opened yet) | 8, and 4 from one IPv4 address or IPv6 /64. A source at its 4 loses its own oldest; when all 8 are taken, the oldest of all is dropped |
| confirmed connections | 8; one is kept free for `admin` |
| handshake and request | 10 s |
| request | 4 KiB |
| data buffered per connection | 256 KiB, then `gate` stops reading |
| auth sessions in `factotum` | 16 |
| trust entries | 32 |
| connection age | 24 h; 2^32 records each way |

Every length from the network is checked before it is used; a record is opened
into a fixed buffer. A tag is compared in constant time, and nothing of a record
that does not open is used.

A slot is only taken by a role once a record has opened, so a replayed message 1
takes no `admin` slot. A peer on the local network can still hold unconfirmed
slots and delay a `commit` until a trial falls back; that is accepted.

## 7. Tests

| Invariant | How it is broken on purpose |
|---|---|
| the primitives are right | the RFCs' vectors, X25519's iterated test to 1,000, low-order points (an all-zero shared secret aborts); edge cases by hand (non-canonical coordinates, Poly1305 carries, wrong tags); random inputs compared with a second implementation on the host, the results committed |
| no secret branch | the built X25519 swap and tag compare are read on both arches |
| the handshake is Noise IK | published test vectors of the Noise protocol for this pattern and suite |
| nothing is done before key confirmation | replay a captured message 1 and send junk; assert no operation and no log line beyond the refusal |
| an unknown key learns nothing | a handshake with a key not listed gets no byte |
| a seed exists | the test machines have virtio-rng, so the firmware gives a seed on both arches; without one `factotum` never becomes ready, and a test says why |
| a pushed program cannot take a node file | a pushed manifest naming a `node-*` resource is refused (M05-2) |
| roles | each operation with a `terminal` key, host test on `gate`'s table |
| framing | fuzz `lib/gatewire` and `lib/noise`; truncate and flip every byte of a recorded session |
| limits | open connections past each bound; a slow handshake |
| no lock-out | `untrust` and demotion of the last admin; `trust` on an unconfirmed boot leaves the disk alone |
| no grant, no keys | a second service that says `use factotum` with no grant gets `denied` |
| one reader per node file | a manifest set naming `node-key` twice stops the build |
| real path | boot test: `vx status` and `vx log` against QEMU, both arches; with a wrong host key |

Constant time is by construction and review; nothing here measures it.

## 8. Findings answered

F-services-01 (no grant, no keys), -02 (no key made by looking), -03, -06 (one
front door), -07, -11, -13. F-services-05, -09, -10 move to M11 (S5).

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | B1: nothing carries a client's words to `factotum`, and `export per-client` stops the boot | yes | S8, S9, §3.3, §3.4, tests |
| 1 | B2: M05-3 gave the node files to `gate` and `factotum` through `esp` | yes | M05-3 §3.1 and §3.4 changed: the launcher alone |
| 1 | A1: a replayed message 1 could take the admin slot | no | §6 |
| 1 | A2: refusals could flush the log ring | no | §4.1 |
| 1 | A3: nothing confirmed a warm boot | no | §3.2: `commit` goes to the launcher; M05-3 §3.3 |
| 1 | A4: `update-loader` missing; `untrust` not serialised | no | §3.2 |
| 1 | A5: an unproved system could rewrite the shared trust list | no | §3.2: memory only while unconfirmed |
| 1 | A6: "able to serve" undefined | no | §4.2 |
| 1 | A7: who draws the ephemeral, and the blocking draw | no | §4.1 |
| 1 | A8: unlisted copies of the node key | no | §2 |
| 1 | A9: RFC vectors miss usual faults | no | §7. Wycheproof is not vendored: a differential test instead |
| 1 | A10: trust list details | no | §3.2, §3.4 |
| 1 | A11: undeclared design changes | no | S10, S11, §3.2, §4.1 |
| 1 | A12: userboot does not pass the node files on, and they hold the key | no | §2, §3.4 |
| 2 | B1, B2 closed; nothing blocking | | |
| 2 | `rollback` and `other` had no path; the mode could not be told | no | §3.2; M05-3 §4.2 |
| 2 | a confirmed warm boot could write the trust list | no | §3.2, §3.4 |
| 2 | eviction let one source drop another's handshake | no | §6 |
| 2 | no seed stated for the test machines; pushed manifests and node resources | no | §7 |

### Checks at the end of M5

| Row of §7 | Result (2027-01-01) |
|---|---|
| no secret branch | Read in the built objects (`llvm-objdump -d`, debug user build, `-O2`), arm64 and amd64. X25519's swap is inlined into `ladder` as masked exclusive-ors. The only conditional branches of `x25519.c.o` count the ladder's bits and `invert`'s, whose two skipped exponent positions are constants; there is no conditional select or move. `crypto_equal`, which compares the tag, branches on the length and loop counters alone (vectorised on both), and folds the differences with no early way out |
| framing | `tools/fuzz-gatewire.sh`, libFuzzer with ASan and UBSan, on the host: 2027-01-01, 600 s each: 13.8 million inputs to gatewire, 1.9 million to noise, nothing found |
| a seed exists | `vx boot`, "launcher: no seed": no virtio-rng, and on amd64 no RDRAND; `factotum` exits with "no randomness" each time it is started, so it never answers and its users are held. The kernel's draw answers `VX_WOULD_BLOCK` unseeded rather than blocking as §4.1 says |

