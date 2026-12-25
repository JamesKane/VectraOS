// [BM] The trap's one upcall (07 §5.1): the machine saved the running thread's registers in a frame on this core's kernel stack and calls
// `Kernel.enter`; whatever the frame holds on return is what the core resumes. A switch copies the frame into the thread's own record
// and loads the next thread's registers over it, so the kernel keeps no stack per thread. The machine's part (taking the interrupt,
// the timer, the TTBR0 write) is the Crucible's; the policy (calls, faults, preemption, exit) is here and runs on the host.
//
// Not yet: a fault that cannot be filled ends the thread (slice 8's fault endpoint and `domain_kill` do better), and a core with
// nothing to run returns `.idle` for the machine to wait.

enum Cause {
    case call                       // an `svc` or `syscall`: the number and arguments are in the frame
    case tick                       // the timer: the running thread's slice is over
    case fault(address: UInt64, write: Bool, translation: Bool = true, syndrome: UInt64 = 0)   // translation: the page was missing (else a permission fault: never fillable)
    case kick                       // another core asked this one to look again: a kill, a stop, or a wake that outranks what runs here
}
enum Resume { case resume, idle }

enum Kernel {
    /// One arena per kind (frames the caller gives); `arena(kind)` is the base. Kinds without one answer 0.
    nonisolated(unsafe) static var arenaTable: UInt64 = 0
    // The counters are words of the arena table, counted atomically: every core takes traps.
    static var exits: UInt64 { Crucible.readWord(unsafe arenaTable + 32 * 8) }
    static var preemptions: UInt64 { Crucible.readWord(unsafe arenaTable + 33 * 8) }
    static var faultKills: UInt64 { Crucible.readWord(unsafe arenaTable + 34 * 8) }
    private static func count(_ word: UInt64) { _ = unsafe CoreWorld.fetchAdd(Crucible.pointer(unsafe arenaTable + word * 8), 1, .relaxed) }
    /// The exit code a thread gets when a fault cannot be filled.
    static let faultExit: UInt64 = 0xfa17_0000_0000_0000

    /// A Badge is a capability on an Endpoint, so it pins in the Endpoint's arena.
    static func arena(_ k: Kind) -> UInt64 { Crucible.readWord(unsafe arenaTable + UInt64((k == .badge ? Kind.endpoint : k).rawValue) * 8) }

    /// Makes an arena for each kind that has objects so far, sized by the machine (ArenaSizes.swift). `false` when a frame is missing.
    /// The exit code of a thread that a kill ended.
    static let killedExit: UInt64 = 0xdead << 48

    static func boot() -> Bool {
        guard let t = FrameTable.alloc() else { return false }
        guard Wait.boot() else { return false }
        guard Lines.boot() else { return false }
        for k in [Kind.domain, .memory, .thread, .schedContext, .endpoint, .signal, .waitSet, .doorbell, .lease, .window, .line, .stream, .trap] {
            let f = ArenaSizes.make(k, ram: FrameTable.total)
            guard f != 0 else { return false }
            Crucible.writeWord(t + UInt64(k.rawValue) * 8, f)
        }
        unsafe arenaTable = t
        guard CallStatuses.boot() else { return false }
        return true
    }

    fileprivate static func copy(from: UInt64, to: UInt64) {
        var i: UInt64 = 0
        while i < UInt64(Crucible.frameWords) { Crucible.writeWord(to + i * 8, Crucible.readWord(from + i * 8)); i += 1 }
    }

    /// The next thread to run on `core`, loaded over `frame`, its address space made current; `.idle` when nothing is ready.
    fileprivate static func switchTo(_ core: Int, frame: UInt64) -> Resume {
        guard let t = Scheduler.pickNext(core) else {
            SupportPage.note(core: core, busy: false, now: Crucible.nanoseconds())
            Crucible.activateBoot(); Deadlines.beginSlice(core, now: 0); return .idle
        }
        let started = Scheduler.pickedAt(core)
        if Thread.pendingCall(t) != 0 {                                                          // back from a call it blocked in: its status is set now
            CallStatuses.note(Thread.pendingCall(t) - 1, Crucible.result(Thread.registers(t), 0)); Thread.setPendingCall(t, 0)
        }
        SupportPage.note(core: core, busy: true, now: started)
        if !Scheduler.carries(core) { Deadlines.beginSlice(core, now: started) }
        copy(from: Thread.registers(t), to: frame)
        Crucible.activate(Domain.root(Thread.domain(t)))
        Crucible.loadPorts(IoPorts.slot(Thread.domain(t)))                                      // its domain's I/O ports, or none (amd64)
        Crucible.setThreadPointer(Thread.tls(t))
        Crucible.restoreFP(Thread.fpArea(t))
        return .resume
    }

    /// The core's timer fired, in a thread or in idle: the stuck report if it is due (an idle core 0 must make it too: it arms the timer
    /// for it, so without this its idle loop would only wake again and again), then the waits whose deadline has come.
    static func expire(_ core: Int) { Watchdog.tick(core); Deadlines.expire(core, now: Crucible.nanoseconds()) }

    static func enter(core: Int, cause: Cause, frame: UInt64) -> Resume {
        let r = handle(core, cause, frame)
        Full.tell(core)                                                                                  // no lock is held here
        return r
    }
    private static func handle(_ core: Int, _ cause: Cause, _ frame: UInt64) -> Resume {
        let cur = Scheduler.current(core)
        if case .tick = cause {
            if core == 0 { SupportPage.updateMemory(now: Crucible.nanoseconds()) }
            if cur != 0 { Sample.tick(core: core, domain: Thread.domain(cur), thread: cur, frame: frame) }
            expire(core)
        }
        if cur != 0, Thread.killed(cur) { return end(core, cur, frame, code: killedExit) }
        let looks: Bool                                                                                  // a tick or a kick: the core looks again
        switch cause { case .tick, .kick: looks = true; default: looks = false }
        if looks, cur != 0, Thread.stopCount(cur) > 0 {                                                 // stopped while it ran: back to the queue, where it is parked
            copy(from: frame, to: Thread.registers(cur))
            Scheduler.leave(core, requeue: true, ticks: Thread.slice(cur))
            return switchTo(core, frame: frame)
        }
        if case .kick = cause {
            guard cur != 0 else { return switchTo(core, frame: frame) }                                  // an idle core: whatever was queued for it
            return outranked(core, cur, frame)
        }
        guard cur != 0 else { return .idle }
        switch cause {
        case .kick: return .resume                                                                       // handled above
        case .tick:
            count(33)
            if Crucible.nanoseconds() < Deadlines.sliceEnd(core), Scheduler.queued(core) == 0 { return .resume }     // a deadline's tick, not the slice's end
            copy(from: frame, to: Thread.registers(cur))
            Scheduler.leave(core, requeue: true, ticks: Thread.slice(cur))
            return switchTo(core, frame: frame)
        case .fault(let address, let write, let translation, let syndrome):
            let dom = Thread.domain(cur)
            let found: Domain.Touch = translation ? Domain.touch(dom, address & ~4095, want: write ? .write : .read) : .none
            if case .filled = found { return .resume }
            count(34)
            copy(from: frame, to: Thread.registers(cur))                                          // the registers a handler reads and changes
            var delivered = false
            switch found {
            case .bus, .noMemory:
                if case .noMemory = found { tellShortage(dom) }
                let kind: UInt64 = if case .bus = found { 3 } else { 7 }
                delivered = Ipc.fault(me: cur, core: core, translation: true, write: write, address: address, syndrome: syndrome, kind: kind)
            case .page(let index, let generation, let badge, let page):
                if !Ipc.made(by: dom, index: index, generation: generation) {                              // a domain does not page its own memory
                    delivered = Ipc.fault(me: cur, core: core, translation: true, write: write, address: address, syndrome: syndrome,
                                          pager: (index, generation, badge, page))
                }
                if !delivered { delivered = Ipc.fault(me: cur, core: core, translation: true, write: write, address: address, syndrome: syndrome, kind: 3) }
            case .none, .filled:
                delivered = Ipc.fault(me: cur, core: core, translation: translation, write: write, address: address, syndrome: syndrome)
            }
            if delivered {
                return switchTo(core, frame: frame)
            }
            Domain.kill(Thread.domain(cur), code: faultExit | address)                               // nobody to tell: the domain ends (design 01 section 6)
            return end(core, cur, frame, code: faultExit | address)
        case .call:
            if let ipc = ipcCall(core, cur, frame) { return ipc }
            if Crucible.callNumber(frame) == UInt64(Call.sched.rawValue), arg(frame, 0) == 3 {      // sched YIELD: to the back of its level
                Crucible.setResult(frame, 0, 0)
                copy(from: frame, to: Thread.registers(cur))
                CallStatuses.note(UInt64(Call.sched.rawValue), 0)
                Scheduler.yield(core, now: Crucible.nanoseconds())
                return switchTo(core, frame: frame)
            }
            let r = Syscall.dispatch(table: Domain.capTable(Thread.domain(cur)), arena: arena, number: Crucible.callNumber(frame),
                                     arg(frame, 0), arg(frame, 1), arg(frame, 2), arg(frame, 3), arg(frame, 4), arg(frame, 5), caller: cur, domain: Thread.domain(cur))
            if let code = r.endsCaller { return end(core, cur, frame, code: code) }
            if Thread.killed(cur) { return end(core, cur, frame, code: killedExit) }                 // a call that killed its own domain
            let number = Crucible.callNumber(frame)
            if let w = r.waitsOn {
                copy(from: frame, to: Thread.registers(cur))                                     // the thread's registers, with a result for its wake
                Crucible.setResult(Thread.registers(cur), 0, 0)
                Thread.setPendingCall(cur, number + 1)                                           // before it can be woken: another core may pick it at once
                switch Wait.wait(domain: Thread.domain(cur), address: w.address, expected: w.expected, deadline: w.deadline, thread: cur, core: core) {
                case .blocked:                                                                    // `cur` is anyone's now: not a word of it is read
                    return switchTo(core, frame: frame)
                case .changed: Crucible.setResult(frame, 0, UInt64(Status.wouldBlock.rawValue))
                case .invalid: Crucible.setResult(frame, 0, UInt64(Status.invalid.rawValue))
                case .timedOut: Crucible.setResult(frame, 0, UInt64(Status.timedOut.rawValue))
                }
                Thread.setPendingCall(cur, 0)
                CallStatuses.note(number, Crucible.result(frame, 0))
                return .resume
            }
            CallStatuses.note(number, UInt64(r.status.rawValue))
            if r.status == .noMemory { tellShortage(Thread.domain(cur)) }
            Crucible.setResult(frame, 0, UInt64(r.status.rawValue)); Crucible.setResult(frame, 1, r.r1)
            Crucible.setResult(frame, 2, r.r2); Crucible.setResult(frame, 3, r.r3); Crucible.setResult(frame, 4, r.r4)
            if Sample.pointAsked(core) { Sample.tick(core: core, domain: Thread.domain(cur), thread: cur, frame: frame, force: true) }
            return outranked(core, cur, frame)
        }
    }

    /// Told of the first call or fault of a shortage of frames, with the record of the domain it came from: the kernel's own code says it on the console.
    nonisolated(unsafe) static var shortageBegins: (@convention(c) (UInt64) -> Void)?
    private static func tellShortage(_ domain: UInt64) {
        if FrameTable.shortage(now: Crucible.nanoseconds()) { unsafe shortageBegins?(domain) }
    }

    /// The running thread goes on unless a thread queued on this core outranks it: a kick, or a call that woke one here (a wake queued on
    /// this core kicks nobody, so the call's own return is where the core looks again). Nothing outranks it: the slice goes on.
    private static func outranked(_ core: Int, _ cur: UInt64, _ frame: UInt64) -> Resume {
        guard Scheduler.outranked(core) else { return .resume }
        count(33)
        copy(from: frame, to: Thread.registers(cur))                                             // with the call's results, if it was a call
        Scheduler.yield(core, now: Crucible.nanoseconds())                                      // charged what it used, to the back of its level
        return switchTo(core, frame: frame)
    }

    private static func end(_ core: Int, _ t: UInt64, _ frame: UInt64, code: UInt64) -> Resume {
        count(32)
        Thread.setExit(t, code)
        Scheduler.leave(core, requeue: false, as: .exited, ticks: Thread.slice(t))
        Threads.ended(t)
        return switchTo(core, frame: frame)
    }

    /// The first thread of a core: its registers are loaded over `frame`. `.idle` when nothing is ready.
    static func begin(core: Int, frame: UInt64) -> Resume { switchTo(core, frame: frame) }
}

extension Kernel {
    /// Ends every object the arenas hold and gives the arenas back (test teardown; a running kernel never does this).
    static func teardown() {
        for k in [Kind.thread, .waitSet, .doorbell, .signal, .endpoint, .schedContext, .memory, .lease, .window, .line, .stream, .trap, .domain] {
            let base = arena(k)
            var next = Arena.next(base, 0)
            while let i = next {
                let data = Arena.data(base, i)
                if k == .thread { Thread.setState(data, .exited); Arena.endHold(base, i, data: data) }       // a thread that ran is not freed otherwise
                if k == .domain { Domain.reap(data) }
                if let g = Arena.liveGeneration(base, i) { Arena.destroy(base, i, generation: g) }
                next = Arena.next(base, i + 1)
            }
            let frames = Arena.frames(base)
            var fr: UInt64 = 0
            while fr < frames { FrameTable.free(base + fr * 4096); fr += 1 }
        }
        CallStatuses.shutdown()
        FrameTable.free(unsafe arenaTable)
        Lines.shutdown()
        Wait.shutdown()
    }
}

// MARK: the IPC calls (they sleep and switch, so they live here, not in the dispatcher)
extension Kernel {
    private static func arg(_ frame: UInt64, _ i: UInt64) -> UInt64 { Crucible.argument(frame, Int(i)) }

    /// Makes `t` known to the arena of threads (a reply token names it there). Threads made by `thread_create` already are.
    static func register(_ t: UInt64) -> Bool {
        guard let made = Arena.allocate(arena(.thread), data: t) else { return false }
        Thread.setSelf(t, index: made.index, generation: made.generation)
        return true
    }

    private static func signalWait(_ core: Int, _ cur: UInt64, _ frame: UInt64) -> IpcOutcome {
        let table = Domain.capTable(Thread.domain(cur))
        let (s, e) = CapTable.resolve(table, Handle(raw: arg(frame, 0)), kind: .signal, need: .waitFor, arena: { arena($0) })
        guard s == .ok, let e else { return .result(status: s, r1: 0, r2: 0, r3: 0, r4: 0) }
        defer { Arena.unpin(arena(.signal), e.index) }
        return Signals.wait(Arena.data(arena(.signal), e.index), index: e.index, generation: e.objectGeneration, mask: arg(frame, 1), deadline: arg(frame, 2), me: cur, core: core)
    }

    private static func waitsetWait(_ core: Int, _ cur: UInt64, _ frame: UInt64) -> IpcOutcome {
        let table = Domain.capTable(Thread.domain(cur))
        let (s, e) = CapTable.resolve(table, Handle(raw: arg(frame, 0)), kind: .waitSet, need: .waitFor, arena: { arena($0) })
        guard s == .ok, let e else { return .result(status: s, r1: 0, r2: 0, r3: 0, r4: 0) }
        defer { Arena.unpin(arena(.waitSet), e.index) }
        return WaitSets.wait(set: Arena.data(arena(.waitSet), e.index), buffer: arg(frame, 1), capacity: arg(frame, 2), deadline: arg(frame, 3), me: cur, core: core)
    }

    private static func setIpcResult(_ frame: UInt64, _ s: Status, _ r1: UInt64, _ r2: UInt64, _ r3: UInt64, _ r4: UInt64) {
        Crucible.setResult(frame, 0, UInt64(s.rawValue)); Crucible.setResult(frame, 1, r1); Crucible.setResult(frame, 2, r2)
        Crucible.setResult(frame, 3, r3); Crucible.setResult(frame, 4, r4)
    }

    /// The four IPC calls, or `nil` when the frame's call is not one of them.
    private static func ipcCall(_ core: Int, _ cur: UInt64, _ frame: UInt64) -> Resume? {
        guard let call = Call(rawValue: UInt32(truncatingIfNeeded: Crucible.callNumber(frame))) else { return nil }
        let outcome: IpcOutcome
        switch call {
        case .ipcCall, .ipcRecv, .ipcReplyRecv, .ipcReply, .signalWait, .waitsetWait: copy(from: frame, to: Thread.registers(cur))        // the registers it sleeps with
        default: return nil
        }
        Thread.setPendingCall(cur, UInt64(call.rawValue) + 1)                                      // before it can be woken: another core may pick it at once
        switch call {
        case .ipcCall:
            outcome = Ipc.call(me: cur, core: core, handle: arg(frame, 0), buffer: arg(frame, 1), words: arg(frame, 2), tag: arg(frame, 3), replyWords: arg(frame, 4), deadline: arg(frame, 5))
        case .signalWait:
            outcome = signalWait(core, cur, frame)
        case .waitsetWait:
            outcome = waitsetWait(core, cur, frame)
        case .ipcRecv:
            outcome = Ipc.recv(me: cur, core: core, handle: arg(frame, 0), buffer: arg(frame, 1), capacity: arg(frame, 2), deadline: arg(frame, 3))
        case .ipcReply:
            outcome = .result(status: Ipc.reply(me: cur, token: arg(frame, 0), buffer: arg(frame, 1), words: arg(frame, 2), tag: arg(frame, 3)), r1: 0, r2: 0, r3: 0, r4: 0)
        default:                                                                                                      // ipc_reply_recv
            let s = Ipc.reply(me: cur, token: arg(frame, 1), buffer: arg(frame, 2), words: arg(frame, 3), tag: arg(frame, 4))
            outcome = s == .ok ? Ipc.recv(me: cur, core: core, handle: arg(frame, 0), buffer: arg(frame, 5), capacity: Thread.messageWords)
                               : .result(status: s, r1: 0, r2: 0, r3: 0, r4: 0)
        }
        switch outcome {
        case .blocked:
            return switchTo(core, frame: frame)
        case .result(let s, let r1, let r2, let r3, let r4):
            Thread.setPendingCall(cur, 0)
            CallStatuses.note(UInt64(call.rawValue), UInt64(s.rawValue))
            setIpcResult(frame, s, r1, r2, r3, r4)
            return outranked(core, cur, frame)
        }
    }
}
