// [BM] The Athanor system-call ABI: what user space and the kernel agree on (design 00 §6, 01 §1; approved by the owner
// 2026-12-17, docs/athanor-rework-scope.md §12). One header, typed C23 enums with static_asserts (Q15); the kernel's core
// keeps the same values in Swift (core/Abi.swift) and a host test compares the two, so neither can drift. A call number is
// never reused: a retired one is renamed ATH_CALL_RETIRED_n and answers ATH_UNSUPPORTED.
//
// Registers. arm64: `svc #0`, number in x8, arguments x0..x5, status in x0, results in x1..x4. amd64: `syscall`, number in
// eax, arguments rdi, rsi, rdx, r10, r8, r9, status in rax, results in rdi, rsi, rdx, r8 (the owner, 2026-12-17; `syscall` itself takes rcx and r11). Every call clobbers the caller-saved
// registers of the C ABI of its architecture. (The short frame for ipc_call, ipc_recv and ipc_reply_recv is below.)
#pragma once
#include <stdint.h>

// A handle is a u64: slot in bits 0..23, slot generation in bits 24..63. 0 is the null handle; generations start at 1;
// all ones is retired and never minted.
typedef uint64_t ath_handle_t;
enum : uint64_t {
    ATH_HANDLE_SLOT_BITS = 24,
    ATH_HANDLE_GENERATION_BITS = 40,
    ATH_HANDLE_NULL = 0,
};
static_assert(ATH_HANDLE_SLOT_BITS + ATH_HANDLE_GENERATION_BITS == 64, "a handle is one 64-bit register");

// Status: 0 is Ok and nothing else; results travel in other registers. 0x00..0x16 are Quark's wire values (0x04, Quark's
// KindMismatch, is unused: a wrong kind is BadHandle, 01 §1); the rest are Athanor's.
enum ath_status : uint32_t {
    ATH_OK = 0x00,
    ATH_BAD_HANDLE = 0x01,
    ATH_NO_RIGHTS = 0x02,
    ATH_INVALID = 0x03,
    ATH_NO_MEMORY = 0x05,
    ATH_WOULD_BLOCK = 0x04,
    ATH_UNSUPPORTED = 0x06,
    ATH_BUSY = 0x0a,
    ATH_TIMED_OUT = 0x15,
    ATH_BUDGET_EXCEEDED = 0x07,
    ATH_REVOKED = 0x0e,
    ATH_CANCELED = 0x17,
    ATH_STALE = 0x18,
    ATH_POISONED = 0x19,
    ATH_LIMIT = 0x1a,
};

// Object kinds (00 §4) and the auxiliary capability kinds. 0 is no kind.
enum ath_kind : uint32_t {
    ATH_KIND_NONE = 0,
    ATH_KIND_DOMAIN = 1,
    ATH_KIND_THREAD = 2,
    ATH_KIND_SCHED_CONTEXT = 3,
    ATH_KIND_MEMORY = 4,
    ATH_KIND_ENDPOINT = 5,
    ATH_KIND_SIGNAL = 6,
    ATH_KIND_WAIT_SET = 7,
    ATH_KIND_DOORBELL = 8,
    ATH_KIND_WINDOW = 9,
    ATH_KIND_LINE = 10,
    ATH_KIND_STREAM = 11,
    ATH_KIND_TRAP = 12,
    ATH_KIND_LEASE = 13,
    ATH_KIND_SUPPLY = 14,
    // 15 is reserved for Submit_Ring (00 §4).
    ATH_KIND_PART = 16,
    ATH_KIND_REPLY_TOKEN = 17,
    ATH_KIND_BADGE = 18,
    ATH_KIND_STOP = 19,
};

// Rights: a u32 in the slot. Bits 0..7 are common; 8.. are the kind's own and are numbered in the slice that makes the kind.
enum ath_rights : uint32_t {
    ATH_RIGHT_GRANT = 1u << 0,     // copy the capability, send it (no separate transfer right)
    ATH_RIGHT_DESTROY = 1u << 1,
    ATH_RIGHT_INSPECT = 1u << 2,
    ATH_RIGHT_DEBUG = 1u << 3,
    ATH_RIGHT_MANAGE = 1u << 4,    // change the object: a scheduling context's values (sched CONFIGURE), a thread's context (sched BIND), ...
    ATH_RIGHTS_COMMON = 0xff,
    // Memory: what a mapping of it may allow. `mem_create` gives read and write; execute is minted only by MINT_EXEC.
    ATH_RIGHT_MAP_READ = 1u << 8,
    ATH_RIGHT_MAP_WRITE = 1u << 9,
    ATH_RIGHT_MAP_EXEC = 1u << 10,
    ATH_RIGHT_RESIZE = 1u << 11,   // Memory: mem op RESIZE (a resizable memory's handle has it)
    // Scheduling context: a thread may be bound to it. Thread: it may be started.
    ATH_RIGHT_INVOKE = 1u << 8,    // Trap: lease op TRAP_CALL
    ATH_RIGHT_BIND = 1u << 8,
    ATH_RIGHT_START = 1u << 8,
    // Endpoint: a client may call it, a server may receive on it and reply. (A Badge handle has CALL.)
    ATH_RIGHT_CALL = 1u << 8,
    ATH_RIGHT_REPLY = 1u << 9,
    // Signal: raise bits, wait for bits.
    ATH_RIGHT_RAISE = 1u << 8,
    ATH_RIGHT_WAIT = 1u << 9,
    // Domain: end it.
    ATH_RIGHT_KILL = 1u << 8,
    // Doorbell: raise its bits on its Signal (doorbell op RING).
    ATH_RIGHT_RING = 1u << 8,
};

// Calls, numbered from 1 in the order they are implemented (00 §6). 0 is never a call.
enum ath_call : uint32_t {
    ATH_CALL_CAP_CLOSE = 1,
    ATH_CALL_CAP_ATTENUATE = 2,
    ATH_CALL_CAP_COPY = 3,         // (handle, rights[, domain]) -> new handle; with a Domain handle that has MANAGE, the copy goes into that domain's table
    ATH_CALL_CAP_INFO = 4,         // (handle) -> kind, rights; a Memory also returns its size in pages now (r3 bits 0-59) and flags (r3 bits 60-63: 1 resizable, 2 paged, 4 contiguous, 8 uncached)
    ATH_CALL_MEM_CREATE = 5,       // (pages, flags, max, pager, stream, align_log2) -> memory handle; flags bit 0 Eager, bit 1 Exec (the handle may be mapped executable; needs the MINT_EXEC authority), bit 2 Resizable (max is the most pages it may reach; the handle gains RESIZE), bit 3 Paged (pager is an Endpoint or Badge handle with CALL whose server fills the pages; the handle gains MANAGE). Resizable and Paged are Zero kinds: not with Eager or Exec. Bit 4 Contiguous: one physically contiguous run from the pool set aside at boot, every page present (Eager is implied), its first address a multiple of 2^align_log2 bytes (0 or 12: a page); not with Exec, Resizable or Paged; stream is a Stream handle with MANAGE; NO_MEMORY when the pool has no such run. Bit 5 Uncached, with bit 4 or without: no mapping of it is cached, in any domain, for a device that does not see the CPUs' caches (amd64's all do: cached there); every page present; not with Exec, Resizable or Paged; stream as for bit 4; no call takes a buffer in it (`invalid`), nor does SUPPLY take a page of it. Pages past the size, or mapped beyond it, fault as a bus error
    ATH_CALL_VM_MAP = 6,           // (domain, memory, offset, len, hint, prot) -> address
    ATH_CALL_VM_UNMAP = 7,         // (domain, address, len)
    ATH_CALL_VM_PROTECT = 8,       // (domain, address, len, prot)
    ATH_CALL_SCHED_CREATE = 9,     // (kind, priority, quantum, budget, period) -> scheduling-context handle (GRANT, DESTROY, INSPECT, MANAGE, BIND); quantum, budget and period below 2^32 ticks
    ATH_CALL_THREAD_CREATE = 10,   // (domain, sched, entry, sp, arg, tls) -> thread handle (GRANT, DESTROY, INSPECT, DEBUG, MANAGE, START); made, not started; the kernel loads tls into the user thread pointer (tpidr_el0, FS base) whenever the thread runs
    ATH_CALL_THREAD_START = 11,    // (thread)
    ATH_CALL_THREAD_EXIT = 12,     // (code): does not return
    ATH_CALL_THREAD_INFO = 13,     // (thread) -> state, exit code
    ATH_CALL_ADDR_WAIT = 14,       // (address, expected, deadline, owner): sleeps while the 32-bit word holds expected; WouldBlock if it does not
    ATH_CALL_ADDR_WAKE = 15,       // (address, count) -> woken
    ATH_CALL_IPC_CALL = 16,        // (endpoint or badge, buffer, words, tag, reply words, deadline) -> reply tag, reply words; SHORT FRAME. deadline: absolute ns, 0 none; it bounds only the wait in the endpoint's queue: `timed_out` if no server took the call by then, never once one has (a call that need not queue never times out, as ipc_recv)
    ATH_CALL_IPC_RECV = 17,        // (endpoint, buffer, capacity words, deadline) -> token, tag, words, badge; SHORT FRAME. deadline: absolute ns, 0 none; 1 is a poll: `would_block` when nothing is queued (a notice is still delivered). A Wait_Set watching the endpoint says READABLE (bit 0) as a hint, coalesced and possibly stale: take calls with polls until `would_block`. Do not block in ipc_recv on an endpoint a Wait_Set watches: the receiver takes the call and the set hears nothing
    ATH_CALL_IPC_REPLY = 18,       // (token, buffer, words, tag)
    ATH_CALL_IPC_REPLY_RECV = 19,  // (endpoint, token, buffer, words, tag, receive buffer) -> as ipc_recv; SHORT FRAME
    ATH_CALL_ENDPOINT_CREATE = 20, // () -> endpoint handle
    ATH_CALL_BADGE_MINT = 21,      // (endpoint, value) -> badge handle (needs MANAGE; the handle has CALL and GRANT)
    ATH_CALL_SIGNAL_CREATE = 22,   // () -> signal handle (GRANT, DESTROY, INSPECT, MANAGE, RAISE, WAIT)
    ATH_CALL_SIGNAL_RAISE = 23,    // (signal, bits)
    ATH_CALL_SIGNAL_WAIT = 24,     // (signal, mask, deadline) -> the bits taken; a deadline is absolute nanoseconds (0: none; 1, always past: poll, WouldBlock)
    ATH_CALL_WAITSET_CREATE = 25,  // (0) -> set handle (GRANT, DESTROY, INSPECT, MANAGE, WAIT)
    ATH_CALL_WAITSET_WATCH = 26,   // (set, source, mask, cookie): mask 0 unwatches; a Signal source needs WAIT, an Endpoint REPLY, a Domain INSPECT (bit 0: the domain is dead, its reap done)
    ATH_CALL_WAITSET_WAIT = 27,    // (set, buffer, capacity, deadline) -> count; events are 4 words: cookie, bits, kind | flags << 32 (1 = DEAD), 0
    ATH_CALL_DOMAIN_CREATE = 28,   // (flags: bit 0 LOG, bit 1 MINT_EXEC, bit 2 HARDWARE; only what the caller holds) -> domain handle (GRANT, DESTROY, INSPECT, MANAGE, KILL)
    ATH_CALL_DOMAIN_KILL = 29,     // (domain, code): ends the domain; needs KILL
    ATH_CALL_FAULT_BIND = 30,      // (domain, endpoint or badge with CALL; 0 unbinds): the domain's unfillable faults become calls on it; needs MANAGE
    ATH_CALL_DOMAIN_INFO = 31,     // (domain, what): what 0 -> state (0 live, 1 dying, 2 dead: its memory and handles are given back), exit code (once dead), live threads; what 1 -> 0 (CPU time, not counted yet), the pages of memory in its tables
    ATH_CALL_LOG_WRITE = 32,       // (buffer, length <= 256): bytes to the console; needs the LOG authority (domain_create flags, a0: 1 = LOG, only if the caller has it)
    ATH_CALL_LEASE = 33,           // (op, a1..a5): hardware, one call for the family. op 0 ROOT -> lease handle (GRANT, DESTROY, INSPECT, MANAGE), rsdp address; needs the HARDWARE authority (domain_create flags bit 2). op 1 WINDOW(parent, base, length, type) -> window handle (GRANT, DESTROY, INSPECT, MAP_READ, MAP_WRITE): the parent a lease (MANAGE), or a window (DESTROY) to divide, `base` an offset into it (every lease begins at address 0); type 0 Device, 1 WriteCombine, 2 Cached, `invalid` past those; pages inside the parent, none of them memory (RAM, the kernel, the handoff, the boot filesystem) and none on a PCI bus the MCFG does not decode at a base whose configuration space the range touches (`noRights` otherwise). `busy`: it overlaps a live window of another type, unless that is its own parent and was never mapped, which is then `busy` to vm_map for good. A window ends with its parent. vm_map of a window maps its pages with its type, never executable (offset and length in bytes into the window). op 2 LINE(lease, number, flags: bit 0 level, bit 1 active low) -> line handle (GRANT, DESTROY, INSPECT, WAIT): a wired interrupt of the controller (a GIC interrupt id, an I/O APIC input); `busy` if another line holds it, `limit` when the kernel's 252 vectors are taken or the lease's vector budget is spent (one a wired line, one a message vector); a Wait_Set watches it (bit 0). The kernel steers each line to a core, the cores taken in turn, and masks a wired one as it takes it. op 3 ACK(line, bits): clears those bits of the event (0: all the line's) and unmasks a wired line. op 4 INFO(line) -> time of the last interrupt (ns), how many have come, and a word: the number or requester id (bits 0-31), the core that took the last interrupt (32-39), 1 for a message line (40), its vectors (48-55). op 5 STREAM(lease, requester id) -> stream handle (GRANT, DESTROY, INSPECT, MANAGE): a PCI function's DMA identity. op 6 ATTACH(stream, memory, offset, length, buffer) -> pages: pins the pages (they are made present and private) and writes the device address of each to the caller's buffer, one word each (at most 512 pages; the memory handle needs MAP_READ and MAP_WRITE). op 7 DETACH(stream, memory, offset, length): the same range as an attach. op 20 REACH(stream, base, length, device base): the stream needs MANAGE; the device addresses only the RAM at [base, base + length) and finds its first byte at `device base`: ATTACH then answers physical addresses less base - device base, and `invalid` for a page outside; Contiguous memory for the stream comes from inside (NO_MEMORY otherwise). It narrows only: `invalid` past the reach now, or for another base - device base than one set before; `busy` while a page is attached. Pages, none of them past 2^52. op 8 PLATFORM(lease, what): what 0, the boot framebuffer -> base, size, and a word of width | height << 16 | stride << 32 | format << 48 (1 RGBX, 2 BGRX); `invalid` if the loader found none. op 14 MESSAGE(lease, requester id, flags: bit 0 MSI-X, count, buffer) -> line handle: `count` message vectors of a PCI function (MSI 1, MSI-X 1 to 32), vector i raising bit i; writes three words a vector to the buffer: the address and data the device writes, and the core it reaches. The kernel never masks a message vector: ACK before reading the device, and mask a vector in the device (MSI-X Vector Control, MSI per-vector mask or enable) to poll or take it down; no op masks a line. `unsupported` where the machine makes none (arm64 without a GIC ITS, or a requester id past the ITS's table). Without interrupt remapping a device can write any vector. op 15 DESTROY(handle): ends one Window, Line or Stream (the handle needs DESTROY; any other kind is `invalid`): every handle to it is `revoked`, a line's interrupts released, a stream's pins dropped; a window is unmapped in every domain before the call returns, and ends every window made of it. op 16 STEER(line, bit, core) -> for a message vector, the address and data the device writes from now on: vector `bit` (a wired line: 0) moved to `core`; the line needs DESTROY. `invalid` for a core not started or a bit the line has not; `busy` (amd64) for a level interrupt in service. The driver writes the answer into the MSI capability or MSI-X entry; on amd64 the old vector reaches the line until the next move or its end. op 17 DERIVE(lease, vectors, base, length) -> lease handle (GRANT, DESTROY, INSPECT, MANAGE): a child lease over the same pages (base, length 0, 0 or left out: the parent's whole range, the only one built; any other `invalid`) with `vectors` carved out of the parent's vector budget (needs MANAGE; 0 or left out: none; `invalid` past the parent's whole budget, `limit` past what it can spend); a line's vectors come back when it ends, a child's budget when it is severed, and severing a lease severs its children. op 11 STATE also answers the vectors the lease can spend (r2) and its whole budget (r3); the root lease has all 252. op 18 PORTS(lease, domain, base, count): amd64 only (`unsupported` elsewhere); the lease needs MANAGE and to be held, the domain MANAGE: the domain may `in` and `out` on ports base to base + count - 1 (any other is a general-protection fault to its fault endpoint, vector 13 in the syndrome's bits 32 and up); the kernel's own ports (console UART, PM1a control, 0xCF9) `noRights`, count 0 or past 65535 `invalid`, past 16 ranges a domain `limit`; severing the lease takes its ranges from every domain on every core before it returns. op 19 NOTIFY(lease, signal, quiescing bits, clear bits): the lease (INSPECT) raises `quiescing` on the signal (RAISE) when END makes it quiescing and `clear` when it is severed; at once if it is past held already; one binding a lease, replaced by the next, signal 0 removes it; bits past 32 `invalid`
    ATH_CALL_MEM = 34,             // (op, a1..a5): op 0 RESIZE(memory, pages) -> the old size (needs RESIZE; a shrink takes the pages away from every mapping first). op 1 SUPPLY(paged memory, first page, source memory, source page, count <= 512) -> pages filled: copies the source's pages into the holes of a Paged memory (needs MANAGE on it, MAP_READ on the source); a hole in the source supplies zeros; pages already there are left alone. Ops 2 and 3 are reserved
    ATH_CALL_DEBUG = 35,           // (op, a1..a4): inspecting and stopping another domain's threads; needs INSPECT, and DEBUG to change things (domain_create and thread_create give both). op 0 THREADS(domain, cursor, out, max) -> how many, next cursor: thread ids from arena slot `cursor`. op 1 OPEN(domain, id) -> a thread handle with INSPECT and DEBUG. op 2 STOP(thread) and op 3 RESUME(thread) -> the stop count: a thread with a count is parked (one running on another core at its next entry to the kernel); never the caller's own thread. op 4 REGS_GET(thread, out, words) -> words (`busy` while it runs). op 5 REGS_SET(thread, in, words): only a parked thread (`busy`). op 6 MEM_READ(domain, address, out, words) and op 7 MEM_WRITE(domain, address, in, words) -> words: at most 32 whole words through the target's mappings that allow the access
    ATH_CALL_SCHED = 36,           // (op, a1..a3): scheduling contexts and threads. op 0 CONFIGURE(sched, w1, w2): w1 = kind | priority << 8 | quantum << 32, w2 = budget | period << 32 (ticks of 1 ms, each below 2^32; bits 16-31 of w1 zero); needs MANAGE. Threads queued or running under the context move to its new priority at once; the budget is never refilled by it (cut to a smaller new budget, kept otherwise; a context that was unlimited starts the new budget whole). op 1 INFO(sched) -> w1, w2 as CONFIGURE's, the remaining budget (signed), throttles; needs INSPECT. op 2 BIND(thread, sched): the thread is scheduled by the context from now on; the thread handle needs MANAGE, the context BIND; `invalid` for an ended thread. op 3 YIELD(): the caller gives up the rest of its slice and goes to the back of its priority's queue (it may run again at once if nothing else is ready at that priority or above); no deadline, no timer
    ATH_CALL_RANDOM = 37,          // () -> 32 random bytes in r1..r4: a ChaCha20 generator the kernel keyed at boot from the CPU's instruction (arm64 RNDR, amd64 RDSEED or RDRAND), the firmware's EFI_RNG_PROTOCOL (through the loader) and the counter, each draw at a counter of its own with a fresh hardware word as its nonce; needs nothing, always OK. With neither source the boot says the seed is weak
    ATH_CALL_DOORBELL = 38,        // (op, a1..a3): a Signal's bits for one peer, and the notice that the peer has gone (02 section 5). op 0 CREATE(signal, ring bits, gone bits) -> doorbell handle (GRANT, INSPECT, RING): needs MANAGE on the signal; ring bits nonzero, the two sets disjoint (`invalid` otherwise). op 1 RING(doorbell): raises its ring bits on its signal; needs RING; `revoked` once the signal is gone. A doorbell dies at its last handle, closed or left by a domain that ended, and its death raises its gone bits on the signal (if it is still alive), so a waiter on the signal wakes and sees the peer has gone; the maker gives the handle away and closes its own.
};

// The owner's ceiling (2026-12-17): at most 64 calls, numbers 1 to 64, none reused. A call past it needs the owner.
enum : uint32_t {
    ATH_CALL_LIMIT = 64,
};
static_assert(ATH_CALL_DOORBELL <= ATH_CALL_LIMIT, "more calls than the ABI's ceiling");

// A fault the kernel cannot fill is a call it makes on the faulting domain's fault endpoint (design 10 section 5): tag 0, 8 words (thread id,
// kind, address, pc, sp, syndrome 0, syndrome 1, flags), and bit 63 of the words value the server's ipc_recv returns set (no ipc_call can set
// it). The server's ipc_reply tag is the verdict. A fault with no endpoint to go to ends the domain.
enum : uint64_t {
    ATH_FAULT_WORDS = 8,
    ATH_FAULT_KERNEL_ORIGIN = 1ull << 63,
    ATH_FAULT_UNMAPPED = 1,        // kind: the page is missing (and no mapping fills it)
    ATH_FAULT_PERMISSION = 2,      // kind: the mapping does not allow the access
    ATH_FAULT_BUS = 3,             // kind: the page is past the end of a resizable memory, or its pager is gone or is this domain
    ATH_FAULT_NO_MEMORY = 7,       // kind: the mapping allows the access, and no frame is free for the page or for the tables that map it
    ATH_TAG_PAGE = 2,              // a Paged memory's hole, as a call on its pager (kernel origin): the thread, the page, 1, flags bit 0 write; the badge names the memory. Supply, then reply RESUME
    ATH_FAULT_WRITE = 1,           // flags bit 0
    ATH_VERDICT_RESUME = 0,        // run the instruction again
    ATH_VERDICT_RESUME_AT = 1,     // reply words: pc, [sp, [first argument register: x0, rdi]]; nothing else changes
    ATH_VERDICT_KILL_THREAD = 2,
    ATH_VERDICT_KILL_DOMAIN = 3,   // reply word 0: the exit code
    ATH_TAG_BADGE_GONE = 1,        // the tag of the kernel's notice that a badge's last handle closed
};

// Capabilities in messages (owner, 2026-12-17): a message of up to 32 words may end with up to 3 handles, each needing GRANT. The sender gives their
// count in bits 8 and 9 of the `words` argument (ipc_call, ipc_reply, ipc_reply_recv; the low byte is the word count, the handles being its last
// words). The receiver finds the new handles, in its own table, in the last words of the buffer, and the count in bits 32 and up of the words value
// the call returns (that value still counts the handles among the words). A full table fails the call with NoMemory for both sides.
// BADGE_GONE (owner, 2026-12-17): when the last handle to a badge value on an endpoint closes (a client ended or closed it), the endpoint's next
// ipc_recv returns, before any queued call, a kernel message: status OK, token 0 (nothing to reply to), tag ATH_TAG_BADGE_GONE, words with bit 63
// set and no payload, and the value as the badge. A server holds no handle to a badge it handed out, or the session never ends. At most 4096
// values are live per endpoint, held in a table that grows a page at a time (badge_mint and a handle's copy fail with NoMemory past that, or when the
// values hashed into one of its 32 pages fill its 255 entries); a notice is never dropped (its entry stays held until the server has been told,
// so a server that does not drain them stops new values at the limit). A badge is a session: per-file state is fids inside it, never a badge each.
// ipc_call, ipc_recv and ipc_reply_recv take the SHORT FRAME (owner, 2026-12-17): they may clobber the callee-saved registers
// (arm64 x19 to x29; amd64 rbx, rbp, r12 to r15), so a thread blocked in one has them undefined and debug_regs_get reports zero.
// Every other call keeps every register but the status and result registers.

// The support page (owner, 2026-12-17; design 00 section 6): one read-only page the kernel maps into every domain at ATH_SUPPORT_ADDRESS
// (the second-last page of the user window, 512 GiB - 8 KiB). Time is read here, not through a call: the clock is the CPU's own counter
// (arm64 cntvct_el0, amd64 rdtsc), `counter_hz` ticks a second, so nanoseconds = counter * 10^9 / counter_hz (128-bit product).
// Words (64-bit): 0 the ABI version, 1 the cores online, 2 counter_hz, 3 the counter kind, 4 the UTC seconds since 1970 (0: no clock) and 5 the
// counter when it was that time (so the UTC now is word 4 + (counter - word 5) / counter_hz): what firmware's clock gave the loader, until SET_UTC (Trap function
// 5) sets them; 6 their sequence, odd while the kernel writes them: a reader reads the two again if it was odd or has changed; 7 zero (reserved).
// The load words, kept by the kernel (no call): 8 the frames in all, 9 the frames free and 10 the nanoseconds they were counted at (recounted about every
// quarter second); then, from word 16, four words for each of up to 16 cores: a sequence (odd while the core writes), the nanoseconds the core has run
// threads up to `since`, `since`, and 1 if it was running a thread at `since` (0 idle). A reader gets a core's running time now as busy + (state ? now -
// since : 0), re-reading if the sequence was odd or changed; the load over an interval is two such readings' difference over the time between them.
// The rest are zero.
enum : uint64_t {
    ATH_SUPPORT_ADDRESS = 0x7fffffe000ull,
    ATH_SUPPORT_VERSION = 0,
    ATH_SUPPORT_CORES = 1,
    ATH_SUPPORT_COUNTER_HZ = 2,
    ATH_SUPPORT_COUNTER_KIND = 3,
    ATH_SUPPORT_UTC_SECONDS = 4,
    ATH_SUPPORT_UTC_COUNTER = 5,
    ATH_SUPPORT_UTC_SEQUENCE = 6,
    ATH_SUPPORT_FRAMES_TOTAL = 8,
    ATH_SUPPORT_FRAMES_FREE = 9,
    ATH_SUPPORT_FRAMES_AT = 10,
    ATH_SUPPORT_CORE_LOAD = 16,
    ATH_COUNTER_ARM_CNTVCT = 1,
    ATH_COUNTER_X86_TSC = 2,
    ATH_ABI_VERSION = 1,
};

// The system log (owner, 2026-12-18): the kernel keeps every byte its console shows in one OVERWRITE ring (the one ring format, VRNG, flags
// OVERWRITE, format word ATH_LOG_FORMAT) and gives the first program a read-only Memory holding it as that program's third start argument
// (userboot's `log`). It has no call of its own: the program maps the Memory and reads. A record is one 64-byte slot: u64 sequence (the ring's),
// u64 time in nanoseconds since the kernel's log began, as the kernel started, u16 core, u16 length of the text (at most 40), u32 kind (0: text), then the text; a record ends at a newline or when
// full. 512 slots; a reader that falls behind is told how many it missed (the ring's `dropped`). Nothing signals a reader: it polls.
enum : uint64_t {
    ATH_LOG_FORMAT = 0x4c4f4701ull,
    ATH_LOG_SLOT_SIZE = 64,
    ATH_LOG_SLOTS = 512,
    ATH_LOG_TEXT_MAX = 40,
};
