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
///   counter value at a time in a constant number of steps, whatever the
///   uptime. It steps one tick at a time past the shortfall of `ns_mult`'s
///   32 fractional bits, which grows with the time converted: every
///   hardware arm, interrupts masked, walks it.
/// - an overrun is an overrun however the thread leaves its budget: a
///   thread that blocks having spent a borrowed context's budget (an
///   interrupt's handoff) counts one on that context, as a preemption at
///   the slice timer does; so does a thread past its own context's budget
///   that sleeps. (InterruptSuite's "an overrun reported" lost its packet
///   so once, when the budget ran out where interrupts were masked.)
enum IrqTimeReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0
    private static var ms: UInt64 { 1_000_000 }

    static func run(_ console: Uart) {
        failures = 0
        console.write("  review: the counter runs at ")
        console.write(decimal: Clock.frequency)
        console.write(" Hz\n")
        clockInverse(console)
        overrunAtBlock(console)
        overrunAtSleep(console)
        staleInterrupt(console)
        guard failures == 0 else { panic("irq and time review: checks failed") }
        console.write("  review: interrupts' and time's findings all fixed\n")
    }

    /// This test's checks alone, with `croi.test=irqtime-review`.
    static func runAlone(_ console: Uart) {
        if !SelfTests.kernel, named("irqtime-review") { run(console) }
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
        let division = UInt64(1_000_000_000).dividingFullWidth(day.multipliedFullWidth(by: Clock.frequency))
        let exact = Clock.entryCounter + division.quotient + (division.remainder != 0 ? 1 : 0)
        let found = Clock.counter(atNanoseconds: day)
        let steps = found >= exact ? found - exact : 0
        report(console, found >= exact && steps <= 1, "a time a day out converts to a counter in a step (steps)", steps)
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
        Scheduler.locked { _ = Scheduler.block(on: queue, deadline: .max) }  // the handoff wakes it
        let saved = arch_interrupts_save()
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
        Timers.handleInterrupt()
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
