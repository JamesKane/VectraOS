// [BM] I/O ports (design 05 §3: what derives from a lease): amd64's second address space, 65536 ports reached by `in` and `out`, which a
// page table cannot give. A lease grants a domain a range of them:
//     lease op 18 PORTS(lease, domain, base, count): ports [base, base + count) for the domain's threads from now on, until the lease is
//       severed or the domain ends. The lease needs MANAGE and to be held; the domain handle MANAGE (as vm_map's). A domain holds at most
//       `maxRanges` ranges (`limit` past them; a range it holds already is no new one). Ports the kernel drives itself (the console's
//       UART, the reset register 0xCF9, the ACPI PM1a control register) are refused (`noRights`), as a window over memory is.
//       `unsupported` on a machine without port I/O (arm64).
// The kernel enforces it with the I/O permission bitmap of each core's TSS (Crucible amd64: `loadPorts`, given the record's `slot`): a thread of a domain with ports runs
// with the bitmap open on its ranges, any other with the bitmap off (no I/O at all at CPL 3). A core keeps the ranges it last opened, so a
// switch between threads of one domain, or to a domain with no ports, writes one 16-bit field; only a switch to another domain with ports
// rewrites the bitmap (the words its old and new ranges touch: at most 8 KiB). A change to a domain's ranges asks every core to load it again
// before the change returns (the TLB shootdown's IPI and wait), so an ended range is closed on every core when PORTS or the severing returns.
// The ranges frame (word 495 of the domain record; allocated at the first grant, freed with the record), a contract with the Crucible:
//   word 0 a sequence (odd while it is written: a reader waits for an even one that does not change), 1 the count, 2 the writers' lock,
//   3 the version (unique among all domains' frames, so a core's "loaded" check is one compare), 4.. ranges of two words:
//   base | count << 32, and the lease's index + 1.

enum IoPorts {
    static let opPorts: UInt64 = 18
    static let maxRanges: UInt64 = 16, ports: UInt64 = 65536
    static let wSequence: UInt64 = 0, wCount: UInt64 = 1, wLock: UInt64 = 2, wVersion: UInt64 = 3, wFrom: UInt64 = 4
    /// The domain record's word that names the frame (0: no ports).
    static let domainWord: UInt64 = 495
    nonisolated(unsafe) static var versions: UInt64 = 0

    /// The address of the record's word that names its frame: what a core keeps for the domain it runs (`Crucible.loadPorts`), so a frame
    /// made after the core loaded the domain is found when the change asks it to load again.
    static func slot(_ rec: UInt64) -> UInt64 { rec + domainWord * 8 }
    static func frame(_ rec: UInt64) -> UInt64 { unsafe NativeWorld.load(Crucible.pointer(rec + domainWord * 8), .acquire) }
    static func count(_ f: UInt64) -> UInt64 { Crucible.readWord(f + wCount * 8) }
    static func range(_ f: UInt64, _ i: UInt64) -> (base: UInt64, count: UInt64, lease: UInt64) {
        let w = Crucible.readWord(f + (wFrom + i * 2) * 8)
        return (w & 0xffff_ffff, w >> 32, Crucible.readWord(f + (wFrom + i * 2 + 1) * 8))
    }
    private static func nextVersion() -> UInt64 {
        unsafe withUnsafeMutablePointer(to: &IoPorts.versions) { p in unsafe CoreWorld.fetchAdd(UnsafeMutableRawPointer(p), 1, .relaxed) } &+ 1
    }

    /// Whether the kernel drives a port of `[base, base + count)` itself.
    static func kernels(_ base: UInt64, _ count: UInt64) -> Bool {
        let end = base + count
        let console = Crucible.consolePort, pm1a = Handoff.isPresent ? Handoff.word(40) : 0
        if console != 0, console < end, console + 8 > base { return true }                  // the console's UART
        if pm1a != 0, pm1a < end, pm1a + 2 > base { return true }                           // the PM1a control register (power off)
        return 0xcf9 < end && 0xcf9 + 1 > base                                              // the reset control register
    }

    /// Writes the domain's frame under its writers' lock and sequence; `body` changes the ranges and says whether it changed any.
    private static func write(_ f: UInt64, _ body: () -> Bool) -> Bool {
        unsafe CoreWorld.lock(Crucible.pointer(f + wLock * 8))
        _ = unsafe CoreWorld.fetchAdd(Crucible.pointer(f + wSequence * 8), 1, .acqRel)          // odd: readers wait
        let changed = body()
        if changed { Crucible.writeWord(f + wVersion * 8, nextVersion()) }
        _ = unsafe CoreWorld.fetchAdd(Crucible.pointer(f + wSequence * 8), 1, .acqRel)          // even again
        unsafe CoreWorld.unlock(Crucible.pointer(f + wLock * 8))
        return changed
    }

    /// lease op 18 PORTS(lease, domain, base, count).
    static func grant(_ table: UInt64, _ arena: (Kind) -> UInt64, lease a1: UInt64, domain a2: UInt64, base a3: UInt64, count a4: UInt64) -> SyscallResult {
        guard Crucible.hasPorts else { return SyscallResult(status: .unsupported) }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.lease), e.index) }
        let (ds, d) = CapTable.resolve(table, Handle(raw: a2), kind: .domain, need: .manage, arena: arena)
        guard ds == .ok, let d else { return SyscallResult(status: ds) }
        defer { Arena.unpin(arena(.domain), d.index) }
        guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }
        guard a4 > 0, a3 < ports, a4 <= ports - a3 else { return SyscallResult(status: .invalid) }
        guard !kernels(a3, a4) else { return SyscallResult(status: .noRights) }
        let rec = Arena.data(arena(.domain), d.index)
        guard Domain.state(rec) == 0 else { return SyscallResult(status: .revoked) }
        var f = frame(rec)
        if f == 0 {                                                                         // the first grant: its frame, set once
            guard let n = FrameTable.alloc() else { return SyscallResult(status: .noMemory) }
            Domain.lockWatchers(rec)                                                       // a small lock of the record's, taken alone
            let was = frame(rec)
            if was == 0 { unsafe NativeWorld.store(Crucible.pointer(rec + domainWord * 8), n, .release) }
            Domain.unlockWatchers(rec)
            if was != 0 { FrameTable.free(n); f = was } else { f = n }
        }
        var full = false, over = false
        let lease = e.index + 1, leases = arena(.lease)
        _ = write(f) {
            over = Arena.tag(leases, lease - 1) != LeaseState.held              // under the lock the severing's walk takes: it finds the range, or this the end
            if over { return false }
            let n = count(f)
            var i: UInt64 = 0
            while i < n { let r = range(f, i); if r.base == a3, r.count == a4, r.lease == lease { return false }; i += 1 }
            guard n < maxRanges else { full = true; return false }
            Crucible.writeWord(f + (wFrom + n * 2) * 8, a3 | a4 << 32); Crucible.writeWord(f + (wFrom + n * 2 + 1) * 8, lease)
            Crucible.writeWord(f + wCount * 8, n + 1)
            return true
        }
        if over { return SyscallResult(status: .revoked) }
        if full { return SyscallResult(status: .limit) }
        Crucible.portsChanged()
        return SyscallResult(status: .ok)
    }

    /// Every range granted from lease `lease` (index + 1) goes, in every domain (a lease severed), and every core loads its ports again.
    static func drop(lease: UInt64, domains base: UInt64) {
        guard Crucible.hasPorts else { return }
        var any = false, next = Arena.next(base, 0)
        while let i = next {
            if Arena.pinPresent(base, i) {
                let f = frame(Arena.data(base, i))
                if f != 0, write(f, { remove(f, where: { $0 == lease }) }) { any = true }
                Arena.unpin(base, i)
            }
            next = Arena.next(base, i + 1)
        }
        if any { Crucible.portsChanged() }
    }

    /// The domain has ended (its reap): its ranges go. No thread of it runs, so no core has them open; the frame stays until the record goes.
    static func endDomain(_ rec: UInt64) {
        let f = frame(rec)
        if f != 0 { _ = write(f) { remove(f, where: { _ in true }) } }
    }
    static func freeDomain(_ rec: UInt64) {
        let f = frame(rec)
        if f != 0 { Crucible.writeWord(rec + domainWord * 8, 0); FrameTable.free(f) }
    }

    private static func remove(_ f: UInt64, where gone: (UInt64) -> Bool) -> Bool {
        var n = count(f), i: UInt64 = 0, changed = false
        while i < n {
            if gone(range(f, i).lease) {
                n -= 1
                Crucible.writeWord(f + (wFrom + i * 2) * 8, Crucible.readWord(f + (wFrom + n * 2) * 8))
                Crucible.writeWord(f + (wFrom + i * 2 + 1) * 8, Crucible.readWord(f + (wFrom + n * 2 + 1) * 8))
                changed = true
            } else { i += 1 }
        }
        Crucible.writeWord(f + wCount * 8, n)
        return changed
    }
}
