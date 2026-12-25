// [BM] A Domain's address space (design 01 §2, 04 §3): its root in the machine's translation, and its mappings (RangeList.swift).
// A mapping is `[va, va + pages)` of a Memory object from page `offset`, with an access and a ceiling (what the mapper's right to
// the object allowed: `vm_protect` never rises above it, which is how data never becomes executable). Pages are mapped when they
// are touched (`fault`), or at once for an Eager object. No mapping is writable and executable.
//
// The record (one frame): word 0 root, 2 lock (slice 4's per-domain lock: held for one call), 3 the capability table, 4.. the list's root
// (RangeList.swift), 484.. below, 1 the CPU time of its threads that ended and 483 the most CPU time told (CpuTime.swift), 494 the pages present,
// 495 its ranges of I/O ports (IoPorts.swift). A domain holds at most `capacity` mappings.
// Every mapping holds one reference on its object's index header.

enum Domain {
    static let pageBytes: UInt64 = 4096
    static var firstMappable: UInt64 { Crucible.userBase }       // the lowest granules stay unmapped (04 §3); the machine says where user space starts
    static var capacity: UInt64 { MappingList.capacity }
    // Lifecycle words: state (`state`), exit code, live threads, own arena index + 1, parent index + 1 (from
    // the domain's reap on, the next domain in the same reap's line instead).
    private static let wState: UInt64 = 484, wExitCode: UInt64 = 485, wLive: UInt64 = 486, wSelf: UInt64 = 487, wParent: UInt64 = 488
    /// What the domain may do beyond its capabilities (bits a parent can only pass on if it has them): 1 LOG.
    static let authorityLog: UInt64 = 1
    static let authorityMintExec: UInt64 = 2
    static let authorityHardware: UInt64 = 4
    private static let wAuthority: UInt64 = 489
    static func authority(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wAuthority * 8) }
    static func setAuthority(_ rec: UInt64, _ v: UInt64) { Crucible.writeWord(rec + wAuthority * 8, v) }
    /// The fault binding (words 490 to 492; index+1 so zero is none): the endpoint index, its generation, the badge the server sees. Weak: no reference.
    /// Three words, so read and written under the domain's lock: another domain may bind anew while a thread of this one faults.
    static func faultBinding(_ rec: UInt64) -> (index: UInt64, generation: UInt64, badge: UInt64)? {
        lock(rec); defer { unlock(rec) }
        let i = Crucible.readWord(rec + 490 * 8)
        return i == 0 ? nil : (i - 1, Crucible.readWord(rec + 491 * 8), Crucible.readWord(rec + 492 * 8))
    }
    static func setFaultBinding(_ rec: UInt64, index: UInt64, generation: UInt64, badge: UInt64) {
        lock(rec); defer { unlock(rec) }
        Crucible.writeWord(rec + 491 * 8, generation); Crucible.writeWord(rec + 492 * 8, badge); Crucible.writeWord(rec + 490 * 8, index + 1)
    }
    static func clearFaultBinding(_ rec: UInt64) { lock(rec); defer { unlock(rec) }; Crucible.writeWord(rec + 490 * 8, 0) }
    /// The lock of the Domain's watcher entries (word 493; the entries are words 496 to 511): held while a watcher is added, dropped or told.
    static func lockWatchers(_ rec: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(rec + 493 * 8)) }
    static func unlockWatchers(_ rec: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(rec + 493 * 8)) }
    /// The pages of memory in the domain's tables now (word 494, written under its lock): a page counts once for each place it is mapped at, here and in
    /// every other domain that maps it. A window's pages aren't memory, and the support page is in every domain; neither is counted.
    static func pagesPresent(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + 494 * 8) }
    private static func countPages(_ rec: UInt64, _ change: UInt64) { Crucible.writeWord(rec + 494 * 8, pagesPresent(rec) &+ change) }
    /// The CPU time its threads have had. The walk is over every thread there is, with no lock held (ArenaSizes.swift).
    static func cpuTime(_ rec: UInt64) -> UInt64 { CpuTime<TimeWords>.total(rec) { each in eachThread(rec, each) } }
    /// 0 live; 1 dying: killed, a thread may be left; 2: a reap has claimed it, and it maps and makes nothing any more; 3 dead: the reap is done
    /// with it. It only grows. A program is told less (`toldState`): until the reap is done the domain is dying.
    static func state(_ rec: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(rec + wState * 8), .seqCst) }
    static func toldState(_ rec: UInt64) -> UInt64 { let s = state(rec); return s < 2 ? s : s - 1 }
    static func setState(_ rec: UInt64, _ v: UInt64) { Crucible.writeWord(rec + wState * 8, v) }
    static func exitCode(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wExitCode * 8) }
    static func setExitCode(_ rec: UInt64, _ v: UInt64) { Crucible.writeWord(rec + wExitCode * 8, v) }
    static func liveThreads(_ rec: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(rec + wLive * 8), .seqCst) }
    static func selfIndex(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wSelf * 8) }
    static func parent(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wParent * 8) }
    /// Says which arena slot holds the record (what the domain makes is owned by it) and which domain made it. From here the domain's life
    /// holds that slot (`Arena.hold`), which its reap gives up as its last step: the slot can end earlier (its maker's sweep destroys it while a thread
    /// of it still runs, or while another core is in the middle of its reap), but its record is freed, and its index used again, only after.
    static func setIdentity(_ rec: UInt64, index: UInt64, parent: UInt64) {
        let base = Kernel.arena(.domain)
        guard let g = Arena.liveGeneration(base, index), Arena.hold(base, index, generation: g) else { return }     // just allocated: it is alive
        Crucible.writeWord(rec + wSelf * 8, index + 1); Crucible.writeWord(rec + wParent * 8, parent)
        CapTable.setOwner(capTable(rec), index + 1)
    }
    /// Which life of its slot a running domain is, and never 0: `owner` is its arena index + 1, which a later domain can have too (0, a domain with no
    /// identity, answers 0). With the index it names one domain for good.
    static func life(owner: UInt64) -> UInt64 { owner == 0 ? 0 : Arena.incarnation(Kernel.arena(.domain), owner - 1) + 1 }

    /// Counted sequentially consistent, against the state: thread_create counts the thread in and then reads the state, domain_kill marks
    /// the state and then reads the count, so a thread made while the domain is being killed is seen by one of them (Syscall.threadCreate).
    static func threadAdded(_ rec: UInt64) { DomainEnd<EndWords>.threadAdded(rec) }
    /// A thread of the domain has ended: `true` if it was the last and the domain is dying (the caller reaps it).
    static func threadEnded(_ rec: UInt64) -> Bool { DomainEnd<EndWords>.threadEnded(rec) }
    /// The record's two words, for DomainEnd.swift.
    private enum EndWords: DomainEndWorld {
        static func count(_ rec: UInt64, _ delta: UInt64) -> UInt64 { unsafe NativeWorld.fetchAdd(Crucible.pointer(rec + wLive * 8), delta, .seqCst) }
        static func threads(_ rec: UInt64) -> UInt64 { Domain.liveThreads(rec) }
        static func state(_ rec: UInt64) -> UInt64 { Domain.state(rec) }
        static func exchangeState(_ rec: UInt64, _ v: UInt64) -> UInt64 { unsafe NativeWorld.exchange(Crucible.pointer(rec + wState * 8), v, .seqCst) }
        static func raiseState(_ rec: UInt64, _ v: UInt64) -> UInt64 { unsafe NativeWorld.fetchMax(Crucible.pointer(rec + wState * 8), v, .seqCst) }
    }
    private static let wRoot: UInt64 = 0, wLock: UInt64 = 2, wTable: UInt64 = 3

    // MARK: lifetime

    /// A new domain: a record frame and an empty address space. Returns the record's address.
    static func create() -> UInt64? {
        guard let rec = FrameTable.alloc() else { return nil }
        guard let table = FrameTable.alloc() else { FrameTable.free(rec); return nil }        // the table's root; its other chunks come as it fills
        CapTable.format(root: table)
        guard let root = Crucible.newRoot(tableFrame: { FrameTable.alloc() }) else { FrameTable.free(table); FrameTable.free(rec); return nil }
        Crucible.writeWord(rec + wTable * 8, table)
        MappingList.format(list(rec))
        var z: UInt64 = 493
        while z < 512 { Crucible.writeWord(rec + z * 8, 0); z += 1 }                          // the watcher lock and entries, the pages counted, the port ranges
        Crucible.writeWord(rec + wRoot * 8, root); Crucible.writeWord(rec + wLock * 8, 0); Crucible.writeWord(rec + 8, 0); Crucible.writeWord(rec + 483 * 8, 0)
        SupportPage.map(into: root)
        return rec
    }

    static func root(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wRoot * 8) }
    /// The domain's capability table (its root frame; CapTable adds the rest).
    static func capTable(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wTable * 8) }
    static func mappingCount(_ rec: UInt64) -> UInt64 { MappingList.count(list(rec)) }

    /// domain_kill: marks the domain dying, ends its threads (each ends at its next entry to the kernel, or is discarded when picked) and,
    /// when the last one has ended, reaps it.
    static func kill(_ rec: UInt64, code: UInt64) {
        if mark(rec, code: code) {
            reap(rec)
            reactivateRunning()
        }
    }

    /// The kill without the reap: `true` if that is now the caller's to do, no thread being left. The killer counts itself in as a thread of
    /// the domain while it works, so no other core reaps the domain under it (nor before a second killer's mark, which would undo the reap's).
    private static func mark(_ rec: UInt64, code: UInt64) -> Bool {
        DomainEnd<EndWords>.mark(rec) { threads in                           // one killer; a domain already dying or reaped stays so
            setExitCode(rec, code)
            if threads { endThreads(rec) }
        }
    }

    private static func endThreads(_ rec: UInt64) { eachThread(rec) { Threads.kill($0) } }

    private static func eachThread(_ rec: UInt64, _ body: (UInt64) -> Void) {
        let base = Kernel.arena(.thread)
        var next = Arena.next(base, 0)
        while let i = next {                                     // each thread pinned while it is looked at: another core may end it meanwhile
            if Arena.pinPresent(base, i) {
                let t = Arena.data(base, i)
                if Thread.domain(t) == rec { body(t) }
                Arena.unpin(base, i)
            }
            next = Arena.next(base, i + 1)
        }
    }

    /// A reap runs on the boot address space; the thread running on this core, which is returning to user mode, goes back to its own.
    static func reactivateRunning() {
        let running = Scheduler.current(Crucible.currentCore)
        if running != 0, state(Thread.domain(running)) < 2 { Crucible.activate(Domain.root(Thread.domain(running))); Crucible.loadPorts(IoPorts.slot(Thread.domain(running))) }
    }

    /// The domain has no thread left (or a test ends it): its address space goes, its capabilities close, what it made is destroyed. The record
    /// and the table stay until the arena object ends (`release`), for the handles that still name them, and until this is done: the state is 2
    /// from the first step (nothing maps into it any more), so the life's hold, not the state, is what keeps the record. It is 3, dead for who
    /// asks or watches, only once all that is given back. The caller does not touch `rec` afterwards unless it holds a pin of its own.
    ///
    /// The domains it made end with it, and theirs with them, however deep: those that have no thread left join a line, linked through their own
    /// records (each kept by its life's hold), which is worked off here one after another, so depth costs no stack. A domain is over, for those
    /// who watch it, after every domain it made that went with it: the ends come in the reverse order.
    static func reap(_ rec: UInt64) {
        guard claimReap(rec) else { return }
        Crucible.activateBoot()
        let outer = Watchdog.reaping(rec)                                                       // a core that ends a domain takes no tick: it says it goes on
        var line = Line(first: rec, last: rec), done: UInt64 = 0
        setNextReaped(rec, 0)
        while line.first != 0 {
            let d = line.first
            line.first = nextReaped(d)
            if line.first == 0 { line.last = 0 }
            Watchdog.reaping(d)
            takeDown(d, &line)
            setNextReaped(d, done); done = d
        }
        while done != 0 { let d = done; done = nextReaped(d); Watchdog.reaping(d); finish(d) } // `d` may be gone after it
        Watchdog.reaping(outer)
    }

    /// The domains one reap still has to take down, first to last.
    struct Line { var first: UInt64 = 0, last: UInt64 = 0 }
    private static func nextReaped(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wParent * 8) }
    private static func setNextReaped(_ rec: UInt64, _ v: UInt64) { Crucible.writeWord(rec + wParent * 8, v) }
    private static func join(_ line: inout Line, _ rec: UInt64) {
        setNextReaped(rec, 0)
        if line.last == 0 { line.first = rec } else { setNextReaped(line.last, rec) }
        line.last = rec
    }

    /// One reap a domain.
    private static func claimReap(_ rec: UInt64) -> Bool {
        // Sequentially consistent, a store before a load: `endUnheld` below reads the handle count after it, while the closing of the last handle
        // takes the count down and then reads the state (`Arena.releaseLiving`). Either could otherwise miss the other, and the slot stay for good.
        DomainEnd<EndWords>.claim(rec)
    }

    private static func finish(_ rec: UInt64) {
        let me = selfIndex(rec)
        lockWatchers(rec)                                                       // the state and the post in one hold: a watch that begins sees the one or gets the other
        unsafe NativeWorld.store(Crucible.pointer(rec + wState * 8), 3, .seqCst)
        let told = WaitSets.post(rec, from: 496, bits: 1)
        unlockWatchers(rec); WaitSets.told(told)
        if me != 0, CapTable.counting(capTable(rec)) { Arena.endUnheld(Kernel.arena(.domain), me - 1, data: rec) }    // if nobody can name it, its slot goes too
        if me != 0 { Arena.endHold(Kernel.arena(.domain), me - 1, data: rec) }                // the life's (`setIdentity`): the record may go here
    }

    private static func takeDown(_ rec: UInt64, _ line: inout Line) {
        lock(rec)                                                            // under its lock: a window's end on another core severs its mappings
        while mappingCount(rec) > 0 {                                        // nothing is mapped any more (`map` reads the state), so what goes stays gone
            unlock(rec)
            var all = Cut(low: 0, top: 0, at: firstMappable, end: Crucible.userLimit)
            unmapAll(rec, &all)
            lock(rec)
        }
        let old = root(rec)
        Crucible.writeWord(rec + wRoot * 8, 0)                               // no `withPage` on another core walks the tables from here
        unlock(rec)
        IoPorts.endDomain(rec)
        Crucible.destroyRoot(old, release: { FrameTable.free($0); Watchdog.step() })
        let table = capTable(rec)
        CapTable.shut(table)
        var s: UInt64 = 0
        while s < CapTable.bumped(table) {
            if let (h, e) = CapTable.entryAt(table, s) {
                if e.kind == .replyToken { Ipc.abandon(e) }                                  // the client of an unanswered call is told
                _ = CapTable.close(table, h)
                Watchdog.step()
            }
            s += 1
        }
        let me = selfIndex(rec)
        if me != 0, CapTable.bumped(table) > 0 { destroyOwned(me, &line) }    // what it made it had a handle to: without one, ever, it made nothing
    }

    private static func destroyOwned(_ me: UInt64, _ line: inout Line) {
        // Not an array: whether the compiler drops its storage's release, which the kernel has no runtime for, depends on what is inlined here.
        let kinds: InlineArray<13, Kind> = [.domain, .thread, .waitSet, .line, .stream, .trap, .window, .lease, .doorbell, .signal, .endpoint, .schedContext, .memory]
        for n in kinds.indices {
            let k = kinds[n], base = Kernel.arena(k)
            var next = Arena.next(base, 0)
            while let i = next { destroyIfOwned(k, base, i, by: me, &line); next = Arena.next(base, i + 1) }
            Watchdog.step()
        }
    }

    /// One slot of a reap's sweep: the object ends if it is alive and domain `me` made it, unless its kind dies at its last reference
    /// (`CapTable.counts`) and another domain, or the kernel, still holds one: the reap closed this domain's own handles first, so a count left
    /// is someone else's, and that object ends at their last close instead (design 01 section 5). One nobody counts (made by the kernel for the
    /// domain, or in a table that does not count) ends here. By the generation seen alive: another core may end the object meanwhile (its last
    /// handle closed in another domain), and a second part 1 of one death would run part 2 again on the freed slot (`Arena.destroy`). A
    /// domain's record is read under a pin; its own reap, if that falls to us, waits its turn in `line`.
    static func destroyIfOwned(_ k: Kind, _ base: UInt64, _ i: UInt64, by me: UInt64, _ line: inout Line) {
        guard let g = Arena.liveGeneration(base, i), Arena.owner(base, i) == me else { return }
        if CapTable.countedKind(k), Arena.handles(base, i) != 0 { return }
        Watchdog.step()
        if k == .window || k == .lease { Hardware.endHeld(k, Kernel.arena, i, generation: g); return }        // their device mappings go too
        guard k == .domain else { Arena.destroy(base, i, generation: g); return }
        guard case .pinned = Arena.pin(base, i, generation: g) else { return }
        let rec = Arena.data(base, i)
        if mark(rec, code: Kernel.killedExit), claimReap(rec) { join(&line, rec) }
        Arena.destroy(base, i, generation: g)
        Arena.unpin(base, i)
    }

    /// Part 2 of the domain object's destroy: the record and the table go. It comes after the reap, whose end drops the life's hold; a domain
    /// that has no such hold (a test's, never given its identity) and was not reaped is left.
    static func release(_ rec: UInt64) {
        lockWatchers(rec); let told = WaitSets.sourceEnds(rec, from: 496); unlockWatchers(rec); WaitSets.told(told)
        guard state(rec) >= 2 else { return }
        freeRecord(rec)
    }

    private static func freeRecord(_ rec: UInt64) {
        let table = capTable(rec)
        CapTable.releaseChunks(table)
        FrameTable.free(table)
        MappingList.free(list(rec))
        IoPorts.freeDomain(rec)
        FrameTable.free(rec)
    }

    /// Unmaps everything, gives the objects' references back, frees the tables and the record.
    static func destroy(_ rec: UInt64) {
        while let m = MappingList.entry(list(rec), 0) { _ = unmapLocked(rec, va: m.va, pages: m.pages) }
        Crucible.destroyRoot(root(rec), release: { FrameTable.free($0) })
        freeRecord(rec)
    }

    // MARK: the list

    struct Mapping { var va: UInt64; var pages: UInt64; var access: Access; var ceiling: Access; var header: UInt32; var offset: UInt64
        /// A device mapping's lease (its arena index + 1) in the low half and its window (index + 1) in the high half; 0 for any other.
        var lease: UInt64 = 0
        var end: UInt64 { va + pages * Domain.pageBytes } }

    /// The list of them (RangeList.swift): its root in the record.
    static func list(_ rec: UInt64) -> UInt64 { rec + 4 * 8 }

    /// The mapping holding `va`, if any.
    static func find(_ rec: UInt64, _ va: UInt64) -> (at: MappingList.Place, mapping: Mapping)? {
        guard let p = MappingList.find(list(rec), va) else { return nil }
        return (p, MappingList[list(rec), p])
    }

    private static func overlaps(_ rec: UInt64, _ a: UInt64, _ b: UInt64) -> Bool {
        guard let p = MappingList.from(list(rec), a) else { return false }
        return MappingList[list(rec), p].va < b
    }

    /// Where a mapping of `pages` pages goes: at `hint` (`invalid` if something is there), or at the lowest free run if that is 0. The one place an
    /// address is chosen. So it alone knows of the support page, which is in every domain's tables and in no list (SupportPage.swift): what is not
    /// mapped over it can't be unmapped or protected either, and the kernel's own frame there never takes a mapping's access. The run is
    /// looked for below that page only: above it is a single page, which a hint may still name.
    private static func place(_ rec: UInt64, pages: UInt64, hint: UInt64) -> (Status, UInt64) {
        let bytes = pages * pageBytes, taken = SupportPage.address
        guard hint == 0 else {
            guard inUserSpace(hint, pages), !overlaps(rec, hint, hint + bytes), hint >= taken + pageBytes || hint + bytes <= taken else { return (.invalid, 0) }
            return (.ok, hint)
        }
        guard let at = MappingList.gap(list(rec), bytes: bytes, from: firstMappable, to: taken), at + bytes <= taken else { return (.noMemory, 0) }
        return (.ok, at)
    }

    /// Whether `pages` pages (at least one) from `va` are whole pages of user space. The caller's numbers can be anything, so nothing is added or
    /// multiplied before it is known to fit.
    private static func inUserSpace(_ va: UInt64, _ pages: UInt64) -> Bool {
        va & (pageBytes - 1) == 0 && pages > 0 && va >= firstMappable && va < Crucible.userLimit && pages <= (Crucible.userLimit - va) / pageBytes
    }

    // MARK: vm_map, vm_unmap, vm_protect

    // Each call takes the domain's lock (word 2, 07 section 5.3 step 1) for a step and gives it back; one over a range takes it again for each piece ("walks", below). The lock is a leaf over the
    // frame table's and the page index's: nothing here waits on another object.
    private static func lock(_ rec: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(rec + wLock * 8)) }
    private static func unlock(_ rec: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(rec + wLock * 8)) }

    static func map(_ rec: UInt64, header: UInt32, objectPages: UInt64, offset: UInt64, pages: UInt64, hint: UInt64,
                    access: Access, ceiling: Access, eager: Bool) -> (Status, UInt64) {
        lock(rec); defer { unlock(rec) }
        guard state(rec) < 2 else { return (.revoked, 0) }                  // reaped, or being reaped: its mappings go once and its root with them
        return mapLocked(rec, header: header, objectPages: objectPages, offset: offset, pages: pages, hint: hint, access: access, ceiling: ceiling, eager: eager)
    }
    static func unmap(_ rec: UInt64, va: UInt64, pages: UInt64) -> Status {
        guard inUserSpace(va, pages) else { return .invalid }
        lock(rec)
        guard var c = cut(rec, va, va + pages * pageBytes) else { unlock(rec); return .noMemory }      // refused before anything changes
        let gone = unmapSome(rec, &c)
        unlock(rec)
        if let gone { MemoryObject.release(gone) }
        unmapAll(rec, &c)
        return .ok
    }
    static func protect(_ rec: UInt64, va: UInt64, pages: UInt64, access: Access) -> Status {
        lock(rec)
        let st = protectLocked(rec, va: va, pages: pages, access: access)
        unlock(rec)
        guard st == .ok else { return st }
        var at = va
        while at < va + pages * pageBytes { lock(rec); at = refresh(rec, from: at, to: va + pages * pageBytes); unlock(rec) }
        return .ok
    }
    static func fault(_ rec: UInt64, _ va: UInt64, want: Access) -> Bool { lock(rec); defer { unlock(rec) }; return faultLocked(rec, va, want: want) }

    /// Maps `pages` pages of an object (`header`, of `objectPages` pages) from page `offset`. `hint` 0: the lowest free address.
    /// `ceiling` is what the mapper's rights to the object allow; `access` must be inside it and never write and execute.
    static func mapLocked(_ rec: UInt64, header: UInt32, objectPages: UInt64, offset: UInt64, pages: UInt64, hint: UInt64,
                    access: Access, ceiling: Access, eager: Bool) -> (Status, UInt64) {
        guard pages > 0, offset <= objectPages, pages <= objectPages - offset, access.bits & ~ceiling.bits == 0 else { return (.invalid, 0) }
        guard !access.isWX else { return (.noRights, 0) }
        guard access.bits != 0 else { return (.invalid, 0) }
        guard pages <= (Crucible.userLimit - firstMappable) / pageBytes else { return (.invalid, 0) }
        guard hint & (pageBytes - 1) == 0 else { return (.invalid, 0) }
        guard MappingList.reserve(list(rec), 1) else { return (.noMemory, 0) }
        let (placed, at) = place(rec, pages: pages, hint: hint)
        guard placed == .ok else { return (placed, 0) }
        let m = Mapping(va: at, pages: pages, access: access, ceiling: ceiling, header: header, offset: offset)
        MemoryObject.hold(header)
        MappingList.insert(list(rec), m)
        if eager {
            var p: UInt64 = 0
            while p < pages {
                if !faultLocked(rec, at + p * pageBytes, want: Access(bits: 0)) { _ = unmapLocked(rec, va: at, pages: pages); return (.noMemory, 0) }
                p += 1
            }
        }
        return (.ok, at)
    }

    /// Maps `pages` pages of a window (physical pages from `firstPage`, `objectPages` of them) from page `offset`, with the window's memory type: present when
    /// touched, no object held, no frame counted. `held`, asked under the lock, says the window and its lease have not ended: their end is stored before
    /// its walk takes this lock (`severDevice`), so the walk finds the mapping or the mapping is refused.
    static func mapDevice(_ rec: UInt64, firstPage: UInt64, objectPages: UInt64, offset: UInt64, pages: UInt64, hint: UInt64,
                          access: Access, ceiling: Access, type: UInt64 = 0, lease: UInt64 = 0, window: UInt64 = 0,
                          whileHeld held: () -> Bool = { true }) -> (Status, UInt64) {
        lock(rec); defer { unlock(rec) }
        guard state(rec) < 2, held() else { return (.revoked, 0) }                  // as `map`
        guard pages > 0, offset <= objectPages, pages <= objectPages - offset, access.bits & ~ceiling.bits == 0, access.bits != 0, !access.isWX else { return (.invalid, 0) }
        guard pages <= (Crucible.userLimit - firstMappable) / pageBytes, hint & (pageBytes - 1) == 0, MappingList.reserve(list(rec), 1) else { return (.invalid, 0) }
        let (placed, at) = place(rec, pages: pages, hint: hint)
        guard placed == .ok else { return (placed, 0) }
        MappingList.insert(list(rec), Mapping(va: at, pages: pages, access: Access(bits: access.bits | Access.window(type: type).bits), ceiling: Access(bits: ceiling.bits | Access.window(type: type).bits),
                                        header: 0, offset: firstPage + offset, lease: lease & 0xffff_ffff | window << 32))
        return (.ok, at)
    }

    // MARK: walks of a range
    // A caller chooses how long a range is and what lies in it, so a walk of one looks only at what the machine's tables have (`Crucible.hole`), and
    // gives the domain's lock back after so much work (`Hold`), to find its place again by ADDRESS: the list of mappings may be another one by then.
    // Whenever the lock is free the list and the tables agree: a piece whose pages are gone is out of its mapping's record in the same hold. So in
    // a gap a touch, a copy or a map meets each address either as it was before the call or as it is after it: in the part done nothing is
    // mapped, and it can be mapped anew, which the walk, past it, leaves alone; the part to come is still the old mapping, whose pages come
    // when touched and go when the walk gets there. (docs/kernel/rules.md: work under a spin lock.)

    /// What one hold of the lock may do: `pages` changed (every core drops them, `Crucible.settle`), and so many `looks` at the tables or the list.
    struct Hold { var pages = 64, looks = 2048; var left: Bool { pages > 0 && looks > 0 } }

    /// Takes `m`'s pages in `[lo, hi)` out, from the bottom (from the top if `down`), while the hold lasts: the machine unmaps each, every core
    /// drops their translations, once for them all, and only then does each frame's mapping count drop. Where it stopped: everything passed has no
    /// page. No other core is asked for a domain whose reap has begun: its threads have ended, each core left its address space before it counted
    /// its thread out (`Scheduler.leave`), and leaving dropped the translations (amd64 keeps none across a root; arm64's `unmap` reaches every core).
    private static func clear(_ rec: UInt64, _ m: Mapping, from lo: UInt64, to hi: UInt64, down: Bool, _ h: inout Hold) -> UInt64 {
        var v = down ? hi : lo, frames = InlineArray<64, UInt32>(repeating: 0), n = 0, gone = false      // as many as a hold has pages
        while down ? v > lo : v < hi, h.left {
            let at = down ? v - pageBytes : v, gap = Crucible.hole(root(rec), at)
            h.looks -= 1
            if gap == 0 {
                if let pa = Crucible.unmap(root(rec), at) {
                    gone = true
                    if !m.access.isDevice { frames[n] = UInt32(truncatingIfNeeded: pa >> 12); n += 1 }
                }
                h.pages -= 1
            }
            let step = max(gap, pageBytes), start = at & ~(step - 1)
            v = down ? start : start + step
        }
        if gone, state(rec) < 2 { Crucible.settle() }
        countPages(rec, 0 &- UInt64(n))
        while n > 0 { n -= 1; CoreFrames.dropMapRef(frames[n]) }
        return down ? max(v, lo) : min(v, hi)
    }

    /// The memory in the domain's tables from address `from` on, as far as one hold goes: the pages that no other entry of any table names, and the bytes
    /// that are its share, a page's divided by the entries that name it (`CoreFrames.mapRefs`). `next` is where to go on, always past `from`, or 0
    /// when nothing is left. Another domain's entry goes before its count does, so for a moment a page can seem shared by one more than there are.
    static func shares(_ rec: UInt64, from: UInt64) -> (next: UInt64, own: UInt64, bytes: UInt64) {
        lock(rec); defer { unlock(rec) }
        var h = Hold(), at = from, own: UInt64 = 0, bytes: UInt64 = 0
        while h.left {
            guard root(rec) != 0, let m = nearest(rec, at, Crucible.userLimit, &h, where: { !$0.access.isDevice })?.mapping else { return (0, own, bytes) }
            at = max(at, m.va)
            while at < m.end, h.left {
                let gap = Crucible.hole(root(rec), at)
                h.looks -= 1
                if gap == 0, let t = Crucible.translate(root(rec), at) {
                    let refs = max(1, CoreFrames.mapRefs(UInt32(truncatingIfNeeded: t.pa >> 12)))
                    if refs == 1 { own += 1 }
                    bytes += pageBytes / refs
                    h.pages -= 1
                }
                let step = max(gap, pageBytes)
                at = min((at & ~(step - 1)) + step, m.end)
            }
        }
        return (at < Crucible.userLimit ? at : 0, own, bytes)
    }

    /// The mapping lowest in `[a, b)` (the highest if `last`) of those `wanted`; of a device's alone, looked for only where there are some, if `device`.
    /// One look goes through the list at most once.
    private static func nearest(_ rec: UInt64, _ a: UInt64, _ b: UInt64, last: Bool = false, device: Bool = false, _ h: inout Hold,
                                where wanted: (Mapping) -> Bool = { _ in true }) -> (at: MappingList.Place, mapping: Mapping)? {
        h.looks -= 1
        if last {
            guard let p = MappingList.below(list(rec), b) else { return nil }
            let m = MappingList[list(rec), p]
            return m.end > a ? (p, m) : nil
        }
        var p = MappingList.from(list(rec), a)
        while let at = p {
            let m = MappingList[list(rec), at]
            guard m.va < b else { return nil }
            if wanted(m) { return (at, m) }
            h.looks -= 1
            p = MappingList.after(list(rec), at, marked: device)
        }
        return nil
    }

    /// Cuts `[lo, hi)`, whose pages are gone, out of the mapping at `p` (which is `m`). The caller made room if both ends stay. An object whose
    /// last piece this was is returned: its reference goes once the lock is free (its end may free many pages).
    private static func carve(_ rec: UInt64, _ p: MappingList.Place, _ m: Mapping, _ lo: UInt64, _ hi: UInt64) -> UInt32? {
        guard lo < hi else { return nil }
        var r = m; r.va = hi; r.pages = (m.end - hi) / pageBytes; r.offset = m.offset + (hi - m.va) / pageBytes
        if lo > m.va {
            var l = m; l.pages = (lo - m.va) / pageBytes
            MappingList.replace(list(rec), p, l)
            if hi < m.end { if !m.access.isDevice { MemoryObject.hold(m.header) }; MappingList.insert(list(rec), r) }
        } else if hi < m.end { MappingList.replace(list(rec), p, r) } else { MappingList.remove(list(rec), p); return m.access.isDevice ? nil : m.header }
        return nil
    }

    /// What is left of an unmap. `[at, end)` goes from the bottom up. `[low, top)` is there when the range began inside a mapping and reached
    /// past its end: that mapping's tail goes first, from the top down. Either way one end of a mapping moves, and no slot is needed for a while.
    struct Cut { var low: UInt64, top: UInt64, at: UInt64, end: UInt64; var done: Bool { low >= top && at >= end } }

    /// The unmap of `[a, b)`, and why it cannot be: a mapping that strictly contains the range splits in two, and that needs a slot.
    static func cut(_ rec: UInt64, _ a: UInt64, _ b: UInt64) -> Cut? {
        guard let f = find(rec, a), f.mapping.va < a else { return Cut(low: a, top: a, at: a, end: b) }
        if b < f.mapping.end { return MappingList.reserve(list(rec), 1) ? Cut(low: a, top: a, at: a, end: b) : nil }
        return Cut(low: a, top: f.mapping.end, at: f.mapping.end, end: b)
    }

    /// One hold's worth of an unmap (the lock held): an object to release once it is free, if one lost its last piece. A mapping that holds both
    /// ends of what is left can only have come during the call (`cut` saw to the one there was): with no slot to split it, it stays, as one
    /// made after the unmap.
    static func unmapSome(_ rec: UInt64, _ c: inout Cut) -> UInt32? {
        var h = Hold()
        while !c.done, h.left {
            let down = c.low < c.top
            let a = down ? c.low : c.at, b = down ? c.top : c.end
            guard let f = nearest(rec, a, b, last: down, &h) else { if down { c.top = c.low } else { c.at = c.end }; continue }
            let m = f.mapping, lo = max(a, m.va), hi = min(b, m.end)
            if (down ? hi < m.end : lo > m.va), !MappingList.reserve(list(rec), 1) { if down { c.top = lo } else { c.at = hi }; continue }
            let v = clear(rec, m, from: lo, to: hi, down: down, &h)
            let gone = down ? carve(rec, f.at, m, v, hi) : carve(rec, f.at, m, lo, v)
            if down { c.top = v } else { c.at = v }
            if let gone { return gone }
        }
        return nil
    }

    /// Unmaps the range, the lock free on entry and between the holds.
    private static func unmapAll(_ rec: UInt64, _ c: inout Cut) {
        while !c.done {
            lock(rec)
            let gone = unmapSome(rec, &c)
            unlock(rec)
            Watchdog.step()
            if let gone { MemoryObject.release(gone) }
        }
    }

    /// vm_unmap: the part of every mapping inside `[va, va + pages)` goes. Holes are not an error.
    static func unmap(_ rec: UInt64, va: UInt64, length: UInt64) -> Status {
        guard length & (pageBytes - 1) == 0, length > 0 else { return .invalid }
        return unmap(rec, va: va, pages: length / pageBytes)
    }
    static func protect(_ rec: UInt64, va: UInt64, length: UInt64, prot: UInt64) -> Status {
        guard length & (pageBytes - 1) == 0, length > 0, let a = Syscall.access(prot) else { return .invalid }
        return protect(rec, va: va, pages: length / pageBytes, access: a)
    }

    /// The same in one hold of the lock the caller has: for a map that takes back what it just made, and a domain nobody else can see.
    static func unmapLocked(_ rec: UInt64, va: UInt64, pages: UInt64) -> Status {
        guard inUserSpace(va, pages) else { return .invalid }
        guard var c = cut(rec, va, va + pages * pageBytes) else { return .noMemory }
        while !c.done { if let gone = unmapSome(rec, &c) { MemoryObject.release(gone) } }
        return .ok
    }

    /// vm_protect: `[va, va + pages)` must be mapped throughout; its access becomes `access`, inside each mapping's ceiling and never
    /// write and execute together. The mappings change here, in one hold; the pages already there follow (`refresh`), the rest take it when touched.
    static func protectLocked(_ rec: UInt64, va: UInt64, pages: UInt64, access: Access) -> Status {
        guard inUserSpace(va, pages) else { return .invalid }
        guard !access.isWX else { return .noRights }
        guard access.bits != 0 else { return .invalid }
        let a = va, b = va + pages * pageBytes
        var v = a                                                      // mapped throughout, and inside every ceiling, before any change
        while v < b {
            guard let f = find(rec, v) else { return .invalid }
            if access.bits & ~f.mapping.ceiling.bits != 0 { return .noRights }
            v = min(b, f.mapping.end)
        }
        // Pieces: a mapping cut by the range becomes up to three, each holding the object. A full list refuses before it changes.
        let first = find(rec, a)!.mapping.va < a, last = find(rec, b - pageBytes)!.mapping.end > b
        guard MappingList.reserve(list(rec), (first ? 1 : 0) + (last ? 1 : 0)) else { return .noMemory }
        if first { split(rec, a) }
        if last { split(rec, b) }
        var p = MappingList.find(list(rec), a)
        while let at = p, MappingList[list(rec), at].va < b {
            var m = MappingList[list(rec), at]
            m.access = Access(bits: access.bits | m.access.bits & ~7)                               // its memory type stays
            MappingList.update(list(rec), at, m)
            p = MappingList.after(list(rec), at)
        }
        return .ok
    }

    /// The mapping that has `v` inside it becomes two that meet there; the caller reserved the slot.
    private static func split(_ rec: UInt64, _ v: UInt64) {
        guard let f = find(rec, v), f.mapping.va < v else { return }
        let m = f.mapping
        var l = m, r = m
        l.pages = (v - m.va) / pageBytes
        r.va = v; r.pages = m.pages - l.pages; r.offset = m.offset + l.pages
        MappingList.replace(list(rec), f.at, l)
        if !m.access.isDevice { MemoryObject.hold(m.header) }
        MappingList.insert(list(rec), r)
    }

    /// A page that is there takes `access`. If that is to execute, what was written to the page before, through this mapping or another, is made
    /// visible to instruction fetch first: no program can do that itself (arm64: cache maintenance traps in user mode), and a program that wrote
    /// code through a mapping it keeps asks for it by a vm_protect of the executable one, whose access it may leave as it is.
    private static func give(_ rec: UInt64, _ page: UInt64, _ access: Access) {
        if access.canExec, let t = Crucible.translate(root(rec), page) { Crucible.cleanCode(t.pa); Crucible.syncCode(only: t.pa) }
        if Crucible.protect(root(rec), page, access) { Crucible.settle() }
    }

    /// `give` for the pages there in `[at, end)`, all of one mapping, while the hold lasts; where it stopped. With `access` to execute they are
    /// looked at twice: every page is cleaned, then all are synced at once, and only then does the first of them take its access. The lock is
    /// held throughout, so the second look finds the pages of the first, no others, and stops where it did.
    private static func give(_ rec: UInt64, from at: UInt64, to end: UInt64, _ access: Access, _ h: inout Hold) -> UInt64 {
        func each(_ h: inout Hold, _ body: (UInt64) -> Void) -> UInt64 {
            var at = at
            while at < end, h.left {
                let gap = Crucible.hole(root(rec), at)
                h.looks -= 1
                if gap == 0 { body(at); h.pages -= 1 }
                let step = max(gap, pageBytes)
                at = (at & ~(step - 1)) + step
            }
            return at
        }
        if access.canExec {
            var first = h, cleaned = 0, only: UInt64 = 0
            _ = each(&first) { page in
                guard let t = Crucible.translate(root(rec), page) else { return }
                Crucible.cleanCode(t.pa); cleaned += 1; only = t.pa
            }
            if cleaned > 0 { Crucible.syncCode(only: cleaned == 1 ? only : 0) }
        }
        let before = h.pages, stopped = each(&h) { _ = Crucible.protect(root(rec), $0, access) }
        if h.pages < before { Crucible.settle() }                              // once for them all, before the lock is free
        return stopped
    }

    /// The pages there in `[a, b)` take the access of the mapping each is in NOW (another call may have changed it since): one hold's worth. Where
    /// it stopped. A page not come to yet has its old access, until the call returns; a kernel copy that the new one allows gives it that at once.
    static func refresh(_ rec: UInt64, from a: UInt64, to b: UInt64) -> UInt64 {
        var at = a, h = Hold()
        while at < b, h.left {
            guard root(rec) != 0, let m = nearest(rec, at, b, &h)?.mapping else { return b }
            at = max(at, m.va)
            at = min(give(rec, from: at, to: min(b, m.end), m.access, &h), m.end)
        }
        return at
    }

    /// A shrink: every mapping of the object (in every domain) gives up its pages from object page `from` on. The mapping records stay, so a
    /// touch there finds a mapping and the object's size and faults as a bus error. A domain whose slot is destroyed is walked too while a thread
    /// of it still runs (`Arena.pinPresent`).
    static func sever(header: UInt32, from: UInt64) {
        let base = Kernel.arena(.domain)
        var next = Arena.next(base, 0)
        while let i = next {
            if Arena.pinPresent(base, i) {                                             // pinned: another core may end the domain and free its record meanwhile
                let rec = Arena.data(base, i)
                var at = firstMappable                                                 // nothing below it has a page past the end, nor can again: a touch asks the size
                while at < Crucible.userLimit {
                    lock(rec)
                    var h = Hold()
                    while at < Crucible.userLimit, h.left {
                        guard let m = nearest(rec, at, Crucible.userLimit, &h, where: { $0.header == header && !$0.access.isDevice && $0.offset + $0.pages > from })?.mapping
                        else { at = Crucible.userLimit; break }
                        at = clear(rec, m, from: max(at, m.offset >= from ? m.va : m.va + (from - m.offset) * pageBytes), to: m.end, down: false, &h)
                    }
                    unlock(rec)
                }
                Arena.unpin(base, i)
            }
            next = Arena.next(base, i + 1)
        }
    }

    /// The end of device access: every mapping of a lease's windows (`lease`, its index + 1) or of one window (`window`, its index + 1), in every
    /// domain, is unmapped (a domain that has no device's mappings is passed over; every core drops the pages' translations) and its record removed, so a touch afterwards finds no mapping and is
    /// an ordinary page fault. The walk is over the mappings that exist, each domain's under its lock. A window is severed while its ender holds
    /// a pin on it, so its slot, and the index its mappings name, is not reused meanwhile.
    static func severDevice(lease: UInt64 = 0, window: UInt64 = 0, domains base: UInt64) {
        var next = Arena.next(base, 0)
        while let i = next {
            if Arena.pinPresent(base, i) {                                             // pinned, as in `sever`
                let rec = Arena.data(base, i)
                var at = firstMappable                                                 // the bottom of a mapping goes with its pages, as in an unmap
                while at < Crucible.userLimit {
                    lock(rec)
                    var h = Hold()
                    while at < Crucible.userLimit, h.left {
                        guard MappingList.marked(list(rec)) > 0, let f = nearest(rec, at, Crucible.userLimit, device: true, &h, where: { $0.access.isDevice && ((lease != 0 && $0.lease & 0xffff_ffff == lease) || (window != 0 && $0.lease >> 32 == window)) })
                        else { at = Crucible.userLimit; break }
                        at = clear(rec, f.mapping, from: f.mapping.va, to: f.mapping.end, down: false, &h)
                        _ = carve(rec, f.at, f.mapping, f.mapping.va, at)
                    }
                    unlock(rec)
                }
                Arena.unpin(base, i)
            }
            next = Arena.next(base, i + 1)
        }
    }

    // MARK: faults

    /// What a touch came to: the page is there now (`filled`); nothing the domain may use so is mapped there (`none`); no frame is free
    /// for it or for the tables that map it (`noMemory`); it is past the end of a resizable object, a bus error (`bus`); or it is a hole in a paged one, a request to its pager (`page`). One answer,
    /// found at one moment: a hole looked at again would be another question, which a supply or a resize meanwhile answers differently.
    enum Touch { case filled, none, noMemory, bus, page(index: UInt64, generation: UInt64, badge: UInt64, page: UInt64) }

    /// A touch of `va` that found no page mapped (or, for a write, a page without write access): makes the page present.
    /// `want` is what the touch needs (`Access(bits: 0)`: nothing, an Eager object being mapped).
    static func touch(_ rec: UInt64, _ va: UInt64, want: Access) -> Touch { lock(rec); defer { unlock(rec) }; return touchLocked(rec, va, want: want) }

    /// Runs `body` with the physical address of `va`, its page made present first if a touch would. `false`: nothing there allows `want`. Under the
    /// domain's lock, which an unmap and a shrink take before a page's frame can be freed: what `body` reads or writes is the domain's page, not
    /// one somebody else was given meanwhile. `body` stays inside the page and takes no lock. A window's page is refused: it is a device's, which
    /// the kernel would reach by a cached alias, or by an address its direct map does not have. So is uncached RAM's, for the alias.
    static func withPage(_ rec: UInt64, _ va: UInt64, want: Access, _ body: (UInt64) -> Void) -> Bool {
        lock(rec); defer { unlock(rec) }
        guard root(rec) != 0 else { return false }                                              // reaped
        var t = Crucible.translate(root(rec), va)
        if t == nil || t!.access.bits & want.bits != want.bits {
            guard faultLocked(rec, va & ~(pageBytes - 1), want: want) else { return false }
            t = Crucible.translate(root(rec), va)
        }
        guard let t, t.access.bits & want.bits == want.bits, t.access.isKernels else { return false }
        body(t.pa)
        return true
    }

    static func faultLocked(_ rec: UInt64, _ va: UInt64, want: Access) -> Bool {
        if case .filled = touchLocked(rec, va, want: want) { return true }
        return false
    }

    /// Whether the page is there, with the access its mapping has if it had less than the touch needs: a vm_protect has changed the mapping and
    /// not come to the page yet.
    private static func there(_ rec: UInt64, _ page: UInt64, _ m: Mapping, _ want: Access) -> Bool {
        guard let t = Crucible.translate(root(rec), page) else { return false }
        if t.access.bits & want.bits != want.bits { give(rec, page, m.access) }
        return true
    }

    private static func touchLocked(_ rec: UInt64, _ va: UInt64, want: Access) -> Touch {
        guard let f = find(rec, va) else { return .none }
        let m = f.mapping
        guard m.access.bits & want.bits == want.bits else { return .none }
        let page = va & ~(pageBytes - 1)
        if m.access.isDevice {                                                                  // a window: the device's own page, no frame of ours
            if there(rec, page, m, want) { return .filled }
            return Crucible.map(root(rec), page, (m.offset + (page - m.va) / pageBytes) << 12, m.access, tableFrame: { FrameTable.alloc() }) ? .filled : .noMemory
        }
        let p = m.offset + (page - m.va) / pageBytes
        switch MemoryObject.touch(m.header, p) {
        case .past: return .bus
        case .hole:
            guard let pager = MemoryObject.pager(m.header) else { return .none }
            return .page(index: pager.index, generation: pager.generation, badge: pager.badge, page: p)
        case .noFrame: return .noMemory
        case .frame(let frame):
            if there(rec, page, m, want) { return .filled }                                       // another core filled it first
            if m.access.canExec {                                                                 // what was written until now, or the zeroes it is filled with, not what the frame held before
                Crucible.cleanCode(UInt64(frame) << 12); Crucible.syncCode(only: UInt64(frame) << 12)
            }
            guard Crucible.map(root(rec), page, UInt64(frame) << 12, m.access, tableFrame: { FrameTable.alloc() }) else { return .noMemory }
            CoreFrames.addMapRef(frame)
            countPages(rec, 1)
            return .filled
        }
    }
}

extension Domain.Mapping: RangeEntry {
    static var chunks: UInt64 { 64 }
    var low: UInt64 { va }
    var marked: Bool { access.isDevice }
    static func read(_ at: UInt64) -> Self {
        let w1 = Crucible.readWord(at + 8), w2 = Crucible.readWord(at + 16)
        return Self(va: Crucible.readWord(at), pages: w1 & 0xffff_ffff_ffff, access: Access(bits: UInt8(truncatingIfNeeded: w1 >> 56)),
                    ceiling: Access(bits: UInt8(truncatingIfNeeded: w1 >> 48)), header: UInt32(truncatingIfNeeded: w2), offset: w2 >> 32, lease: Crucible.readWord(at + 24))
    }
    func write(_ at: UInt64) {
        Crucible.writeWord(at, va)
        Crucible.writeWord(at + 8, pages | UInt64(ceiling.bits) << 48 | UInt64(access.bits) << 56)
        Crucible.writeWord(at + 16, UInt64(header) | offset << 32)
        Crucible.writeWord(at + 24, lease)
    }
}

/// Where the words of CpuTime.swift are: a thread's in its record, the two sums in the domain's.
enum TimeWords: CpuTimeWorld {
    private static func word(_ at: UInt64, _ i: UInt64) -> UnsafeMutableRawPointer { unsafe Crucible.pointer(at + i * 8) }
    static func now() -> UInt64 { Crucible.nanoseconds() }
    static func ran(_ t: UInt64) -> UInt64 { unsafe NativeWorld.load(word(t, 141), .relaxed) }
    static func setRan(_ t: UInt64, _ v: UInt64) { unsafe NativeWorld.store(word(t, 141), v, .relaxed) }
    static func takeRan(_ t: UInt64) -> UInt64 { unsafe NativeWorld.exchange(word(t, 141), 0, .seqCst) }
    static func ended(_ d: UInt64) -> UInt64 { unsafe NativeWorld.load(word(d, 1), .seqCst) }
    static func addEnded(_ d: UInt64, _ v: UInt64) { _ = unsafe NativeWorld.fetchAdd(word(d, 1), v, .seqCst) }
    static func raiseTold(_ d: UInt64, _ v: UInt64) -> UInt64 { unsafe NativeWorld.fetchMax(word(d, 483), v, .seqCst) }
}
