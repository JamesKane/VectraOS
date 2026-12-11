// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// The review of the IOMMU drivers (Kernel/Iommu, docs/review.md): one
/// check per finding, each forcing the case it is about. Each reports on
/// its own; any failure panics once all have run. The kernel group runs
/// them; `croi.test=iommu-review` runs them alone.
///
/// Identity ranges and domains (a stand-in SMMUv2 unit's domain on arm64,
/// coherent, so table writes touch no registers; the code is every unit's):
/// - a range ending past 2^64 is refused (INVALID_ARGS); `reserve`
///   computed `candidate + size` before its overflow guard, a trap;
/// - a zero-length range claims nothing and doesn't refuse the claim
///   (reserve's guard refused size 0, NO_MEMORY);
/// - overlapping ranges are merged: only the gaps are added (the second
///   was ALREADY_BOUND, so the claim failed);
/// - the domain's lock is a Mutex, held with interrupts on, and an unmap
///   walks only the tables that exist (a 2^47-byte range with one page
///   mapped: one walk per missing directory, where it walked 2^35 pages).
///
/// Claims and queues, on the machine's real unit (QEMU's SMMUv3 on arm64,
/// its RISC-V IOMMU on rv64; requester id 0xF8, which has no device), with
/// the Nth wait made to fail (`IommuFaults`):
/// - a claim whose last wait fails gets the entry's old words back and
///   frees its domain (the entry kept pointing at freed tables);
/// - one whose undo isn't confirmed either keeps its domain
///   (`Iommus.keptClaims`), the words still restored;
/// - an illegal command is replaced at the queue's head, so the next
///   invalidation is confirmed (RISC-V: the queue stopped for good);
/// - a wedged unit refuses claims and confirms no invalidation.
/// VT-d's and AMD-Vi's units are made by devmgr, after these run: their
/// paths are the same shape, untested here.
enum IommuReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        #if arch(arm64)
        let domain = standInDomain()
        identityPastTop(console, domain)
        zeroLength(console, domain)
        overlapping(console, domain)
        sparseUnmap(console, domain)
        IoDomains.free(domain)
        smmuV3(console)
        #elseif arch(riscv64)
        riscv(console)
        #endif
        guard failures == 0 else { panic("iommu review: checks failed") }
        console.write("  review: the IOMMU findings all fixed\n")
    }

    /// This test's checks alone, with `croi.test=iommu-review`.
    static func runAlone(_ console: Uart) {
        if !SelfTests.kernel, named("iommu-review") { run(console) }
    }

    private static func named(_ name: StaticString) -> Bool {
        let wanted = unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount)
        return BootOptions.listed(in: "croi.test=") { item in
            guard item.count == wanted.count else { return false }
            for i in 0..<item.count where item[i] != wanted[i] { return false }
            return true
        }
    }

    private static func check(_ console: Uart, _ ok: Bool, _ what: StaticString) {
        console.write(ok ? "  iommu review: ok: " : "  iommu review: FAILED: ")
        console.write(what)
        console.write("\n")
        if !ok { failures += 1 }
    }

    #if arch(arm64)
    /// A domain on a stand-in SMMUv2 unit: coherent, so table writes touch
    /// no registers. Its invalidations read TLBSTATUS from a zeroed page.
    private static func standInDomain() -> IoDomainPointer {
        guard let page = pmm.allocatePage(.mmu) else { panic("iommu review: no memory") }
        let registers = KernelLayout.physmap(page)
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(registers))!
            .initializeMemory(as: UInt8.self, repeating: 0, count: Int(KernelLayout.pageSize))
        guard let unit = Iommus.allocateRecord(SmmuV2Unit(
            registers: registers, registerBase: 0, pageSize: 0, bankBase: 0,
            streamMatches: 1, banks: 1, outputSize: 5, inputBits: 48, coherent: true,
            interrupts: 0, interruptCount: 0)),
              let domain = IoDomains.make(.smmuV2, unit: unit, id: 1, deviceId: 0, levels: 4, inputBits: 48) else {
            panic("iommu review: no memory")
        }
        return domain
    }

    private static func reserved(_ domain: IoDomainPointer) -> UInt64 {
        var total: UInt64 = 0
        for i in 0..<domain.pointee.used.count { total += domain.pointee.used[i].size }
        return total
    }

    /// Two pages at 2^64 - 4 KiB: INVALID_ARGS, nothing reserved.
    private static func identityPastTop(_ console: Uart, _ domain: IoDomainPointer) {
        var status: Status? = nil
        do throws(Status) {
            try IoDomains.identityMap(domain, 0xFFFF_FFFF_FFFF_F000, 2 * KernelLayout.pageSize)
        } catch {
            status = error
        }
        check(console, status == .invalidArgs && domain.pointee.used.count == 0,
              "an identity range wrapping past 2^64 is refused")
        var placed: UInt64? = nil
        do throws(Status) { placed = try IoDomains.reserve(domain, at: 0xFFFF_FFFF_FFFF_F000, size: 0x2000) } catch {}
        check(console, placed == nil && domain.pointee.used.count == 0, "a reservation wrapping past 2^64 is refused")
    }

    /// Zero bytes: nothing reserved, no error; a pin's reservation still fits.
    private static func zeroLength(_ console: Uart, _ domain: IoDomainPointer) {
        var ok = true
        do throws(Status) { try IoDomains.identityMap(domain, 0x20_0000, 0) } catch { ok = false }
        check(console, ok && domain.pointee.used.count == 0, "a zero-length identity range claims nothing")
        do throws(Status) {
            let iova = try IoDomains.reserve(domain, size: KernelLayout.pageSize)
            IoDomains.release(domain, iova: iova)
        } catch {
            ok = false
        }
        check(console, ok, "a later IOVA reservation in that domain succeeds")
    }

    /// [2 MiB, +16 KiB), then [+8 KiB, +24 KiB), then the first again: all
    /// accepted, 24 KiB reserved in all, each page once.
    private static func overlapping(_ console: Uart, _ domain: IoDomainPointer) {
        let base: UInt64 = 0x20_0000, page = KernelLayout.pageSize
        var ok = true
        do throws(Status) {
            try IoDomains.identityMap(domain, base, 4 * page)
            try IoDomains.identityMap(domain, base + 2 * page, 4 * page)
            try IoDomains.identityMap(domain, base, 4 * page)
        } catch {
            ok = false
        }
        check(console, ok && reserved(domain) == 6 * page, "overlapping identity ranges merge")
        var each = true
        for i in 0..<6 { each = each && IoDomains.lookup(domain, base + UInt64(i) * page) == base + UInt64(i) * page }
        check(console, each, "each page of the merged ranges is mapped at its own address")
        _ = IoDomains.unmap(domain, iova: base, size: 6 * page)
        IoDomains.release(domain, iova: base)
        IoDomains.release(domain, iova: base + 4 * page)
    }

    /// The lock is taken with interrupts on, and a 2^47-byte unmap with one
    /// page mapped ends (a hang is the deadman's), the page gone.
    private static func sparseUnmap(_ console: Uart, _ domain: IoDomainPointer) {
        let held = domain.pointee.lock.withLock { () -> Bool in
            arch_interrupts_enabled() && Cpu.here.pointee.spinLocksHeld == 0
        }
        check(console, held, "a domain's lock is held with interrupts on")
        let iova: UInt64 = 1 << 46, page = KernelLayout.pageSize
        guard let phys = pmm.allocatePage(.mmu) else { panic("iommu review: no memory") }
        var ok = true
        do throws(Status) {
            _ = try IoDomains.reserve(domain, at: iova, size: page)
            try IoDomains.map(domain, iova: iova, phys: phys, write: true)
        } catch {
            ok = false
        }
        ok = ok && IoDomains.unmap(domain, iova: 0, size: 1 << 47)
        IoDomains.release(domain, iova: iova)
        check(console, ok && IoDomains.lookup(domain, iova) == nil, "a sparse unmap walks what exists")
        pmm.free(phys)
    }

    /// The first SMMUv3's stream for 0xF8: claims undone, an illegal
    /// command skipped, a wedged unit.
    private static func smmuV3(_ console: Uart) {
        let rid: UInt16 = 0xF8
        guard Iort.smmuCount > 0, let sid = Iort.streamId(rid, smmu: 0) else {
            console.write("  iommu review: skip: no SMMUv3\n")
            return
        }
        guard let address = try? SmmuV3.bindUnit(index: 0, base: Iort.smmus[0].registerBase) else {
            panic("iommu review: the SMMUv3")
        }
        defer { SmmuV3.unbind(address) }
        let unit = SmmuUnitPointer(address: address)
        func words() -> (UInt64, UInt64) { unsafe (unit.entry(sid).pointee, (unit.entry(sid) + 1).pointee) }
        claimsUndone(console, words, attach: { () throws(Status) in try SmmuV3.attach(unit, requesterId: rid) },
                     detach: { SmmuV3.detach($0) })

        var status: Status? = nil
        unit.pointee.lock.withLock {
            do throws(Status) {
                try unit.submitLocked(0x7F, 0)  // no such command: CERROR_ILL
                try unit.syncLocked()
            } catch {
                status = error
            }
        }
        let next = unit.invalidateAsid(1)
        check(console, status == .internalError && next && !unit.pointee.wedged,
              "an illegal command is skipped and the next invalidation confirmed")

        unit.pointee.wedged = true
        var refused: Status? = nil
        do throws(Status) { _ = try SmmuV3.attach(unit, requesterId: rid) } catch { refused = error }
        let confirmed = unit.invalidateAsid(1)
        unit.pointee.wedged = false
        check(console, refused == .badState && !confirmed, "a wedged unit refuses claims and confirms nothing")
    }
    #endif

    #if arch(riscv64)
    /// The first RISC-V IOMMU's context for 0xF8 (passed through): claims
    /// undone, an illegal command skipped, a wedged unit.
    private static func riscv(_ console: Uart) {
        let rid: UInt16 = 0xF8
        guard RiscvIommus.unitCount > 0 else {
            console.write("  iommu review: skip: no RISC-V IOMMU\n")
            return
        }
        let unit = RiscvIommuUnitPointer(address: RiscvIommus.units[0])
        guard let did = Rimt.deviceId(rid, iommu: unit.pointee.rimtIndex), did <= unit.pointee.maxDevice else {
            console.write("  iommu review: skip: 0xF8 isn't the unit's\n")
            return
        }
        let count = unit.pointee.extendedContexts ? 8 : 4
        func words() -> (UInt64, UInt64) {
            unit.pointee.lock.withLock {
                let context = unsafe unit.context(did)
                var sum: UInt64 = 0  // the rest, folded
                for i in 2..<count { sum = unsafe sum &* 31 &+ context[i] }
                return unsafe (context[0], context[1] ^ sum)
            }
        }
        // Detach blocks the device; the test puts its pass-through back.
        var original = InlineArray<8, UInt64>(repeating: 0)
        unit.pointee.lock.withLock { for i in 0..<count { original[i] = unsafe unit.context(did)[i] } }
        claimsUndone(console, words, attach: { () throws(Status) in try RiscvIommus.attach(unit, requesterId: rid) },
                     detach: { domain in
                         guard RiscvIommus.detach(domain) else { return false }
                         return unit.pointee.lock.withLock { () -> Bool in
                             let context = unsafe unit.context(did)
                             for i in 1..<count { unsafe context[i] = original[i] }
                             unsafe context[0] = original[0]
                             return Iommus.completed { () throws(Status) in try unit.invalidateDeviceLocked(did, domain: nil) }
                         }
                     })

        var status: Status? = nil
        unit.pointee.lock.withLock {
            do throws(Status) {
                try unit.submitLocked(0x7F, 0)  // no such opcode: cmd_ill
                try unit.waitLocked()
            } catch {
                status = error
            }
        }
        let next = unit.invalidateDomain(1)
        check(console, status == .internalError && next && !unit.pointee.wedged,
              "an illegal command is replaced at the head and the next invalidation confirmed")

        unit.pointee.wedged = true
        var refused: Status? = nil
        do throws(Status) { _ = try RiscvIommus.attach(unit, requesterId: rid) } catch { refused = error }
        let confirmed = unit.invalidateDomain(1)
        unit.pointee.wedged = false
        check(console, refused == .badState && !confirmed, "a wedged unit refuses claims and confirms nothing")
    }
    #endif

    #if arch(arm64) || arch(riscv64)
    /// A claim counted, then made to fail at its last wait (undo confirmed),
    /// then from its last wait on (undo not confirmed). `words` reads the
    /// entry; `detach` returns it as it was.
    private static func claimsUndone(_ console: Uart, _ words: () -> (UInt64, UInt64),
                                     attach: () throws(Status) -> IoDomainPointer,
                                     detach: (IoDomainPointer) -> Bool) {
        IommuFaults.arm(after: .max, count: 0)
        let counted: IoDomainPointer
        do throws(Status) { counted = try attach() } catch { panic("iommu review: a claim on the unit") }
        let waits = IommuFaults.disarm().waits
        guard waits > 0, detach(counted) else { panic("iommu review: a claim's release") }
        let before = words(), kept = Iommus.keptClaims.load(ordering: .relaxed)

        IommuFaults.arm(after: waits - 1, count: 1)
        var refused = false
        do throws(Status) { _ = try attach() } catch { refused = error == .internalError }
        let once = IommuFaults.disarm().failed
        let after = words()
        check(console, refused && once == 1 && after == before && Iommus.keptClaims.load(ordering: .relaxed) == kept,
              "a claim whose last wait fails gets its entry's words back, its domain freed")

        IommuFaults.arm(after: waits - 1)
        refused = false
        do throws(Status) { _ = try attach() } catch { refused = error == .internalError }
        _ = IommuFaults.disarm()
        let restored = words()
        check(console, refused && restored == before && Iommus.keptClaims.load(ordering: .relaxed) == kept + 1,
              "a claim whose undo isn't confirmed keeps its domain")
        // The queue completes what was queued; a fresh claim still works.
        do throws(Status) {
            let domain = try attach()
            guard detach(domain) else { panic("iommu review: a claim's release") }
        } catch {
            check(console, false, "a claim after an unconfirmed undo succeeds")
        }
    }
    #endif
}
