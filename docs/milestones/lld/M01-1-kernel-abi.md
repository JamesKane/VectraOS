# LLD M01-1: Kernel ABI

Milestone: [M1](../M01-boot-kernel.md). Reviewer: Fable, because this is the isolation boundary and everything builds on it.
Status: accepted.

## 1. Scope

Every operation of RC1, M2's and M4's included: how a call is made, what each
takes and returns, the rights it needs, the order of checks, the statuses, and
every layout that crosses the boundary. What the objects do is
[kernel](../../design/kernel.md) §2 to §4; how objects, memory and scheduling are
built is M01-2, M01-3, M01-4. M1 implements the operations marked 1; the rest
answer `UNSUPPORTED` until their milestone.

Numbers may change at any build until the RC1 freeze (decision 30).

## 2. Types and ownership

| Thing | Shape |
|---|---|
| handle | `uint64_t`: slot in bits 0-23, slot generation in bits 24-63. Generations start at 1, so 0 is never a handle and means "none". A slot whose generation reaches the maximum is retired |
| thread id | `uint64_t`, never reused, 0 is none. Names a thread where no handle is wanted (lock owner, fault words). Not authority |
| domain id | `uint64_t`, never reused |
| deadline | absolute nanoseconds on the counter clock (counter value × 10⁹ / counter Hz, computed without overflow). 0: no deadline. 1: poll |
| leeway | nanoseconds after the deadline by which the wake may be late |
| address, length | bytes; length and address of a mapping operation are multiples of 4096 |

All structures are little-endian, of fixed-width fields, without implicit
padding (every gap is a named `reserved` field), with `static_assert` on size
and offsets. A `reserved` field must be zero on the way in (`INVALID`) and is
zero on the way out.

### 2.1 The one description

`kernel/abi/include/abi/abi.def` is a file of preprocessor tables: statuses, object kinds,
rights, and one row per operation:

    VX_OP(number, name, milestone, ARG(a0), ARG(a1), ARG(a2))
    ARG: NONE | HANDLE(kinds with rights each) | OPTIONAL(kinds with rights each)

A row declares which of the first three arguments are handles, whether 0 is
allowed, which kinds each may be and which rights each kind needs. No operation
takes a handle after a2; handles inside structures, and rights that depend on
another argument (`map`'s access, `stream_attach`'s direction, `copy`'s
target), are checked by the operation, as §3.3 says, and named in its row
below. The kernel includes the file to build its dispatch and check tables,
user space to number its stubs, and the manual generator (later) to print.
There is no separate code generator. Operation numbers are dense from 1.
`kernel/abi/include/abi/abi.h` includes it and holds the structures below;
kernel and programs include that header and nothing else from the kernel. The
ABI stamp is `lib/ifhash`'s interface hash of that header with everything it
includes, so a change to a number, a right or a layout changes it.

### 2.2 Rights

Common bits: `GRANT` 0, `DESTROY` 1, `INSPECT` 2, `DEBUG` 3, `MANAGE` 4. Kind
bits from 8. A right that gates nothing on a kind does not exist on it.

| Kind (number) | Rights of a new handle, with what each gates |
|---|---|
| domain 1 | GRANT; INSPECT (`info`, `domain_info`, `domain_watch`); MANAGE (`fault_bind`, `copy` into it, `ports_grant`); `KILL` 8; `MAP` 9 (`map`, `unmap`, `protect`); `SPAWN` 10 (`thread_create`) |
| thread 2 | GRANT; INSPECT; DEBUG (`debug_stop`); MANAGE (`sched_bind`, `thread_cancel`); `START` 8 |
| sched 3 | GRANT; INSPECT; MANAGE (`sched_configure`); `BIND` 8 |
| memory 4 | GRANT; INSPECT; `MAP_READ` 8, `MAP_WRITE` 9; `MAP_EXEC` 10 if executable; `RESIZE` 11 if resizable; MANAGE (the pager operations) if paged |
| endpoint 5 | GRANT; INSPECT; `CALL` 8; `REPLY` 9 |
| badge 6 | GRANT; INSPECT; DESTROY (revoke it); `CALL` 8 |
| reply 7 | none; not copyable |
| pending 8 | INSPECT; not copyable |
| counter 9 | GRANT; INSPECT; `SIGNAL` 8; `WAIT` 9 |
| signal 10 | GRANT; INSPECT; MANAGE (`doorbell_create`); `RAISE` 8; `WAIT` 9 |
| waitset 11 | INSPECT; MANAGE (`waitset_watch`); `WAIT` 8 |
| doorbell 12 | GRANT; INSPECT; `RING` 8 |
| stop 13 | none; possession is the authority |
| lease 14 | GRANT; INSPECT; MANAGE; DESTROY (`lease_end`) |
| window 15 | GRANT; INSPECT; DESTROY; MANAGE (divide, `quiesce_register`); `MAP_READ` 8; `MAP_WRITE` 9 |
| line 16 | GRANT; INSPECT; DESTROY; MANAGE |
| stream 17 | GRANT; INSPECT; DESTROY; MANAGE |
| trap 18 | GRANT; INSPECT; `INVOKE` 8 |

Rights only shrink. `copy` and message transfer need `GRANT` on the source and
give at most the source's rights; asking `copy` or `attenuate` for a right the
source lacks is `INVALID`. A Counter whose last handle with SIGNAL goes,
attenuation included, is `gone`, as an Endpoint ends with its last REPLY.

## 3. Interfaces

### 3.1 Entry

| | arm64 | amd64 |
|---|---|---|
| instruction | `svc #0` | `syscall` |
| number | x8 | rax |
| arguments a0-a5 | x0-x5 | rdi rsi rdx r10 r8 r9 |
| status | x0 | rax |
| results r1-r4 | x1-x4 | rdi rsi rdx r8 |

Result registers an operation does not use are zero on return. Every other
register, FP and vector state included, is preserved; amd64 `rcx` and `r11` are
destroyed, as `syscall` destroys them. `svc` with a nonzero immediate is a
fault, not a call. A stub is one inline-assembly function per operation shape.

### 3.2 Statuses and user pointers

`OK` 0, `BAD_HANDLE` 1, `REVOKED` 2, `NO_RIGHTS` 3, `INVALID` 4,
`UNSUPPORTED` 5, `WOULD_BLOCK` 6, `TIMED_OUT` 7, `CANCELED` 8, `BUSY` 9,
`LIMIT` 10, `NO_MEMORY` 11, `BUDGET` 12.

A handle value that is not its slot's current one (never issued, or closed) is
`BAD_HANDLE`. `REVOKED` is a current entry whose object has ended.

A buffer must be wholly mapped with the access needed, in anonymous, resizable
or paged memory: contiguous and uncached memory and windows are `INVALID`.
Structures need 8-byte alignment, byte buffers none. Out structures are written
whole, unused fields zero, except a message, of which the header and `words`
words are written and nothing else. When an out buffer cannot be written after
the operation has begun to wait: `recv` leaves the call queued,
`waitset_wait` loses nothing (events are level-triggered), `call_result` keeps
the reply, `call` loses the reply and closes its handles; all return `INVALID`.

### 3.3 Check order

1. Number in range, else `INVALID`; implemented, else `UNSUPPORTED`.
2. Each handle argument in order: current (`BAD_HANDLE`), its object live
   (`REVOKED`), of an allowed kind (`BAD_HANDLE`). `close` stops after
   "current": an ended object's handle must be closable.
3. Each handle's rights (`NO_RIGHTS`).
4. Arguments, in order (`INVALID`, `LIMIT`): a scalar is validated before any
   right that depends on it (`NO_RIGHTS`); an input structure is copied, then
   its fields in order, its handles checked as in steps 2 and 3.
5. State (`BUSY`), then resources (`BUDGET`, `NO_MEMORY`).

Steps 1 to 3 are done by the common entry from the table. An operation that
fails changes nothing, except where its row says it stops partway.

### 3.4 Operations

`M` is the milestone. "needs" lists rights on the handle arguments in order;
`-` is no handle. Results are r1 to r4.

#### Handles

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 1 | `close` | h | any current handle, no right; the object need not be live | 1 |
| 2 | `attenuate` | h, rights | none; a subset (`INVALID`) | 1 |
| 3 | `copy` | h, rights, domain or 0 → handle | GRANT; domain MANAGE. 0 is the caller's. The handle returned is in the target's table | 1 |
| 4 | `info` | h → kind, rights, a, b | INSPECT (every kind that has it). memory: a size in pages, b flags; domain: a id; thread: a id; stream: a flags (1 confined, 2 coherent), b unit or all ones | 1 |

#### Memory and mappings

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 5 | `mem_create` | object, extra, pages, flags, max → handle | object: PAGED, an endpoint with REPLY (the pager; extra is its cookie); CONTIGUOUS, a stream with MANAGE (extra is align_log2); else 0 and extra 0. flags: EAGER 1, EXEC 2 (needs the MINT_EXEC authority, else `NO_RIGHTS`), RESIZABLE 4, PAGED 8, CONTIGUOUS 16, UNCACHED 32. Refused combinations: [kernel §3.5](../../design/kernel.md). `max` is used with RESIZABLE only, and is otherwise 0 | 1 (anonymous, resizable, uncached), 2 (paged), 4 (contiguous) |
| 6 | `mem_resize` | memory, pages → old pages | RESIZE. `BUSY` while attached or being supplied. A shrink sets the size first and may be finished by the kernel if the caller dies | 1 |
| 7 | `mem_supply` | memory, offset, source, source offset, pages → filled | MANAGE; source MAP_READ. ≤ 512 pages | 2 |
| 8 | `mem_dirty` | memory, offset, pages, bitmap out → pages looked at | MANAGE. one bit a page, ≤ 512 | 2 |
| 9 | `mem_evict` | memory, offset, pages → dropped | MANAGE. ≤ 512 pages | 2 |
| 10 | `mem_fail` | memory, offset, pages | MANAGE. ≤ 512 pages. Holes only; present pages stay | 2 |
| 11 | `pressure_bind` | lease or 0 (own domain), signal, bits, low pages | lease MANAGE with the pressure flag; signal RAISE. One binding per (scope, signal), at most 16 a scope (`LIMIT`); bits 0 unbinds it | 2 (own), 4 (lease) |
| 12 | `map` | domain, object, offset, length, hint, access → address | domain MAP; object is memory or window; access READ 1, WRITE 2, EXEC 4 (READ required, WRITE with EXEC `INVALID`), each needing the matching MAP right on the object (a window never EXEC) | 1 (memory), 4 (window) |
| 13 | `unmap` | domain, address, length | MAP. May split a mapping; all or nothing if the split cannot be allocated | 1 |
| 14 | `protect` | domain, address, length, access | MAP. Access never above what each mapping was made with the right to | 1 |

`hint` 0 takes the lowest free range; otherwise the range is exact and an
overlap is `INVALID`. `offset` is in bytes and page-aligned, and offset +
length must lie within the object's size (`max` for resizable memory). A range
outside the user window, the support page included, is `INVALID` in all three.

#### Domains, threads, scheduling

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 15 | `domain_create` | authorities, max priority, budget pages → handle | -. Each at most the caller's (`NO_RIGHTS` for authorities and priority, `BUDGET` for pages). The budget is fixed for life. Domains nest at most 32 deep (`LIMIT`) | 1 |
| 16 | `domain_kill` | domain, code | KILL. Reported as cause killed with this code | 1 |
| 17 | `domain_info` | domain → end code, cause, CPU ns, pages | INSPECT. cause 0 live, 1 exit, 2 fault, 3 killed. pages: what its budget has in use; once it is ending, what was in use when its last thread had ended | 1 |
| 18 | `fault_bind` | domain, endpoint or 0, cookie | MANAGE; endpoint REPLY. Fault calls carry the cookie. The binding does not keep the endpoint: one that has ended is as none | 2 |
| 19 | `domain_watch` | domain, endpoint, cookie | INSPECT; REPLY. One notice when the domain is dead, at once if it already is. The record is charged to the caller (`BUDGET`, `NO_MEMORY`); notices are in no order among watchers | 2 |
| 20 | `thread_create` | domain, sched, entry, sp, arg, tls → handle, thread id | SPAWN; BIND. entry and tls in the user window, sp 16-aligned and in it | 1 |
| 21 | `thread_start` | thread | START. `BUSY` if not in the created state | 1 |
| 22 | `thread_exit` | code, clear address or 0 → never returns | -. Writes 0 to the 4-byte word at the address and wakes it, if writable | 1 |
| 23 | `thread_self` | → thread id | - | 1 |
| 24 | `thread_set_tls` | value | - (the caller). In the user window | 1 |
| 25 | `thread_info` | thread → state, exit code, CPU ns, thread id | INSPECT | 1 |
| 26 | `sched_create` | kind, priority, quantum µs, budget µs, period µs → handle | -. Priority at most the caller's domain's max (`NO_RIGHTS`). quantum 1,000-100,000. budget 0 and period 0: unlimited; else 100 ≤ budget ≤ period, 1,000 ≤ period < 2³² | 1 |
| 27 | `sched_configure` | sched, priority, quantum, budget, period | MANAGE. Priority at most the caller's max. Never refills | 1 |
| 28 | `sched_info` | sched → kind and priority, quantum, budget, period | INSPECT | 1 |
| 29 | `sched_bind` | thread, sched | MANAGE; BIND | 1 |
| 30 | `yield` | | - | 1 |
| 31 | `domain_exit` | code → never returns | - (the caller's domain). Cause exit | 1 |

**Priority.** A thread runs at min(its context's priority, its own domain's
maximum), whoever made or changed the context; donation (§4) may lift it above
that maximum. A domain whose last thread ends by itself has cause exit and that
thread's code; one whose last MANAGE handle held by an ancestor goes (closed or
attenuated away; M01-2 §2.2) has cause killed and code `0xDEAD << 48`, the
first domain excepted. A domain that has had no thread is not ended by having
none. A thread never started ends when its last handle with START goes.

#### Waiting

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 32 | `addr_wait` | address, expected (32 bits), deadline, leeway, owner id or 0 | -. address 4-aligned and mapped writable. The key is (memory object, offset), so a shared mapping meets across domains. `WOULD_BLOCK` if the word differs (or on a poll). An owner that is the caller is `INVALID`; one that has exited or is in another domain donates nothing and is no error | 2 |
| 33 | `addr_wake` | address, count → woken | -. Same address rule | 2 |
| 34 | `signal_create` | → handle | - | 2 |
| 35 | `signal_raise` | signal, bits | RAISE | 2 |
| 36 | `signal_wait` | signal, mask, deadline, leeway → bits | WAIT. mask 0 `INVALID` | 2 |
| 37 | `doorbell_create` | signal, ring bits, gone bits → handle | MANAGE. ring nonzero, the two disjoint | 2 |
| 38 | `doorbell_ring` | doorbell | RING | 2 |
| 39 | `counter_create` | initial → handle | - | 2 |
| 40 | `counter_signal` | counter, value, status | SIGNAL. value not below the current one; status 0 none, 1 ok, 2 error, 3 gone, set once (`BUSY`) | 2 |
| 41 | `counter_wait` | counter, threshold, deadline, leeway → value, status | WAIT | 2 |
| 42 | `counter_page` | counter → memory handle | WAIT. A page with value at 0 and status at 8; the handle has GRANT, INSPECT, MAP_READ | 2 |
| 43 | `waitset_create` | → handle | - | 2 |
| 44 | `waitset_watch` | waitset, source or 0, mask, cookie, threshold | MANAGE; source: signal or counter WAIT, endpoint REPLY, domain or thread INSPECT, line MANAGE, pending INSPECT. threshold is for counters, else 0. mask 0 removes; source 0 (mask 0) removes every registration with the cookie | 2 |
| 45 | `waitset_wait` | waitset, events out, max (1-8), deadline, leeway → count | WAIT. A second waiter is `BUSY` | 2 |

**Wait_Set triggers** are levels and consume nothing: an event is reported on
every wait while its condition holds. Signal: set bits within the mask (take
them with `signal_wait` as a poll). Line: unacknowledged vector bits. Endpoint:
a call or notice is queued. Domain: dead. Thread: exited. PendingCall: replied
or ended, until collected. Counter: value at or past the threshold, or status
set (watch again with a higher threshold to re-arm). A registration is per
(Wait_Set, object): watching again replaces mask, cookie and threshold. A source
that ends is reported once with the gone flag and its registration removed.
Among more ready sources than `max`, successive waits take turns.

#### Calls

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 46 | `endpoint_create` | → handle | - | 2 |
| 47 | `badge_create` | endpoint, cookie → handle | REPLY. `destroy` on the handle revokes the badge: its handles become `REVOKED`. The badge-gone notice comes when the last handle with CALL goes, or at `destroy`, so a minter may keep a DESTROY-only handle and strips DESTROY before granting | 2 |
| 48 | `call` | to, message, reply out, deadline, leeway | endpoint or badge CALL. A poll deadline is `INVALID` here and in `call_start` | 2 |
| 49 | `call_start` | to, message, deadline → pending | CALL | 2 |
| 50 | `call_result` | pending, reply out | `WOULD_BLOCK` while in flight; otherwise the call's outcome, once, then `REVOKED` | 2 |
| 51 | `call_cancel` | pending | | 2 |
| 52 | `recv` | endpoint, received out, deadline, leeway | REPLY | 2 |
| 53 | `reply` | token, message | reply token. Consumed only on `OK`, or if the call ended (`REVOKED`) | 2 |
| 54 | `reply_recv` | token, message, endpoint, received out, deadline, leeway | reply; REPLY. If the reply fails nothing is received | 2 |
| 55 | `thread_cancel` | thread, flags | MANAGE. Marks a cancel pending on the thread; flag 1 clears the mark instead | 2 |

A pending cancel is consumed by the thread's current or next cancellable wait
(`addr_wait`, `signal_wait`, `counter_wait`, `waitset_wait`, `call`, `recv`,
the receive half of `reply_recv`), which returns `CANCELED` once; marks do not
count up. A poll does not consume it. A `call` entered with a mark pending
returns `CANCELED` without sending. A thread may clear its own mark, so a
cancel that lost its race does not end a later, unrelated wait. Waits inside a fault or a paged hole, and
`random_read`, are not cancellable.

A call's status is the transport's: what the server says is in the reply.

#### Log, trace, random, debug

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 56 | `log_write` | severity, text, length (≤ 160) | the LOG authority | 1 |
| 57 | `log_watch` | log memory, signal, bits | MAP_READ; RAISE. One binding per signal, at most 16 (`LIMIT`); bits 0 unbinds it | 2 |
| 58 | `trace_rings` | lease → memory handle | lease MANAGE with the trace flag. Read-only rings, one per core | 4 |
| 59 | `trace_mask` | lease, mask | same | 4 |
| 60 | `random_read` | buffer, length (≤ 256) | -. Waits until seeded | 1 |
| 61 | `random_add` | buffer, length (≤ 256) | the HARDWARE authority | 1 |
| 62 | `debug_stop` | thread → stop | DEBUG. `BUSY` if already stopped (the caller's own stop included); `REVOKED` if the thread has exited; closing the stop resumes | 2 |
| 63 | `debug_get_regs` | stop, regs out (8-aligned) | `BUSY` until parked, or while a wait of its is ending; `REVOKED` once it has exited | 2 |
| 64 | `debug_set_regs` | stop, regs in | `BUSY` until parked, or while it is blocked in any wait, its fault call included. Privileged bits are forced, never taken; a pc, sp or thread pointer above the user window becomes 0; amd64 `gs_base` is read 0 and ignored | 2 |
| 65 | `debug_read` | stop, address, buffer, words (≤ 32) | the target's own mapping must allow reading (`INVALID`) | 2 |
| 66 | `debug_write` | stop, address, buffer, words (≤ 32) | the target's own mapping must allow writing (`INVALID`): never executable memory | 2 |

A stopped thread is **parked** when it is not running user code: held at its
return to user mode, or blocked in any wait, its own fault call included.
`thread_info` says blocked of a held thread. A debugger that would change the
registers of a thread blocked in its fault call stops it first and then answers
the call: the thread is held on its way out.
Breakpoints and an interposed fault endpoint are not in RC1 (decision 55).

#### Watchdog

| # | Operation | Arguments → results | Needs | M |
|---|---|---|---|---|
| 91 | `heartbeat` | flags: 0, or `VX_HEARTBEAT_CONFIRM` to commit the boot (M5) | the HEARTBEAT authority | 3 |

The supervisor's proof that the remote set answers ([kernel
§4.5](../../design/kernel.md), [platform §4.5](../../design/platform.md)). It
takes no handle and reads no argument register. Check order: the number (§3.3
step 1), then the caller's domain's authority (`NO_RIGHTS`); steps 2, 3 and 5
do not apply. Statuses: `OK`, `NO_RIGHTS`. On `OK` the kernel notes the time of
the call; it changes nothing else, and is `OK` on a confirmed boot and on a
machine with no watchdog too.

The authorities are LOG 1, MINT_EXEC 2, HARDWARE 4, HEARTBEAT 8
(`VX_AUTH_*`). `domain_create` gives at most the caller's, so HEARTBEAT reaches
the launcher from userboot and no one else: the launcher gives it to no
service, and the manifest grammar has no word for it.

#### Hardware

All are M4.

| # | Operation | Arguments → results | Needs |
|---|---|---|---|
| 67 | `lease_root` | → handle, RSDP address | the HARDWARE authority. There is one root lease; each call returns a handle to it, without DESTROY: it is not ended |
| 68 | `lease_derive` | lease, `vx_lease_spec` → handle | MANAGE; a subset (else `INVALID`). `REVOKED` from a lease past held, `LIMIT` past its vectors or 8 deep |
| 69 | `lease_end` | lease, gone | DESTROY. A held lease without `gone` starts quiescing and answers `BUSY` |
| 70 | `lease_done` | lease | MANAGE. `INVALID` while held |
| 71 | `lease_state` | lease → state | INSPECT |
| 72 | `lease_notify` | lease, signal, quiesce bits, clear bits | INSPECT; RAISE. One binding per signal, at most 16; both zero unbinds it |
| 73 | `window_create` | parent, base, length, type (1 device, 2 write-combine, 3 cached) → handle | lease MANAGE, or window MANAGE to divide it (the child has the same type and at most the parent handle's MAP rights). `NO_RIGHTS` outside the lease or parent; `INVALID` over anything the memory map lists but MMIO (the framebuffer excepted) or a device the kernel keeps; `BUSY` over a live window of another type; `LIMIT` past 512 |
| 74 | `line_wired` | lease, number, flags → handle | MANAGE. flags: LEVEL 1, ACTIVE_LOW 2 (ignored on arm64), SHARED 4. `number` is the ACPI GSI; `INVALID` if the controller has no such input, `NO_RIGHTS` outside the lease, `BUSY` if held and not shared alike, `REVOKED` from a lease past held |
| 75 | `line_message` | lease, requester, msix, count, `vx_vector[count]` out → handle | MANAGE |
| 76 | `line_ack` | line, bits | MANAGE |
| 77 | `line_info` | line, info out | INSPECT |
| 78 | `line_steer` | line, vector, core, vector out | MANAGE |
| 79 | `stream_create` | lease, `vx_dma_identity` → handle | MANAGE |
| 80 | `stream_attach` | stream, memory, offset, pages (≤ 512), direction (1 device reads, 2 writes, 3 both), `vx_segment[pages]` out → count | MANAGE; MAP_READ for the device to read, MAP_READ and MAP_WRITE to write; the segments are undefined unless `OK` |
| 81 | `stream_detach` | stream, address, pages | MANAGE |
| 82 | `stream_reach` | stream, base, length | MANAGE |
| 83 | `stream_notify` | stream, signal, bits | MANAGE; RAISE. One binding per signal, at most 16; bits 0 unbinds it |
| 84 | `stream_faults` | stream, faults out, max → count | MANAGE |
| 85 | `ports_grant` | lease, domain, base, count | MANAGE; MANAGE. amd64, else `UNSUPPORTED` |
| 86 | `destroy` | h | DESTROY on a window, line, stream or badge: it ends at once, whatever handles exist (badge: M2) |
| 87 | `platform_framebuffer` | lease, info out | INSPECT |
| 88 | `trap_create` | lease, mask → handle | MANAGE; mask within the lease's |
| 89 | `trap_call` | trap, function, argument pointer, length | INVOKE; function in the trap's mask |
| 90 | `quiesce_register` | window, `vx_quiesce_op[count]`, count (≤ 8; 0 removes the window's set) | MANAGE |
| 92 | `stream_exclude` | lease (the root), segment, `vx_range[count]`, count (≤ 32) | MANAGE |

### 3.5 Layouts

    struct vx_msg {                 // 272 bytes
        uint64_t tag;
        uint32_t words;             // ≤ 32
        uint32_t handles;           // ≤ 3 and ≤ words
        uint64_t word[32];          // the last `handles` of `words` are handles
    };
    struct vx_received {            // 304 bytes
        uint64_t flags;             // 1: from the kernel; 2: handles lost; 4: through a badge
        uint64_t cookie;            // the badge's or binding's, or 0
        uint64_t token;             // reply handle, or 0 for a notice
        uint64_t reserved;
        struct vx_msg msg;
    };
    struct vx_event { uint64_t cookie, bits, kind, reserved; };   // kind bit 32: source gone

A handle word of 0 is `BAD_HANDLE`. Only `flags` bit 0 says a message is the
kernel's; no user message can set it. Kernel tags, with the reply verdicts each
takes (another tag, or a user's verdict on a notice, is `INVALID`):

| Tag | Words | Token | Verdicts |
|---|---|---|---|
| 0 fault | thread id, kind, address, pc, sp, syndrome0, syndrome1, flags, thread handle (GRANT, INSPECT, DEBUG) | yes | 0 retry, 1 resume at word 0, 2 end thread, 3 end domain with code word 0 ([kernel §4.3](../../design/kernel.md)) |
| 1 badge gone | none | no | |
| 2 page wanted | thread id, page, count (1), flags (1: a write) | yes | the reply's tag: 0 retry, 1 fail: the faulter gets a fault of kind 4 (pager failed) at its own fault endpoint. A token closed unanswered is a fail |
| 3 call gone | the token it names | no | |
| 4 domain gone | domain id, cause, code | no | |

A fault verdict carries no handles, and a resume address lies in the user window
(`INVALID` otherwise, and the token stays). Flags bit 0 is write. Verdict 3 ends
the domain with cause fault. Verdict 2 gives the thread the exit code
`0xFA17 << 48 | address`, so that a domain whose last thread it ends does not
report a clean exit. A domain that ends for want of a fault endpoint, or for a
lost call, has that code, cause fault.

Fault kinds: 1 unmapped, 2 permission, 3 bus, 4 pager failed, 7 no memory. A
pager's reply can do nothing else to the faulting domain.

Handles in a message are held by the kernel from the send and installed in the
receiver's table when the message is copied to it, all or none. **Notices
without handles are delivered ahead of queued calls.** If a call's or fault's
handles cannot be installed, it is delivered with flag 2 and its handle words
zero, so a full table cannot wedge a queue; if even the token cannot be, `recv`
fails with `BUDGET`, `NO_MEMORY` or `LIMIT` and the call stays. If a reply's
handles cannot be installed, the caller gets that status and they are closed.

Hardware layouts (M4):

    struct vx_range    { uint64_t base, length; };
    struct vx_ports    { uint16_t base, count; uint32_t reserved; };
    struct vx_dma_identity { uint32_t type;      // 1 PCI requester, 2 IORT named component, 3 platform-record name
                             uint32_t requester; // segment << 16 | requester id, for type 1
                             char name[56]; };   // types 2 and 3, NUL-terminated
    struct vx_lease_spec {          // each list ≤ 64 entries
        uint64_t mmio, ports, lines, identities;          // pointers to vx_range, vx_ports, uint32_t, vx_dma_identity
        uint32_t mmio_count, port_count, line_count, identity_count;
        uint32_t vectors, traps;                          // message-vector budget; mask of 1 << trap function
        uint32_t flags, reserved;                         // 1 machine-wide pressure, 2 trace
    };
    struct vx_vector   { uint64_t address; uint32_t data, core; };
    struct vx_line_info { uint32_t kind /* 1 wired, 2 message */, count, number_or_flags, reserved; uint32_t core[32]; };
    struct vx_segment  { uint64_t address, length; };
    struct vx_stream_fault { uint64_t address; uint32_t direction, kind; uint64_t count; };
    struct vx_fb_info  { uint64_t base, size; uint32_t width, height, stride, format /* 1 BGRX8888, 2 RGBX8888 */; };
    struct vx_quiesce_op { uint32_t kind /* 1 write, 2 update, 3 poll */, width /* 1, 2, 4 */; uint64_t offset, value, mask; };
    struct vx_boot_facts { uint32_t slot, trial, warm_boots, console_kind /* 1 PL011, 2 16550 */;
                           uint64_t console_base; uint8_t boot_partition[16]; };
    // arm64                                     // amd64
    struct vx_regs { uint64_t x[31], sp, pc, pstate, tpidr; };
    struct vx_regs { uint64_t rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, r8_to_r15[8], rip, rflags, fs_base, gs_base; };

A quiesce offset is within the window; a poll waits until `(read & mask) ==
value`, all polls together at most 20 ms. Vectors and segments are written only
on `OK`.

Trap functions, their argument and its length:

| Function | Argument |
|---|---|
| 1 probe | out: `uint32_t` mask of the functions this machine has |
| 2 reset, 3 power off | none |
| 4 warm boot | `struct vx_warm_boot { uint64_t kernel, kernel_length, image, image_length, command_line, command_line_length; }`; limits [kernel §4.5](../../design/kernel.md) |
| 5 sampler | `uint32_t` samples a second per core, 0 stops |
| 6 set UTC | `struct vx_utc { uint64_t seconds, counter; }` |
| 7 set capacity | `struct vx_capacity { uint32_t core, capacity; }`, 1-1024 |

### 3.6 What the first program gets

The kernel enters userboot with `arg` pointing to a read-only page:

    struct vx_start {
        uint64_t self_domain;       // all the domain rights
        uint64_t boot_image;        // memory: GRANT, INSPECT, MAP_READ (the same for the next four)
        uint64_t log;
        uint64_t command_line;
        uint64_t node_files;
        uint64_t boot_facts;        // holds struct vx_boot_facts
        uint64_t panic_record;      // memory: GRANT, INSPECT, MAP_READ, MAP_WRITE; 0 if there is none
    };

with all four authorities, budget all free frames less the kernel's reserve,
max priority 255, one thread at priority 5, timeshare, quantum 2,000 µs, a
4-page stack. The support page is at `0x7FFFFFC000`, mapped in every domain
([kernel §3.9](../../design/kernel.md)); its first word is the ABI stamp, which
the build also writes into every program's stamp note. A kernel refuses a
userboot whose stamp differs.

## 4. Behaviour

Blocking operations: 32, 36, 41, 45, 48, 52, 54, and 60 before the seed. Each
takes a deadline and leeway, except 60. A wait ends exactly one way: the event,
`TIMED_OUT`, `CANCELED` (by `thread_cancel`), or the thread's end. A poll
(deadline 1) never sleeps and answers `WOULD_BLOCK`.

`stream_create`, `stream_attach`, `stream_detach` and `destroy` of a Stream may
wait, without a deadline argument, for an IOMMU unit ([M04-2](M04-2-streams-smmu.md) §4.5).

A thread killed while in a call never returns to user space: nothing is written.

## 5. Concurrency

None of the interface's own. A handle value read from a table is a claim on the
object only until the operation pins it (M01-2); two threads of one domain may
close and use a handle at once, and the user sees `REVOKED` or `BAD_HANDLE`,
never another object, since a slot's generation moves on close. User structures
are copied once into the kernel, validated there, and not read again
(invariant 9).

## 6. Limits

| Limit | Value |
|---|---|
| handles per domain | 15,456 |
| domain nesting | 32 |
| mappings per domain | 8,192 |
| sources per Wait_Set, Wait_Sets per source | 63, 8 |
| port ranges per domain | 16 |
| live windows (machine) | 512 |
| lease nesting | 8 |
| signal bindings per source | 16 |
| quiesce sets, interrupt line vectors (machine) | 128, 252 |

The 16 bindings of a source are shared by its holders: the device manager binds
its own before it grants a lease or stream.
| message words, handles | 32, 3 |
| log text | 160 bytes |
| random per call | 256 bytes |
| pages per supply, attach, dirty | 512 |
| events per wait | 8 |
| thread priority | 0-255 |
| quantum; budget and period | 1-100 ms; < 2³² µs |

Every operation's time with interrupts masked is bounded by these; those that
cannot be are done in bounded steps (M01-2 §4.3).

A charge stays with the domain that made the object until the object ends, so
an object handed to another domain still counts against its maker, or after the
maker's death against its parents (M01-2 §2.4).

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| every status is reachable and tested | a host test per operation and status on the host `Machine`; the table drives a check that each operation has tests for steps 2 and 3 of §3.3 |
| check order | a call wrong in two ways returns the earlier |
| no padding, reserved zero | `static_assert`; a nonzero reserved field is refused |
| registers | a QEMU test fills every register, makes a call and compares, on both arches |
| hostile arguments | fuzz numbers, handles, pointers (into the kernel window, the support page, unaligned, wrapping) on host and in QEMU |

Operation 91, `heartbeat`, and the HEARTBEAT authority were added at M3
(2026-12-28) and reviewed with M3's code (§9).

## 8. Findings answered

F-kernel-13 (one operation, one signature), -16 (no Stale or Poisoned), -17
(`BUDGET`), -09 (no queue limit), -24 (checked privileged values: 20, 24, 64),
-11 (priority ceiling), -08 (decision 54).

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1: ceiling bypassed by bind or configure | yes | effective priority is min(context, own domain max); create and configure limited by the caller's; donation may exceed (§3.4) |
| 1 | 2: debug_write bypasses W^X; Stop semantics open | yes | read and write go through the target's access; parked, second stop and fault-handle rights stated |
| 1 | 3: pager reply could redirect a domain | yes | tag 2 takes retry or fail only; fault kind 4 |
| 1 | 4: lost cancel | yes | sticky pending mark; cancellable waits listed |
| 1 | 5: Wait_Set semantics missing | yes | level, non-consuming, keyed by object, removal by cookie |
| 1 | 6: no program exit | yes | `domain_exit` (31); end codes stated |
| 1 | 7: close on a revoked handle; closed-handle status | yes | close skips liveness; stale value is `BAD_HANDLE` |
| 1 | 8: binding cardinality and authority | yes | log_watch needs the log memory; one binding per signal, capped |
| 1 | 9: driver could fill the quiesce list | yes | window MAP_READ and MAP_WRITE; MANAGE only divides and registers |
| 1 | 10: userboot handles unusable; no panic record | yes | GRANT and INSPECT; `panic_record` |
| 1 | 11: milestones contradict HLDs | yes | debug is M2; own-domain pressure M2 |
| 1 | 12: hardware layouts deferred | yes | fixed in §3.5 |
| 1 | 13: row format too weak | no | optional and per-kind rights; no handle past a2 (`mem_create` reordered); check order restated |
| 1 | 14: rights nothing consumes | no | table states what each gates; unused removed; non-subset is `INVALID` |
| 1 | 15: MANAGE needed to map own memory | no | MAP and SPAWN split from MANAGE |
| 1 | 16: kernel messages aimed at any server | no | pager, fault and watch take REPLY and a cookie |
| 1 | 17: user pointers | no | §3.2 |
| 1 | 18: recv head-of-line | no | handle-less notices first; handles lost flag |
| 1 | 19: charge of an object outliving its maker | no | stated in §6; no domain_budget operation: budgets stay fixed |
| 1 | 20: shared-key address wait | no | writable mapping required, one key form; dead owner ignored |
| 1 | 21: many root leases | no | one |
| 1 | 22: quantum unbounded; ms coarse | no | µs; quantum 1-100 ms |
| 1 | 23: no badge revocation | no | destroy on a badge; flag 4 |
| 1 | 24: thread lifetime gaps | no | never-started rule, clear address; no thread kill (kernel §2.3 changed) |
| 1 | 25: counter gone on attenuation | no | stated |
| 1 | 26: map range | no | stated |
| 1 | 27: handle word 0 | no | `BAD_HANDLE` |
| 1 | 28: poll call | no | `INVALID` |
| 1 | 29: stamp misses layouts | no | ifhash of the header |
| 1 | 30: limits; kernel.md drift; own paging | no | limits added; kernel.md fixed; own-paging rule dropped, it harms only its owner, who can be killed |
| M3 | operation 91 `heartbeat`: authority check, gate, refusal | – | no defect found |
