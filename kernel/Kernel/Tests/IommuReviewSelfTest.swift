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
    #endif
}
