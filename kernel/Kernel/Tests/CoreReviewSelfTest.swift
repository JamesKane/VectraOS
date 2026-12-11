// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// The review of the rest of the kernel core (the PMM, the heap, the panic
/// path, the CPRNG, ACPI and the trace; docs/review.md, wave 4): one check
/// per finding a deterministic sequence reaches. Each reports on its own;
/// any failure panics once all have run.
///
/// The kernel group runs them all (the debuglog check with the boot
/// group, at its stage); `croi.test=core-review` runs the rest alone and
/// `croi.test=core-review-early` the early one. Each trapped before its fix.
///
/// - trace-failed-start: a `Trace.start` whose ring allocation fails on
///   the second CPU leaves no ring behind (the first CPU's stayed, with
///   `pagesPerCpu` 0, so the next `release` skipped and leaked it).
/// - trace-rewind-after-failed-start: rewind after such a start returns
///   (it reset the left ring at `mappedSize(0)`, whose
///   `RingLayout.size(count: 0)!` trapped).
/// - trace-concurrent-control: one thread starting and releasing rings
///   while another takes references to them and rewinds sees every CPU
///   with a ring or none (nothing serialized the two).
/// - random-reseed: a draw five minutes (an injected clock) after the last
///   seeding reseeds, once.
/// - contiguous-floor, -floor-pmm, -floor-bti: a contiguous allocation with
///   a floor near 2^64 and an alignment past what is left below it is
///   refused (`max(base, floor) + alignment - 1` overflowed, a trap, in the
///   pool and the PMM; a driver reaches it through bti_set_properties'
///   window and vmo_create_contiguous's alignment).
/// - debuglog-tail-early, after the PMM and before the debuglog exists:
///   `DebugLog.tail`, which every panic's record calls, returns (it
///   force-unwrapped a null ring base, so a panic in that window trapped
///   inside itself, losing its record and the previous one's header).
enum CoreReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        traceFailedStart(console)
        traceRewindAfterFailedStart(console)
        traceConcurrentControl(console)
        randomReseed(console)
        contiguousFloor(console)
        contiguousFloorPmm(console)
        contiguousFloorThroughBti(console)
        mappingsGrowFragmented(console)
        mappingsOutOfMemory(console)
        guard failures == 0 else { panic("core review: checks failed") }
        console.write("  review: the core findings all fixed\n")
    }

    /// This test's checks alone (`croi.test=core-review`), without the
    /// kernel group, which runs them too.
    static func runAlone(_ console: Uart) {
        if !SelfTests.kernel, named("core-review") { run(console) }
        if named("core-review-panic-masked") { panicBesideMaskedCpu(console) }
    }

    /// The boot's early stage (after the PMM, before the debuglog): with
    /// the boot group, or `croi.test=core-review-early`.
    static func runEarly(_ console: Uart) {
        guard SelfTests.boot || named("core-review-early") else { return }
        failures = 0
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
        Trace.rewind()
        result(console, true, "trace-rewind-after-failed-start")
        cleanUp()
    }

    // MARK: PMM

    private static func contiguousFloor(_ console: Uart) {
        let floor: UInt64 = 0xFFFF_FFFF_FFFF_F000
        let fromPool = ContiguousPool.allocate(1, alignLog2: 13, floor: floor, limit: .max)
        let fromPmm = pmm.allocateContiguous(1, alignLog2: 13, floor: floor)
        result(console, fromPool == nil && fromPmm == nil, "contiguous-floor")
    }

    /// The PMM's scan alone (the pool's, first above, hid it).
    private static func contiguousFloorPmm(_ console: Uart) {
        let fromPmm = pmm.allocateContiguous(1, alignLog2: 13, floor: 0xFFFF_FFFF_FFFF_F000)
        result(console, fromPmm == nil, "contiguous-floor-pmm")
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

    // MARK: What a program grows

    /// A mapping list grown past a page while no run of two pages can be
    /// had (RunFaults: memory fragmented, nothing drained): every map
    /// succeeds. A list that copied into twice its size asked for runs,
    /// was refused, and the runtime trapped.
    private static func mappingsGrowFragmented(_ console: Uart) {
        let page = KernelLayout.pageSize
        let wanted = 3 * PageArray<Mapping>.perLeaf + 1  // past three pages of them
        var mapped = 0
        do throws(VmError) {
            let vmo = try Vmo(anonymous: page)
            let aspace = try UserAspace()
            RunFaults.arm()
            do throws(VmError) {
                for _ in 0..<wanted {
                    _ = try aspace.map(vmo, size: page, rights: .read)
                    mapped += 1
                }
            } catch {}
            let refused = RunFaults.disarm()
            console.write("  review: ")
            console.write(decimal: UInt64(mapped))
            console.write(" mappings with runs refused (")
            console.write(decimal: UInt64(refused))
            console.write(" asked for)\n")
        } catch {
            console.write("  review: mappings-grow-fragmented's setup was refused\n")
        }
        result(console, mapped == wanted, "mappings-grow-fragmented")
    }

    /// A map whose list can't grow (the heap's next allocations failing)
    /// is OUT_OF_MEMORY, and the address space as it was: the next map,
    /// with memory, goes in.
    private static func mappingsOutOfMemory(_ console: Uart) {
        let page = KernelLayout.pageSize
        var refused = false, after = false
        do throws(VmError) {
            let vmo = try Vmo(anonymous: page)
            let aspace = try UserAspace()
            // A full first leaf, so the next mapping needs a page.
            for _ in 0..<PageArray<Mapping>.perLeaf { _ = try aspace.map(vmo, size: page, rights: .read) }
            HeapFaults.arm(after: 0)
            do throws(VmError) {
                _ = try aspace.map(vmo, size: page, rights: .read)
            } catch {
                refused = error == .outOfMemory
            }
            _ = HeapFaults.disarm()
            _ = try aspace.map(vmo, size: page, rights: .read)
            after = true
        } catch {
            _ = HeapFaults.disarm()
        }
        result(console, refused && after, "mappings-out-of-memory")
    }

    // MARK: Concurrent control

    private static let stopFlag = Atomic<Bool>(false)
    private static let torn = Atomic<Int>(0)
    private static let readerRounds = Atomic<Int>(0)

    private static let starter: Thread.Entry = { _ in
        for round in 0..<200 {
            do throws(VmError) {
                try Trace.start(categories: 0, pages: round % 2 == 0 ? 1 : 2, mode: UInt32(CROI_TRACE_ONESHOT))
            } catch {
                return 1
            }
            if round % 3 == 0 { Trace.release() }
        }
        stopFlag.store(true, ordering: .releasing)
        return 0
    }

    private static let reader: Thread.Entry = { _ in
        while !stopFlag.load(ordering: .acquiring) {
            Trace.withControl {
                var held = 0
                for cpu in 0..<Smp.count {
                    guard let vmo = Trace.ringVmo(cpu) else { continue }
                    vmo.retain()
                    vmo.release()
                    held += 1
                }
                if held != 0 && held != Smp.count { torn.wrappingAdd(1, ordering: .relaxed) }
            }
            if readerRounds.wrappingAdd(1, ordering: .relaxed).oldValue % 4 == 0 { Trace.rewind() }
        }
        return 0
    }

    private static func traceConcurrentControl(_ console: Uart) {
        guard Smp.count >= 2 else { return }
        Trace.release()
        stopFlag.store(false, ordering: .relaxed)
        torn.store(0, ordering: .relaxed)
        readerRounds.store(0, ordering: .relaxed)
        let a = spawnOrPanic("core review: spawn", "trace-starter", cpu: 0, starter, 0)
        let b = spawnOrPanic("core review: spawn", "trace-reader", cpu: 1, reader, 0)
        let started = a.join()
        stopFlag.store(true, ordering: .releasing)
        _ = b.join()
        result(console, started == 0 && torn.load(ordering: .relaxed) == 0, "trace-concurrent-control")
        Trace.release()
    }

    // MARK: Random

    private static func randomReseed(_ console: Uart) {
        let before = Random.reseeds.load(ordering: .relaxed)
        _ = Random.word()
        let quiet = Random.reseeds.load(ordering: .relaxed) == before  // not yet due
        Random.clockSkew &+= Random.reseedInterval  // five minutes on
        _ = Random.word()
        _ = Random.word()
        let once = Random.reseeds.load(ordering: .relaxed) == before + 1
        result(console, quiet && once, "random-reseed")
    }

    /// Every CPU up, the clock and reset ready, the debuglog not yet made.
    static func runBeforeDebugLog(_ console: Uart) {
        if named("core-review-panic-early") { panicEarly(console) }
    }

    // MARK: Panics (two boots each: the panic, then the record's check)

    /// `croi.test=core-review-panic-early` (boot-panic-early): a panic before
    /// the debuglog exists stops the other CPUs, resets the machine, and the
    /// next boot finds its record (the record's log tail trapped inside the
    /// panic, which then halted without one).
    private static func panicEarly(_ console: Uart) {
        guard PanicRecord.previousMessage(is: "core review: an early panic") else {
            panic("core review: an early panic")
        }
        console.write("  review: pass panic-early-record\n")
    }

    private static let spinning = Atomic<Bool>(false)

    /// Takes a SpinLock (interrupts masked) on its CPU and never lets go.
    private static let maskedSpinner: Thread.Entry = { _ in
        let lock = SpinLock()
        _ = lock.acquire()
        spinning.store(true, ordering: .releasing)
        while true { arch_spin_pause() }
    }

    /// `croi.test=core-review-panic-masked` (boot-panic-masked): a panic
    /// while another CPU runs masked, holding a SpinLock, still resets the
    /// machine (that CPU never takes the stop; the panic waits for it a
    /// bounded time) and leaves its record for the next boot.
    private static func panicBesideMaskedCpu(_ console: Uart) {
        if PanicRecord.previousMessage(is: "core review: a panic beside a masked CPU") {
            console.write("  review: pass panic-masked-reset\n")
            return
        }
        guard Smp.count >= 2 else {
            console.write("  review: FAIL panic-masked: one CPU, no masked neighbour\n")
            return
        }
        spinning.store(false, ordering: .relaxed)
        let spinner = spawnOrPanic("core review: spawn", "masked-spinner", cpu: Smp.count - 1, maskedSpinner, 0)
        while !spinning.load(ordering: .acquiring) { Scheduler.sleep(until: Clock.now() + 1_000_000) }
        _ = consume spinner
        panic("core review: a panic beside a masked CPU")
    }
}
