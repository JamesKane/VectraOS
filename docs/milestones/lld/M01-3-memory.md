# LLD M01-3: Memory, address spaces and pagers

Milestone: [M1](../M01-boot-kernel.md). Reviewer: Fable, because it is isolation.
Status: accepted.

## 1. Scope

Frames, memory objects, address spaces and page tables, TLB and instruction
cache, the kernel's access to user memory, faults and pagers (built in M2;
takes in M02-3). Not DMA or IOMMU (M4), except the frame pin that M4 will use.

## 2. Types and ownership

### 2.1 Physical memory

At boot the kernel builds its own tables once: the **direct map** of all RAM
BootInfo lists (free, kernel, boot image, ACPI), read-write, never executable,
never user; the kernel image with text read-execute and constants read-only, in
the direct map's view of those frames read-only too; data and BSS read-write;
MMIO the kernel uses as device, from BootInfo addresses only. Blocks are used
where a whole block has one access, 4 KiB pages elsewhere (around the image and
the stack guard pages). The direct map is never changed afterwards, so no live
block is ever split. On amd64 every kernel top-level entry is filled before the
first user root copies them, and the core-start identity mapping is removed
before the first user thread.

One `struct frame` per page (24 bytes): state (free, kernel, user, table,
reserved), order, links, a `published` bit, and one atomic word holding `pins` and `orphaned`. A buddy
allocator (orders 0 to 10) under one leaf lock, with a per-core cache of 64
single frames. A frame is zeroed when it is **allocated**. A **pinned** frame
is not freed: removal from its object is a CAS that frees it if pins are 0 and
otherwise sets orphaned; an unpin is a CAS decrement, and whoever reaches
(orphaned, 0) frees it.

### 2.2 Memory objects

    struct memory {
        struct object object;
        struct lock lock;               // rank 40
        uint32_t flags;                 // M01-1 mem_create
        uint64_t pages, max_pages, trim_from;
        struct page_tree tree;          // 4 levels of 512; slot: absent, present, busy, failed + dirty bit
        struct list mappings;           // mapping records, and cursors of walks in progress
        struct weak pager; uint64_t cookie;
        struct thread *operator;        // the thread whose thread->op is changing this memory
    };

Tree nodes are charged to the maker and allocated under the memory lock, which
the allocator and the account rank below. A memory over a fixed range the kernel
owns (the panic record) has the range's pages in its tree and neither frees nor
charges them; it is never executable, so it has no publish state.
`mem_resize`, `mem_supply`, `mem_dirty`, `mem_evict` and `mem_fail` hold
`operator` from their first step to their last (`mem_resize` while supplying
answers `BUSY`; anything else waits). It is part of `thread->op`, so ending the
thread, or holding it at a Stop, releases it. `mem_fail` holds it so that the
size it checked stays. A resize left to the reclaim queue holds it with no
thread to donate to. Output pages are pinned **before** `operator` is taken:
they may be holes of the same memory, which only a `mem_supply` of it fills.

**Waiting on a memory.** A thread that meets a busy page, or wants `operator`
while another holds it, never spins: it blocks on the memory (a wait source,
rank 40), donates to the operator thread (M01-4 §4.5), and is woken when the
page is no longer busy or the operator releases. A fault or `uaccess` then
runs again from the start. These waits, and a request's, are not cancellable
and have no deadline. Waiters are woken 32 at once and the rest from the notify
queue, so a release with many waiters is bounded. A memory that loses its last
mapping and handle with threads asleep on it wakes them first.

Eager memory (eager, uncached, contiguous) is filled at creation, 64 pages a
step; until it is whole it has no handle and is held by `thread->op`.
(Contiguous takes its one run at the first step.)

Uncached frames (arm64) are cleaned and invalidated to the point of coherency
after zeroing and before the first non-cacheable entry, and again before they
are freed; the kernel does not touch them through the direct map in between.

### 2.3 Address spaces

    struct mapping { struct node tree, of_object; uint64_t start, pages, offset; struct object *backing; uint8_t access, ceiling; };

Per domain: the mappings in an ordered tree (at most 8,192) and the root table,
under the domain lock (rank 30), which also covers the space's `closed` flag
(M01-2 §4.2).
`ceiling` is what the handle allowed at `map`. `access` is never write and
execute together.

The user window is `[0x20_0000, 0x7F_0000_0000)` on both arches. The support
page is up to 3 pages at `0x7FFFFFC000` (128 bytes and 32 per core), read-only
in every space, outside the window.

The page table is the hardware's (arm64: TTBR0, 39-bit, 3 levels; amd64: 4
levels). Entries are filled lazily by faults, except that `map` of present or
eager memory fills up to 64 pages. Every user entry is never privileged
executable (PXN); every kernel entry is UXN; AF is set at map. PAN is required
on arm64 (QEMU `cortex-a76` has it), SMAP and SMEP on amd64; NXE is set on each
core before it loads a root. Table frames are freed only at reap.

**Invariant, true whenever the domain lock is released:** each leaf entry's
access is within its mapping record's. A split or change of a record is made in
the same step as its entries. A writable entry of a paged memory implies the
page's dirty mark is set.

## 3. Interfaces

    bool pt_map(struct pt *, uint64_t va, uint64_t pa, unsigned access, unsigned type);  // false: needs a table frame
    void pt_unmap(struct pt *, uint64_t va);  void pt_protect(struct pt *, uint64_t va, unsigned access);
    bool pt_walk(const struct pt *, uint64_t va, uint64_t *pa, unsigned *access);
    void tlb_flush(struct space *, uint64_t va, uint64_t pages);  // returns when no core can use the old entry
    void code_publish(uint64_t pa);       // dc cvau; ic ivau by this address only if the i-cache is PIPT or DIC, else ic ialluis
    void sync_cores(struct space *);      // every core running it serialises before user code (an IPI on both arches)
    void cache_flush_frame(uint64_t pa);  // to the point of coherency

## 4. Behaviour

### 4.1 Fault

Under the domain lock: find the mapping; none, or access not allowed, goes to
the fault endpoint. Re-check the leaf: if it already allows the access (another
core got there, or a stale entry), flush it locally and return. Under the
memory lock: past the size is kind 3 (bus). Present: map it (paged memory:
read-only unless this is a write, which sets the dirty mark first). Absent and
anonymous: allocate, charged to the maker, insert, map; out of budget or
memory: kind 7. Busy: block (§2.2). Failed, or a hole whose pager has ended:
kind 4. A hole in paged
memory: §4.4. After writing a leaf: arm64 `dsb ishst; isb`.

Verdicts are [kernel §4.3](../../design/kernel.md); a resume address is checked
to be in the user window. A fault endpoint that ends with a fault pending is as
no endpoint. A kernel-mode fault on a user address cannot happen (§4.3).

### 4.2 Taking access away

Order: (1) change or remove the entry, (2) `tlb_flush`, (3) only then release
the frame. A step removes up to 64 pages, flushes once, then releases. Every step flushes what it
changed before it releases the domain lock.

`unmap` splits first (allocating; on failure nothing changes), then removes in
steps, record and entries together. `protect` likewise.

**Making executable** (`protect` or `map` with EXEC), per step: entries lose W
and are flushed; each present page is published; entries gain X with the
record; after the last step
`sync_cores`, with a full barrier on each such core. Pages that appear later
are published before their entry is written. One memory may be mapped writable
in one place and executable in another; code written after the executable
mapping was made needs `protect` on it again. So that shared text is published
once, a frame's `published` bit is set and honoured only while its memory has
no mapping record with W access (a count under the memory lock); otherwise the
page is published every time. A writable leaf entry being made for the frame, a
`uaccess` write, the resolution of an output pin and allocation clear it. It is
also never set or honoured while the frame is pinned (a pinned output is
written later), and publishing and setting it happen under the memory lock.

**Shrink** sets `pages` and `trim_from` under the memory lock first, so no new
entry or copy can reach the tail, then walks the mappings (a cursor node in the
list keeps its place across steps), then frees the frames. A trim left unfinished
when `thread->op` is released goes on the reclaim queue; a resize that arrives
first finishes it before anything else; a grow never exposes old contents.

### 4.3 The kernel and user memory

One module, `uaccess`: for each page, under the domain lock, find the mapping
and check the access, find or fill the frame as a fault would, and copy through
the direct map **holding the memory lock** for that page. The user's address is
never dereferenced. Contiguous, uncached and window mappings are refused.
Structures are copied once and validated from the copy.

It runs only for the current thread's domain, except `debug_read` and
`debug_write` (the target's, present pages only, else `INVALID`; a target in the
caller's own domain is the caller's space, and waits for a page as usual). Results of a
wait are copied by the waiting thread itself (M01-4 §4.2).

**Outputs that must not be lost.** Before an operation consumes anything, it
resolves every output page to a present, writable frame (marking it dirty) and
pins it; a paged hole found here requests the page and restarts with nothing
changed; budget or memory failure returns `BUDGET` or `NO_MEMORY`. After the
commit it copies through the direct map and unpins. So an operation has no
failing output copy, except as M01-1 §3.2 says for buffers checked after a
wait.

### 4.4 Pagers (M2)

A hole in paged memory with a live pager: under the memory lock, find or make
the page's **request record** (kernel-owned, charged to the maker, holding the
waiter list and the call) and block the thread on it. The page's tree slot names
the record, so it is found in constant time; the record is 32-byte aligned to
leave the slot's flag bits. A new record is a kernel call on the pager's
endpoint (tag 2, with the cookie). The request belongs to the record, not to a
thread: it is withdrawn (call gone) only when no waiter is left, which a thread
that dies asleep checks as its state is released, or when the page is cut off
by a shrink. `mem_supply` and `mem_fail` take the record out of the slot and
wake its waiters; they withdraw its call only if nobody has taken it, so a pager
that supplies and then replies is answered `OK` and nothing happens. A retry
reply wakes them to fault again; a fail reply, a token closed unanswered or
`mem_fail` marks the slot **failed** (kept until supplied, evicted or cut off by
a shrink), and faulters get kind 4. The pager endpoint ending does the same to
every queued request at once and to a taken one when its token closes, which a
pager's death does; later holes get kind 4 too. Shrink wakes
waiters past the new size (bus). A request that cannot be charged or allocated
is kind 7, or `BUDGET` or `NO_MEMORY` from `uaccess`; a failed page under
`uaccess` is `INVALID`. `mem_supply` pins each source frame under the source's
lock, copies with only the target's lock, and unpins; source and target may be
one. A source hole gives zeroes, so a supply never faults. It copies 16 pages a
step, fewer than other steps, because each is a copy with interrupts masked; a
step that runs out of budget returns the status with the pages before it filled.

A leaf entry for a paged page is writable only while the page is marked dirty
and not busy, `protect` included.

**Evict**, per chunk of 64 pages, a system call pass for each of its parts:
under the memory lock set each present, clean, unpinned page **busy** (faults, `uaccess`, supply and attach block, §2.2);
walk the mappings removing entries; `tlb_flush`; under the memory lock, a page
that became dirty or pinned goes back to present, the others are freed and
become absent.

**Dirty**, per chunk: busy as above for the marked pages, so no new writable
entry appears; walk the mappings write-protecting; flush; then under the memory
lock read and clear the marks **of the pages this call made busy**, write the
chunk's bits (the output pages were pinned first; every other page reads as
clean in this call), and leave them present. A pinned page is reported dirty and
stays so. A thread that dies mid-chunk leaves marks set and pages busy; its
`thread->op` release turns busy back to present and wakes its waiters.

### 4.5 TLB, roots and address-space ids

A core whose next thread is in another space, or that goes idle, loads the new
root (arm64: an empty TTBR0 with ASID 0 for none, then `isb`) **before** it
releases the thread it leaves, so a domain with no threads left has no core on
its root. Reap: `tlbi aside1is; dsb ish`, then free the tables, then release
the id.

On arm64 a thread's entry checks that its space's id is of the current
generation and takes a new one if not; `tlb_flush` and reap read the id after
the entry change, with a full barrier; reap skips the `tlbi` for an id of an old
generation.

arm64: invalidation is broadcast. A space gets an ASID when first run. When the
ids run out, the allocator interrupts every core; each loads the empty root,
does `tlbi vmalle1; dsb nsh` and answers; only then are ids issued again. With
8-bit ASIDs at most 254 cores are started.

amd64: no PCID. A flush interrupts every core whose current space is the one
named (all for a kernel mapping) and waits. Change the entry before raising the
request; the target flushes, then publishes that it has. A space records the
cores running it; a core joins before loading the root and leaves after loading
another, with full barriers, so a core sees the new entry or is interrupted.

Every wait here, and every spin with interrupts masked, serves incoming
requests.

## 5. Concurrency

| Race | Settled by |
|---|---|
| fault against unmap | domain lock |
| fault, uaccess against shrink | size set first, under the memory lock that covers lookup, leaf write and copy |
| evict against fault, uaccess, attach | the busy state |
| supply against shrink or evict of the source | frame pin |
| two operators of one memory | `operator` |
| flush against a core switching in | §4.5 |
| hole check against supply | both under the memory lock: no lost wake |

Domain (30) then memory (40). A walk from a memory never takes a domain lock
while holding the memory's: it takes the record at its cursor, pins the domain,
drops the memory lock, takes domain then memory, checks the record is still
linked, and does its piece. Two memory locks are never held together.

## 6. Limits

8,192 mappings per domain; a step is 64 pages; 512 pages per supply, dirty,
evict; memory of at most 2³⁶ pages; a core that does not answer a request in
5 s panics the machine.

## 7. Tests

| Invariant | Broken on purpose by |
|---|---|
| no W and X | walk every table: no entry both; no frame user-writable and kernel-executable; kernel text and constants read-only in the direct map too |
| zeroed before seen | write, free, allocate elsewhere, read; uncached on the board list |
| freed frames unreachable | host `Machine` poisons freed frames and faults on stale translations |
| flush before reuse | two cores: unmap against hammer (QEMU SMP) |
| evict, dirty, supply races | host `Machine` with scripted interleavings |
| ceiling; support page | protect above ceiling; map, unmap, protect over it |
| uaccess | kernel pointers, wrapping, unaligned, unmapped middle page |
| kill mid-operation | each restarting call, then resize and grow |
| exec publication | QEMU path test, and writing again through a writable alias before a second `protect`, and map writable, write, unmap, then `protect` and a fresh executable `map`; cache behaviour needs the board |
| waiting on busy | one core: a high-priority fault against a low-priority evict finishes; a stopped operator releases |
| budget | exhaust on a table, page, node and record; nothing leaks |
| ASID roll | host test with a tiny id space and two cores |

## 8. Findings answered

F-kernel-12, -20 to -23.

## 9. Review record

| Round | Finding | Blocking? | Answer |
|---|---|---|---|
| 1 | 1: evict frees a reachable frame | yes | busy state; entries removed; uaccess holds the memory lock |
| 1 | 2: supply source unprotected | yes | frame pins with deferred free |
| 1 | 3: ASID rollover | yes | interrupt all cores before reissue |
| 1 | 4: tables freed under a loaded root | yes | root left before the thread is released; reap order |
| 1 | 5: output copies | yes | pin output pages before commit |
| 1 | 6: restart state orphaned by kill | yes | `thread->op`; `trim_from` |
| 1 | 7: unbounded masked work | yes | eager filled in steps; chunks and cursor |
| 1 | 8: uncached not zeroed to memory | yes | cleaned and invalidated |
| 1 | 9: protect RW to RX; records against entries | yes | order stated; invariant |
| 1 | 10: request tied to first faulter | yes | request belongs to the record |
| 1 | 11: i-cache alias | no | ialluis unless PIPT or DIC; published bit |
| 1 | 12: dirty invariant | no | stated |
| 1 | 13: own paging rule | no | dropped (M01-1) |
| 1 | 14: mem_fail state | no | failed slot, kind 4 |
| 1 | 15: tree size | no | 4 levels |
| 1 | 16: support page size | no | 3 pages at 0x7FFFFFC000; kernel.md and M01-1 follow |
| 1 | 17: table frames | no | freed at reap |
| 1 | 18: spurious faults | no | re-check the leaf |
| 1 | 19: sync_cores; serving while waiting | no | stated |
| 1 | 20: arm64 protections | no | PXN, UXN, AF, PAN, NXE |
| 1 | 21: direct map at boot | no | stated |
| 1 | 22: W^X test definition | no | stated |
| 1 | 23: missing items; frame struct | no | added; 24 bytes |
| 2 | 1: busy and operator spun, livelock under fixed priority | yes | waiters block on the memory and donate to the operator; a Stop releases `thread->op` |
| 2 | 2: dirty clear wiped marks set mid-walk | yes | only pages this call made busy are read and cleared |
| 2 | 3: published bit went stale | yes | used only with no writable mapping; cleared by kernel writes |
| 2 | 4: pin and orphan not atomic | yes | one atomic word |
| 2 | 5: ids after a roll | no | stated |
| 2 | 6: flush per step | no | stated |
| 2 | 7: unfinished trim | no | queued on release |
| 2 | 8: dead pager kind | no | kind 4; kind 3 is past size only |
| 2 | 9: closed flag; M01-1 bounded list | no | moved to the space; M01-1 §6 and mem_resize aligned |
