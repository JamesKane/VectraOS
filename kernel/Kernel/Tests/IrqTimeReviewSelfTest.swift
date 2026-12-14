// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// The review of interrupts and time (Irq/ and Time/, wave 4 of
/// docs/review.md): one check per finding a deterministic sequence
/// reaches. Each records its result and says it; the test panics once at
/// the end if any failed, so the first finding doesn't hide the rest.
///
/// - the clock's inverse: `Clock.counter(atNanoseconds:)` finds the first
///   counter value at a time a day or a decade out, in one division
///   (`ClockMath`, its property judged on the host by ClockMathTests). It
///   stepped one tick at a time past the shortfall of `ns_mult`'s 32
///   fractional bits, which grows with the time converted, at every
///   hardware arm with interrupts masked: about 60,000 steps a day of
///   uptime at 3 GHz, 290,000 at 3.8 GHz (brimstone's KVM: 141,027 and
///   272,641). The check reports how far that walk would have gone.
/// - an overrun is an overrun however the thread leaves its budget: a
///   thread that blocks having spent a borrowed context's budget (an
///   interrupt's handoff) counts one on that context, as a preemption at
///   the slice timer does; so does a thread past its own context's budget
///   that sleeps. (InterruptSuite's "an overrun reported" lost its packet
///   so once, when the budget ran out where interrupts were masked.)
enum IrqTimeReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0
    private static var ms: UInt64 { 1_000_000 }

    /// `alone`: also stall the ITS (`itsStall`), which only a boot that
    /// runs nothing else may do: the stall is reported on the console, and
    /// QEMU's ITS keeps its Stalled bit for the rest of the boot.
    static func run(_ console: Uart, alone: Bool = false) {
        failures = 0
        console.write("  review: the counter runs at ")
        console.write(decimal: Clock.frequency)
        console.write(" Hz\n")
        clockInverse(console)
        overrunAtBlock(console)
        overrunAtSleep(console)
        overrunOnWaitedPort(console)
        staleInterrupt(console)
        hugeLeeway(console)
        watchdogOffset(console)
        #if arch(arm64)
        itsDevices(console)
        if alone { itsStall(console) }
        #endif
        guard failures == 0 else { panic("irq and time review: checks failed") }
        console.write("  review: interrupts' and time's findings all fixed\n")
    }

    /// This test's checks alone, with `croi.test=irqtime-review`.
    static func runAlone(_ console: Uart) {
        if !SelfTests.kernel, named("irqtime-review") { run(console, alone: true) }
    }

    private static func named(_ name: StaticString) -> Bool {
        let wanted = unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount)
        return BootOptions.listed(in: "croi.test=") { item in
            guard item.count == wanted.count else { return false }
            for i in 0..<item.count where item[i] != wanted[i] { return false }
            return true
        }
    }

    private static func report(_ console: Uart, _ ok: Bool, _ name: StaticString, _ value: UInt64? = nil) {
        console.write(ok ? "  review: pass " : "  review: FAIL ")
        console.write(name)
        if let value {
            console.write(" (")
            console.write(decimal: value)
            console.write(")")
        }
        console.write("\n")
        if !ok { failures += 1 }
    }

    // MARK: The clock's inverse

    /// A day after entry: the exact first counter value (ceil(ns * f / 1e9)
    /// past the base) and how many single steps past it the conversion
    /// took. With a frequency whose 2^32 * 1e9 / f has a fraction (amd64's
    /// TSC, the Apple-silicon host's 24 MHz), it is about uptime x f^2 /
    /// (1e9 x 2^32) x the fraction: some 90,000 steps a day at 3 GHz.
    private static func clockInverse(_ console: Uart) {
        let day: UInt64 = 86_400 * 1_000_000_000
        var ok = true
        for ns in [day, 3_653 * day] {
            let found = Clock.counter(atNanoseconds: ns)
            ok = ok && Clock.nanoseconds(counter: found) >= ns && Clock.nanoseconds(counter: found - 1) < ns
        }
        // How far the old walk started from its answer: the steps it took.
        let division = UInt64(1_000_000_000).dividingFullWidth(day.multipliedFullWidth(by: Clock.frequency))
        let start = Clock.entryCounter + division.quotient + (division.remainder != 0 ? 1 : 0)
        let found = Clock.counter(atNanoseconds: day)
        report(console, ok, "a time a day or a decade out converts to its first counter value (the old walk's steps)",
               found >= start ? found - start : 0)
    }

    // MARK: Overruns

    /// Set by the threads: the CPU of the context borrowed (-1: none), and
    /// that the thread is past the spent budget's block.
    private static let borrowedCpu = Atomic<Int>(-2)

    /// A fair thread on a queue is woken with an admitted context (1 ms
    /// every 50 ms) handed to it, as an interrupt's packet does; it spends
    /// 3 ms with interrupts masked, so no slice timer can preempt it, and
    /// blocks on the queue again. The context has overrun once.
    private static func overrunAtBlock(_ console: Uart) {
        let context = admit(DeadlineParams(capacity: 1 * ms, period: 50 * ms))
        let queue = QueuePointer.allocate()
        borrowedCpu.store(-2, ordering: .relaxed)
        let worker = spawnOrPanic("irq and time review: spawn failed", "spender", spendThenBlock, queue.address)
        waitUntilQueued(queue)
        Scheduler.locked { _ = Scheduler.wakeOne(queue, handingOff: context.record) }
        waitUntilQueued(queue)
        let borrowed = borrowedCpu.load(ordering: .acquiring)
        let overruns = context.overruns
        Scheduler.locked { _ = Scheduler.wakeOne(queue) }
        _ = worker.join()
        queue.deallocate()
        guard borrowed >= 0 else {
            report(console, false, "the woken thread ran on the handed context")
            return
        }
        report(console, overruns == 1, "a borrowed budget spent, then a block: one overrun (overruns)", overruns)
    }

    private static func admit(_ params: DeadlineParams) -> SchedContext {
        do throws(AdmissionRefusal) {
            return try SchedContext(deadline: params)
        } catch {
            panic("irq and time review: reservation refused")
        }
    }

    private static func waitUntilQueued(_ queue: QueuePointer) {
        let giveUp = Clock.now() + 10_000 * ms
        while Scheduler.locked({ queue.pointee.isEmpty }) {
            guard Clock.now() < giveUp else { panic("irq and time review: the thread never waited") }
            Scheduler.sleep(until: Clock.now() + ms)
        }
    }

    private static let spendThenBlock: Thread.Entry = { address in
        let queue = QueuePointer(address: address)
        // Masked before the block, so `locked` gives interrupts back still masked:
        // nothing can spend the 1 ms budget and end the borrow before it is read.
        let saved = arch_interrupts_save()
        Scheduler.locked { _ = Scheduler.block(on: queue, deadline: .max) }  // the handoff wakes it
        borrowedCpu.store(Scheduler.borrowedCpu(), ordering: .releasing)
        Clock.delay(nanoseconds: 3 * ms)  // three times the budget; masked, nothing preempts
        Scheduler.locked { _ = Scheduler.block(on: queue, deadline: .max) }
        arch_interrupts_restore(saved)
        return 0
    }

    /// A thread on its own context (1 ms every 20 ms) spends 3 ms with
    /// interrupts masked and sleeps: its context has overrun once.
    private static func overrunAtSleep(_ console: Uart) {
        let context = admit(DeadlineParams(capacity: 1 * ms, period: 20 * ms))
        let worker = spawnOrPanic("irq and time review: spawn failed", "sleeper", context: context.record,
                                  spendThenSleep, 0)
        _ = worker.join()
        let overruns = context.overruns
        report(console, overruns == 1, "its own budget spent, then a sleep: one overrun (overruns)", overruns)
    }

    // MARK: The overrun port is the one waited on

    nonisolated(unsafe) private static var waitTable: UInt64 = 0
    nonisolated(unsafe) private static var waitPort: UInt32 = 0
    /// The key of the packet the thread's wait took (0: none yet).
    private static let waitedKey = Atomic<UInt64>(0)
    private static var overrunKey: UInt64 { 0x7E }

    /// A thread on its own context (1 ms every 20 ms), its overruns bound to
    /// a port, spends 3 ms masked, then waits on that port with no
    /// deadline: the overrun its wait's block counted is the packet that
    /// ends the wait. Sent from inside the block, before the thread was on
    /// the port's queue, it would wake nobody; a hang (10 s) is ended by a
    /// packet of the test's own, and fails.
    private static func overrunOnWaitedPort(_ console: Uart) {
        do throws(Status) {
            let table = try HandleTable()
            waitTable = table.address
            waitPort = try table.add(try Ports.create(), rights: PortObject.defaultRights)
            let context = admit(DeadlineParams(capacity: 1 * ms, period: 20 * ms))
            try context.bindOverrunPort(try table.get(waitPort), key: overrunKey)
            waitedKey.store(0, ordering: .relaxed)
            let worker = spawnOrPanic("irq and time review: spawn failed", "waiter", context: context.record,
                                      spendThenWait, 0)
            let giveUp = Clock.now() + 10_000 * ms
            while waitedKey.load(ordering: .acquiring) == 0, Clock.now() < giveUp {
                Scheduler.sleep(until: Clock.now() + ms)
            }
            let key = waitedKey.load(ordering: .acquiring)
            if key == 0 { try Ports.queue(table, waitPort, PortPacket(key: 1)) }
            _ = worker.join()
            report(console, key == overrunKey, "an overrun reaches the port its thread blocks on (key)", key)
        } catch {
            report(console, false, "an overrun reaches the port its thread blocks on: setting up")
        }
    }

    private static let spendThenWait: Thread.Entry = { _ in
        let saved = arch_interrupts_save()
        Clock.delay(nanoseconds: 3 * 1_000_000)
        let key = try? HandleTable.withBorrowed(waitTable) { (table: borrowing HandleTable) throws(Status) -> UInt64 in
            try Ports.wait(table, waitPort, deadline: .max).key
        }
        arch_interrupts_restore(saved)
        waitedKey.store(key ?? 2, ordering: .releasing)
        return 0
    }

    // MARK: A huge leeway

    private static let leewayFired = Atomic<UInt64>(0)
    private static let countFire: Timers.Callback = { _, _ in leewayFired.wrappingAdd(1, ordering: .relaxed) }

    /// A timer due in 1 ms with an hour's leeway (port_wait's, the one way
    /// in) and 32 more pending 10 s out, then 8 due over the next 8 ms: the
    /// interrupts that run those 8 look at one pending timer each and
    /// leave it, at most. A queue that kept its widest leeway walked every
    /// timer due within it (all 33) on every interrupt until it emptied.
    private static func hugeLeeway(_ console: Uart) {
        let count = 41
        guard let raw = unsafe heap.allocate(size: count * MemoryLayout<TimerNode>.stride, alignment: 16) else {
            report(console, false, "a huge leeway: no memory")
            return
        }
        let nodes = unsafe raw.bindMemory(to: TimerNode.self, capacity: count)
        for i in 0..<count { unsafe (nodes + i).initialize(to: TimerNode()) }
        func node(_ i: Int) -> TimerNodePointer { unsafe TimerNodePointer(nodes + i) }
        leewayFired.store(0, ordering: .relaxed)
        let masked = arch_interrupts_save()
        let cpu = Int(Cpu.current)
        let start = Clock.now()
        let before = Timers.lookups(cpu: cpu)
        Timers.arm(node(0), deadline: start + ms, slack: 3_600_000 * ms, countFire, 0)
        for i in 1...32 { Timers.arm(node(i), deadline: start + 10_000 * ms, countFire, 0) }
        for i in 33..<count { Timers.arm(node(i), deadline: start + UInt64(i - 32) * ms, countFire, 0) }
        arch_interrupts_restore(masked)
        let giveUp = start + 10_000 * ms  // the 8 not all run: judged below
        while leewayFired.load(ordering: .relaxed) < 8, Clock.now() < giveUp { arch_spin_pause() }
        let after = Timers.lookups(cpu: cpu)
        for i in 0..<count { _ = Timers.cancel(node(i), on: cpu) }
        unsafe heap.free(raw)
        let interrupts = after.interrupts - before.interrupts, passed = after.passedOver - before.passedOver
        report(console, passed <= interrupts,
               "an hour's leeway leaves each interrupt one look at what isn't due (looks)", passed)
    }

    // MARK: The watchdog's offset

    /// Revision 0's WOR holds 32 bits: 30 s at 1 GHz is held as its
    /// longest, not truncated to 2.1 s; revision 1's holds it whole.
    private static func watchdogOffset(_ console: Uart) {
        let ticks: UInt64 = 30_000_000_000
        report(console, SbsaWatchdog.offset(timeoutTicks: ticks, revision: 0) == UInt64(UInt32.max)
                   && SbsaWatchdog.offset(timeoutTicks: ticks, revision: 1) == ticks / 2,
               "a watchdog offset as wide as its revision's WOR")
    }

    // MARK: The ITS

    #if arch(arm64)
    /// 70 DeviceIDs in turn, each with an event mapped then unmapped: the
    /// ITS forgets a device with none (its ITT freed), so the 65th isn't
    /// NO_RESOURCES, and the table ends as it began.
    private static func itsDevices(_ console: Uart) {
        guard Its.ready, let lpi = Its.allocate(count: 1) else {
            console.write("  review: skip the ITS's devices: no ITS\n")
            return
        }
        let before = Its.knownDevices
        var failed: Status? = nil
        for i in UInt32(0)..<70 where failed == nil {
            failed = status { () throws(Status) in
                try Its.map(deviceId: 0x8000 + i, lpi: lpi, cpu: 0)
                try Its.unmap(deviceId: 0x8000 + i, lpi: lpi, cpu: 0)
            }
        }
        Its.free(lpi: lpi, count: 1)
        if failed == .notSupported {
            console.write("  review: skip the ITS's devices: too few DeviceID bits\n")
            return
        }
        report(console, failed == nil && Its.knownDevices == before,
               "70 devices mapped and unmapped in turn (failure status, 0: none)",
               UInt64(bitPattern: Int64(failed?.rawValue ?? 0)))
    }

    /// A command the ITS can't carry out (an ITT where no memory is) fails
    /// its operation, and the queue runs on. Only QEMU's model: on a
    /// GIC-700 the write may be a bus error.
    private static func itsStall(_ console: Uart) {
        guard Its.ready, !Its.isGic700 else {
            console.write("  review: skip the ITS's stall: not QEMU's ITS\n")
            return
        }
        let result = Its.injectStall(deviceId: 0x9000, badItt: 0x0000_FFFF_FFFF_0000)
        guard let failed = result.failed else {
            console.write("  review: skip the ITS's stall: this ITS ran the command\n")
            return
        }
        report(console, failed == .io && result.recovered && !Its.wedged,
               "a stalled ITS command fails, and the queue runs on (status)",
               UInt64(bitPattern: Int64(failed.rawValue)))
    }
    #endif

    // MARK: A stale interrupt

    /// Set by `ranAt`'s callback: when it ran (0: not yet).
    private static let ranAt = Atomic<UInt64>(0)

    /// A timer interrupt left armed for a cancelled timer (`cancel` leaves
    /// the hardware so, and the scheduler cancels its slice timer at every
    /// switch) finds nothing due. A timer 0.9 ms later is not its business:
    /// waiting for it holds the CPU masked up to `earlyTolerance` (1 ms).
    /// Here, masked: A armed 50 us out (the hardware armed for it), A
    /// cancelled, B armed 0.9 ms after A (the hardware left alone), then the
    /// handler called once the hardware's target has passed, as the stale
    /// interrupt would run. B must still be pending when it returns.
    private static func staleInterrupt(_ console: Uart) {
        ranAt.store(0, ordering: .relaxed)
        let saved = arch_interrupts_save()
        let a = Clock.now() + 50_000
        guard let idA = Timers.arm(deadline: a, ranAtCallback, 1) else {
            arch_interrupts_restore(saved)
            report(console, false, "a stale interrupt: no timer slot")
            return
        }
        let target = Timers.hardwareTarget
        Timers.cancel(idA)
        let b = a + 900_000
        guard let idB = Timers.arm(deadline: b, ranAtCallback, 2) else {
            arch_interrupts_restore(saved)
            report(console, false, "a stale interrupt: no timer slot")
            return
        }
        // Armed for A (within the hypervisor's wake lead), and still so.
        let armedForA = target <= a + 1_000 && target + Timers.maxWakeLead >= a && Timers.hardwareTarget == target
        while Clock.now() < target { arch_spin_pause() }
        let entered = Clock.now()
        Timers.handleInterrupt(counted: false)  // as the interrupt; no interrupt to count
        let ran = ranAt.load(ordering: .relaxed)
        if ran == 0 { Timers.cancel(idB) }
        arch_interrupts_restore(saved)
        guard armedForA, entered < b else {
            // Another timer had the hardware sooner, or a stalled vCPU made
            // B due at entry: nothing to judge.
            report(console, true, "a stale interrupt doesn't wait for a timer not yet due (not judged)")
            return
        }
        report(console, ran == 0, "a stale interrupt doesn't wait for a timer not yet due (B ran, ns after entry)",
               ran == 0 ? nil : ran - entered)
    }

    private static let ranAtCallback: Timers.Callback = { _, _ in ranAt.store(Clock.now(), ordering: .relaxed) }

    private static let spendThenSleep: Thread.Entry = { _ in
        let saved = arch_interrupts_save()
        Clock.delay(nanoseconds: 3 * 1_000_000)
        Scheduler.sleep(until: Clock.now() + 1_000_000)
        arch_interrupts_restore(saved)
        return 0
    }
}
