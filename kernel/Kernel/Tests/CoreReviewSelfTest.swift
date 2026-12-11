// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

/// The review of the rest of the kernel core (the PMM, the heap, the panic
/// path, the CPRNG, ACPI and the trace; docs/review.md, wave 4): one check
/// per finding a deterministic sequence reaches. Each reports on its own;
/// a check that would take the kernel down with the bug present runs last
/// in its group and says so first.
///
/// - `croi.test=core-review`:
///   - trace-failed-start: a `Trace.start` whose ring allocation fails on
///     the second CPU leaves no ring behind (the first CPU's stayed, with
///     `pagesPerCpu` 0, so the next `release` skipped and leaked it).
///   - trace-rewind-after-failed-start (last: panics with the bug): rewind
///     after such a start returns (it reset the left ring at
///     `mappedSize(0)`, whose `RingLayout.size(count: 0)!` traps).
/// - `croi.test=core-review-floor` (panics with the bug): a contiguous
///   allocation with a floor near 2^64 and an alignment past what is left
///   below it is refused (`max(base, floor) + alignment - 1` overflowed, a
///   trap; a driver reaches it through bti_set_properties' window and
///   vmo_create_contiguous's alignment).
/// - `croi.test=core-review-early` (panics with the bug), after the PMM and
///   before the debuglog exists: `DebugLog.tail`, which every panic's record
///   calls, returns (it force-unwrapped a null ring base, so a panic in
///   that window trapped inside itself, losing its record and the previous
///   one's header).
enum CoreReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        traceFailedStart(console)
        traceRewindAfterFailedStart(console)
        guard failures == 0 else { panic("core review: checks failed") }
        console.write("  review: the core findings all fixed\n")
    }

    /// This test's checks alone, with `croi.test=core-review` or
    /// `croi.test=core-review-floor`.
    static func runAlone(_ console: Uart) {
        if named("core-review") { run(console) }
        if named("core-review-floor") {
            failures = 0
            contiguousFloor(console)
            guard failures == 0 else { panic("core review: checks failed") }
        }
        if named("core-review-floor-pmm") {  // the PMM's scan alone (the pool traps first above)
            failures = 0
            console.write("  review: running contiguous-floor-pmm (a trap here is the bug)\n")
            let fromPmm = pmm.allocateContiguous(1, alignLog2: 13, floor: 0xFFFF_FFFF_FFFF_F000)
            result(console, fromPmm == nil, "contiguous-floor-pmm")
            guard failures == 0 else { panic("core review: checks failed") }
        }
        if named("core-review-dma") {
            failures = 0
            contiguousFloorThroughBti(console)
            guard failures == 0 else { panic("core review: checks failed") }
        }
    }

    /// The boot's early stage (after the PMM, before the debuglog), with
    /// `croi.test=core-review-early`.
    static func runEarly(_ console: Uart) {
        guard named("core-review-early") else { return }
        failures = 0
        console.write("  review: running debuglog-tail-early (a trap here is the bug)\n")
        var bytes = 0
        DebugLog.tail(lines: 4) { _ in bytes += 1 }
        result(console, bytes == 0, "debuglog-tail-early")
        guard failures == 0 else { panic("core review: checks failed") }
    }

    private static func named(_ name: StaticString) -> Bool {
        let wanted = unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount)
        return BootOptions.listed(in: "croi.test=") { item in
            guard item.count == wanted.count else { return false }
            for i in 0..<item.count where item[i] != wanted[i] { return false }
            return true
        }
    }

    private static func result(_ console: Uart, _ ok: Bool, _ name: StaticString) {
        console.write(ok ? "  review: pass " : "  review: FAIL ")
        console.write(name)
        console.write("\n")
        if !ok { failures += 1 }
    }

    // MARK: Trace

    /// A start whose second CPU's ring can't be made (its VmoRecord, the
    /// second fallible heap allocation, fails). False if it didn't fail
    /// there.
    private static func failedStart(pages: Int) -> Bool {
        HeapFaults.arm(after: 1)
        var threw = false
        do throws(VmError) {
            try Trace.start(categories: 0, pages: pages, mode: UInt32(CROI_TRACE_ONESHOT))
        } catch {
            threw = true
        }
        return HeapFaults.disarm() && threw
    }

    /// Leaves the trace as a fresh boot has it: no rings (what the failed
    /// start left is freed by making and releasing a whole set).
    private static func cleanUp() {
        do throws(VmError) {
            try Trace.start(categories: 0, pages: 1, mode: UInt32(CROI_TRACE_ONESHOT))
        } catch {
            panic("core review: no memory for trace rings")
        }
        Trace.release()
    }

    private static func traceFailedStart(_ console: Uart) {
        guard Smp.count >= 2 else {
            console.write("  review: skip trace-failed-start (one CPU)\n")
            return
        }
        Trace.release()
        guard failedStart(pages: 2) else {
            console.write("  review: skip trace-failed-start (the second ring's allocation wasn't the one failed)\n")
            cleanUp()
            return
        }
        // All or nothing: trace_configure's ring handles and the next
        // start's release rely on it.
        var left = 0
        for cpu in 0..<Smp.count where Trace.ringVmo(cpu) != nil { left += 1 }
        // Which allocation failed: CPU 1's (CPU 0's ring left, CPU 1's not),
        // else the check would pass for the wrong reason.
        console.write("  review: after the failed start, rings left: ")
        console.write(decimal: UInt64(left))
        console.write(Trace.ringVmo(0) != nil ? " (CPU 0's among them)\n" : " (none on CPU 0)\n")
        result(console, left == 0, "trace-failed-start")
        cleanUp()
    }

    private static func traceRewindAfterFailedStart(_ console: Uart) {
        guard Smp.count >= 2 else { return }
        Trace.release()
        guard failedStart(pages: 2) else { cleanUp(); return }
        console.write("  review: running trace-rewind-after-failed-start (a trap here is the bug)\n")
        Trace.rewind()
        result(console, true, "trace-rewind-after-failed-start")
        cleanUp()
    }

    // MARK: PMM

    private static func contiguousFloor(_ console: Uart) {
        console.write("  review: running contiguous-floor (a trap here is the bug)\n")
        let floor: UInt64 = 0xFFFF_FFFF_FFFF_F000
        let fromPool = ContiguousPool.allocate(1, alignLog2: 13, floor: floor, limit: .max)
        let fromPmm = pmm.allocateContiguous(1, alignLog2: 13, floor: floor)
        result(console, fromPool == nil && fromPmm == nil, "contiguous-floor")
    }

    /// The same floor reached the way a driver reaches it, through the
    /// functions bti_set_properties and vmo_create_contiguous call: a BTI
    /// on an IOMMU with no unit (iommu_create's dummy, or a device without
    /// one; default BTI rights hold SET_PROPERTY and MAP), its window
    /// narrowed to [2^64 - 4096, 2^64 - 1), then an 8 KiB-aligned
    /// contiguous VMO, which must be refused, not trap.
    private static func contiguousFloorThroughBti(_ console: Uart) {
        guard let iommu = Objects.allocate(IommuObject()) else { panic("core review: memory") }
        defer { iommu.release() }
        do throws(Status) {
            let bti = try Dma.createBti(iommu, id: 0xC0DE)
            defer { bti.release() }
            var wanted = Dma.properties(bti)
            wanted.window_base = 0xFFFF_FFFF_FFFF_F000
            wanted.window_size = 0xFFF  // base + size must not overflow
            try Dma.setProperties(bti, wanted)
            console.write("  review: window narrowed; running contiguous-floor-bti (a trap here is the bug)\n")
            var refused = false
            do throws(Status) {
                _ = try Dma.createContiguous(bti, size: KernelLayout.pageSize, alignLog2: 13)
            } catch {
                refused = true
            }
            result(console, refused, "contiguous-floor-bti")
        } catch {
            console.write("  review: contiguous-floor-bti's setup was refused: ")
            console.write(decimal: UInt64(UInt32(bitPattern: error.rawValue)))
            console.write("\n")
            failures += 1
        }
    }
}
