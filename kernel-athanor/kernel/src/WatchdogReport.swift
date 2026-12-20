// [BM] The stuck report (core/Watchdog.swift): `athanor.watchdog=SECONDS` on the command line starts it; when it is due every thread that has not
// exited is listed on the console with its state, what it waits on and its counter, and each core with what it runs.

func watchdogStart() {
    guard let seconds = commandLineNumber("athanor.watchdog=") else { return }
    Watchdog.arm(after: seconds) { watchdogReport() }
}

/// The decimal number after `key` on the command line, if the word is there.
func commandLineNumber(_ key: StaticString) -> UInt64? {
    guard let h = HandoffSummary.read(), h.cmdline != 0 else { return nil }
    let n = UInt64(key.utf8CodeUnitCount)
    var at: UInt64 = 0
    while at + n < h.cmdlineLength {
        var k: UInt64 = 0
        while k < n, unsafe HandoffSummary.byte(h.cmdline + at + k) == key.utf8Start[Int(k)] { k += 1 }
        if k == n, at == 0 || HandoffSummary.byte(h.cmdline + at - 1) == UInt8(ascii: " ") || HandoffSummary.byte(h.cmdline + at - 1) == 0 {
            var v: UInt64 = 0, digits = 0
            while at + n + UInt64(digits) < h.cmdlineLength {
                let c = HandoffSummary.byte(h.cmdline + at + n + UInt64(digits))
                guard c >= 0x30, c <= 0x39 else { break }
                v = v * 10 + UInt64(c - 0x30)
                digits += 1
            }
            return digits > 0 ? v : nil
        }
        at += 1
    }
    return nil
}

func watchdogReport() {
    console { putsRaw("athanor: stuck: the system has not ended; what runs:\n") }
    var c = 0
    while c < Scheduler.coreCount {
        let t = Scheduler.current(c)
        console {
            putsRaw("athanor: stuck: core "); putDecRaw(UInt64(c))
            if t == 0 { putsRaw(" idle, ") } else { putsRaw(" runs thread "); putDecRaw(Thread.selfIndex(t)); putsRaw(", ") }
            putDecRaw(Scheduler.queued(c)); putsRaw(" queued, "); putDecRaw(Deadlines.waiting(c)); putsRaw(" waiting with a deadline\n")
        }
        c += 1
    }
    let base = Kernel.arena(.thread)
    var i: UInt64 = 0
    while i < Arena.capacity(base) {
        if !Arena.isFree(base, i) {
            let t = Arena.data(base, i)
            let state = Thread.state(t)
            if state != .exited {
                console {
                    putsRaw("athanor: stuck: thread "); putDecRaw(Thread.selfIndex(t)); putsRaw(" of domain "); putDecRaw(Domain.selfIndex(Thread.domain(t)))
                    switch state {
                    case .created: putsRaw(": created")
                    case .ready: putsRaw(": ready")
                    case .running: putsRaw(": running")
                    default:
                        putsRaw(": blocked")
                        switch Thread.waitKind(t) {
                        case .address: putsRaw(" on an address")
                        case .signal: putsRaw(" on a signal")
                        case .call: putsRaw(" in a call")
                        case .receive: putsRaw(" receiving")
                        case .waitSet: putsRaw(" on a wait set")
                        case .throttle: putsRaw(" until its budget is refilled")
                        case .none: putsRaw(Thread.blockedOn(t) == Scheduler.parked ? ", stopped by a debugger" : " (other)")
                        }
                    }
                    putsRaw(", pc "); putHexRaw(Crucible.programCounter(Thread.registers(t))); putsRaw("\n")
                }
            }
        }
        i += 1
    }
}
