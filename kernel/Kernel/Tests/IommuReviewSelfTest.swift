// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

#if arch(arm64)
/// The review of the IOMMU drivers (Kernel/Iommu, docs/review.md): one
/// check per finding a deterministic sequence reaches. The others need a
/// race or a unit that stops answering (the review's report gives their
/// sequences). Checks that trap the kernel run only when named alone, each
/// in its own boot (`croi.test=` one of these; `all` doesn't run them):
///
/// - `iommu-review-overflow`: an identity range ending past 2^64 (a VT-d
///   reserved-memory entry or an AMD-Vi unity range from iommu_create's
///   descriptor, both only checked for page alignment; an IORT RMR on
///   arm64) is refused with a status: `IoDomains.reserve` computed
///   `candidate + size` before its overflow guard, a trap. The domain here
///   is a stand-in SMMUv2 unit's (coherent, so no table write touches
///   registers); the arithmetic is shared by every unit.
enum IommuReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    /// The trapping checks, each by its own name.
    static func runAlone(_ console: Uart) {
        if named("iommu-review-overflow") {
            failures = 0
            let domain = standInDomain()
            identityPastTop(console, domain)
            guard failures == 0 else { panic("iommu review: checks failed") }
            IoDomains.free(domain)
        }
    }

    /// A domain on a stand-in SMMUv2 unit: coherent, so table writes touch
    /// no registers, and nothing here invalidates.
    private static func standInDomain() -> IoDomainPointer {
        guard let unit = Iommus.allocateRecord(SmmuV2Unit(
            registers: 0, registerBase: 0, pageSize: KernelLayout.pageSize, bankBase: 0,
            streamMatches: 1, banks: 1, outputSize: 5, inputBits: 48, coherent: true,
            interrupts: 0, interruptCount: 0)),
              let domain = IoDomains.make(.smmuV2, unit: unit, id: 1, deviceId: 0, levels: 4, inputBits: 48) else {
            panic("iommu review: no memory")
        }
        return domain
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

    /// Two pages at 2^64 - 4 KiB: refused (NO_MEMORY or INVALID_ARGS), not
    /// a trap, and nothing reserved.
    private static func identityPastTop(_ console: Uart, _ domain: IoDomainPointer) {
        console.write("  iommu review: an identity range wrapping past 2^64 (traps if unfixed)\n")
        var refused = false
        do throws(Status) {
            try IoDomains.identityMap(domain, 0xFFFF_FFFF_FFFF_F000, 2 * KernelLayout.pageSize)
        } catch {
            refused = true
        }
        check(console, refused && domain.pointee.used.count == 0, "an identity range past 2^64 is refused")
    }
}
#endif
