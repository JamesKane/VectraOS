// [BM] The stuck report (core/Watchdog.swift): `athanor.watchdog=SECONDS` on the command line starts it
// (`athanor.watchdog.every=SECONDS` has it made again, that long after each); when it is due every thread that has not
// exited is listed on the console with its state, what it waits on and its counter, and each core with what it runs.

func watchdogStart() {
    unsafe Kernel.shortageBegins = { domain in
        console {
            putsRaw("athanor: out of memory: no frame of "); putDecRaw(FrameTable.total); putsRaw(" is free for domain "); putDecRaw(Domain.selfIndex(domain)); putsRaw("\n")
        }
    }
    unsafe Full.begins = { kind, domain, table in sayFull(kind, domain: domain, table: table) }
#if arch(arm64)
    if watchdogArmed() { Watchdog.refreshing { kickWatchdog() } }                              // a machine with no SBSA watchdog wakes for nothing
#endif
    Watchdog.watchLockups { core, thread, ending, late in lockupReport(core: core, thread: thread, ending: ending, late: late) }
    guard let seconds = commandLineNumber("athanor.watchdog=") else { return }
    Watchdog.arm(after: seconds) { watchdogReport() }
}

/// An arena or a handle table is full (core/ArenaSizes.swift).
private func sayFull(_ kind: UInt32, domain: UInt64, table: UInt64) {
    console {
        putsRaw("athanor: full: ")
        let k = Kind(rawValue: kind) ?? .none
        if k == .none { putsRaw("domain "); putDecRaw(table); putsRaw(" holds all its "); putDecRaw(CapTable.limit); putsRaw(" handles") }
        else { putsRaw("all "); putDecRaw(Arena.capacity(Kernel.arena(k))); putsRaw(" "); putsRaw(plural(k)); putsRaw(" are in use") }
        putsRaw(" ("); if domain == 0 { putsRaw("the kernel") } else { putsRaw("domain "); putDecRaw(domain) }; putsRaw(" asked for one more)\n")
    }
}

/// The objects of a kind, in a line of the console.
private func plural(_ k: Kind) -> StaticString {
    switch k {
    case .domain: return "domains"
    case .thread: return "threads"
    case .schedContext: return "scheduling contexts"
    case .memory: return "Memories"
    case .endpoint: return "endpoints"
    case .signal: return "signals"
    case .waitSet: return "wait sets"
    case .doorbell: return "doorbells"
    case .window: return "windows"
    case .line: return "lines"
    case .stream: return "streams"
    case .trap: return "traps"
    case .lease: return "leases"
    default: return "objects"
    }
}

/// How many objects of each kind the machine can hold, once the arenas are made.
func reportArenas() {
    console {
        var frames: UInt64 = 0
        putsRaw("athanor: room for ")
        let kinds: InlineArray<13, Kind> = [.memory, .signal, .doorbell, .endpoint, .waitSet, .thread, .schedContext, .domain, .lease, .window, .line, .stream, .trap]
        for n in kinds.indices {
            let a = Kernel.arena(kinds[n])
            if n != 0 { putsRaw(", ") }
            putDecRaw(Arena.capacity(a)); putsRaw(" "); putsRaw(plural(kinds[n])); frames += Arena.frames(a)
        }
        putsRaw(" ("); putDecRaw(frames * 4); putsRaw(" KiB)\n")
    }
}

/// Whether `word` is on the command line (it may go on: `athanor.panic=masked` is found in `athanor.panic=masked2`).
func commandLineHas(_ word: StaticString) -> Bool {
    guard let h = HandoffSummary.read(), h.cmdline != 0 else { return false }
    let n = UInt64(word.utf8CodeUnitCount)
    var at: UInt64 = 0
    while at + n <= h.cmdlineLength {
        var k: UInt64 = 0
        while k < n, unsafe HandoffSummary.byte(h.cmdline + at + k) == word.utf8Start[Int(k)] { k += 1 }
        if k == n, at == 0 || HandoffSummary.byte(h.cmdline + at - 1) == UInt8(ascii: " ") { return true }
        at += 1
    }
    return false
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
                        case .address: putsRaw(" on an address "); putHexRaw(Thread.blockedOn(t) & ~(3 << 62))
                        case .signal: putsRaw(" on a signal"); waitedObject(t, .signal); putsRaw(", for bits "); putHexRaw(Thread.waitMask(t))
                        case .call: putsRaw(" in a call"); waitedObject(t, .endpoint)
                        case .receive: putsRaw(" receiving"); waitedObject(t, .endpoint)
                        case .waitSet: putsRaw(" on a wait set"); waitedObject(t, .waitSet)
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
    if let every = commandLineNumber("athanor.watchdog.every="), every > 0 { Watchdog.arm(after: every) { watchdogReport() } }
}

/// Which object the blocked thread waits on: its number, and the domain that made it (0: the kernel). One that ended meanwhile is not named.
private func waitedObject(_ t: UInt64, _ kind: Kind) {
    let base = Kernel.arena(kind), i = Thread.waitIndex(t)
    guard i < Arena.capacity(base), !Arena.isFree(base, i) else { return }
    let owner = Arena.owner(base, i)
    putsRaw(", number "); putDecRaw(i); putsRaw(" of domain "); if owner == 0 { putsRaw("none") } else { putDecRaw(owner - 1) }
}

/// A core has stopped (core/Watchdog.swift): what it runs, the domain it is ending if it is at that (then it mostly runs no thread, `t` 0), and the
/// device memory that domain, or else the thread's, maps: the likeliest cause (a device read that never completes). On the console and in the panic
/// record, before the SBSA watchdog resets the machine. Read without the domain's lock: the stopped core may hold it. The thread's own registers
/// are on the stopped core, so its pc is not known.
func lockupReport(core: Int, thread t: UInt64, ending: UInt64, late: UInt64) {
    guard t != 0 || ending != 0 else { return }                                                  // it went on between the look and the report
    let d = ending != 0 ? ending : Thread.domain(t)
    console {
        putsRaw("athanor: lockup: core "); putDecRaw(UInt64(core))
        if ending != 0 {
            putsRaw(" ends domain "); putDecRaw(Domain.selfIndex(d)); putsRaw(" and has got no further for "); putDecRaw(late / 1_000_000)
            putsRaw(" ms; it runs ")
        } else {
            putsRaw(" has taken no tick for "); putDecRaw(late / 1_000_000); putsRaw(" ms past its slice; it runs ")
        }
        if t == 0 { putsRaw("no thread\n") }
        else { putsRaw("thread "); putDecRaw(Thread.selfIndex(t)); putsRaw(" of domain "); putDecRaw(Domain.selfIndex(Thread.domain(t))); putsRaw("\n") }
    }
    let n = min(Domain.mappingCount(d), Domain.capacity)
    var k = n, shown: UInt64 = 0, device: UInt64 = 0
    while k > 0 {                                                                                // from the highest address down
        k -= 1
        if let m = MappingList.entry(Domain.list(d), k), m.access.isDevice {
            device += 1
            if shown < 16 {
                shown += 1
                console {
                    putsRaw("athanor: lockup: domain "); putDecRaw(Domain.selfIndex(d)); putsRaw(" maps device memory at physical "); putHexRaw(m.offset << 12)
                    putsRaw(", "); putDecRaw(m.pages); putsRaw(" pages at "); putHexRaw(m.va); putsRaw(", window "); putDecRaw(m.lease >> 32); putsRaw("\n")
                }
            }
        }
    }
    console {
        putsRaw("athanor: lockup: domain "); putDecRaw(Domain.selfIndex(d)); putsRaw(" maps "); putDecRaw(device); putsRaw(" device ranges")
        putsRaw(device > shown ? " (the highest 16 shown)" : ""); putsRaw("; kept in the panic record\n")
    }
    PanicRecord.write()
}
