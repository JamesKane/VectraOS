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
    case fault(address: UInt64, write: Bool, translation: Bool = true)   // translation: the page was missing (else a permission fault: never fillable)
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

    static func arena(_ k: Kind) -> UInt64 { Crucible.readWord(unsafe arenaTable + UInt64(k.rawValue) * 8) }

    /// Makes an arena for each kind that has objects so far. `false` when a frame is missing.
    static func boot() -> Bool {
        guard let t = FrameTable.alloc() else { return false }
        guard Wait.boot() else { return false }
        for k in [Kind.domain, .memory, .thread, .schedContext] {
            guard let f = FrameTable.alloc(), Arena.format(at: f, bytes: 4096, kind: k) != nil else { return false }
            Crucible.writeWord(t + UInt64(k.rawValue) * 8, f)
        }
        unsafe arenaTable = t
        return true
    }

    private static func copy(from: UInt64, to: UInt64) {
        var i: UInt64 = 0
        while i < UInt64(Crucible.frameWords) { Crucible.writeWord(to + i * 8, Crucible.readWord(from + i * 8)); i += 1 }
    }

    /// The next thread to run on `core`, loaded over `frame`, its address space made current; `.idle` when nothing is ready.
    private static func switchTo(_ core: Int, frame: UInt64) -> Resume {
        guard let t = Scheduler.pickNext(core) else { return .idle }
        copy(from: Thread.registers(t), to: frame)
        Crucible.activate(Domain.root(Thread.domain(t)))
        return .resume
    }

    static func enter(core: Int, cause: Cause, frame: UInt64) -> Resume {
        let cur = Scheduler.current(core)
        guard cur != 0 else { return .idle }
        switch cause {
        case .tick:
            count(33)
            copy(from: frame, to: Thread.registers(cur))
            Scheduler.leave(core, requeue: true, ticks: Thread.slice(cur))
            return switchTo(core, frame: frame)
        case .fault(let address, let write, let translation):
            if translation, Domain.fault(Thread.domain(cur), address & ~4095, want: write ? .write : .read) { return .resume }
            count(34)
            return end(core, cur, frame, code: faultExit | address)
        case .call:
            let r = Syscall.dispatch(table: Domain.capTable(Thread.domain(cur)), arena: arena, number: Crucible.readWord(frame + 8 * 8),
                                     Crucible.readWord(frame), Crucible.readWord(frame + 8), Crucible.readWord(frame + 16),
                                     Crucible.readWord(frame + 24), Crucible.readWord(frame + 32), Crucible.readWord(frame + 40), caller: cur, domain: Thread.domain(cur))
            if let code = r.endsCaller { return end(core, cur, frame, code: code) }
            if let w = r.waitsOn {
                copy(from: frame, to: Thread.registers(cur))                                     // the thread's registers, with a result for its wake
                Crucible.setResult(Thread.registers(cur), 0, 0)
                switch Wait.wait(domain: Thread.domain(cur), address: w.address, expected: w.expected, thread: cur, core: core) {
                case .blocked: return switchTo(core, frame: frame)
                case .changed: Crucible.setResult(frame, 0, UInt64(Status.wouldBlock.rawValue)); return .resume
                case .invalid: Crucible.setResult(frame, 0, UInt64(Status.invalid.rawValue)); return .resume
                }
            }
            Crucible.setResult(frame, 0, UInt64(r.status.rawValue)); Crucible.setResult(frame, 1, r.r1)
            Crucible.setResult(frame, 2, r.r2); Crucible.setResult(frame, 3, r.r3)
            return .resume
        }
    }

    private static func end(_ core: Int, _ t: UInt64, _ frame: UInt64, code: UInt64) -> Resume {
        count(32)
        Thread.setExit(t, code)
        Scheduler.leave(core, requeue: false, as: .exited, ticks: Thread.slice(t))
        return switchTo(core, frame: frame)
    }

    /// The first thread of a core: its registers are loaded over `frame`. `.idle` when nothing is ready.
    static func begin(core: Int, frame: UInt64) -> Resume { switchTo(core, frame: frame) }
}

extension Kernel {
    /// Ends every object the arenas hold and gives the arenas back (test teardown; a running kernel never does this).
    static func teardown() {
        for k in [Kind.thread, .schedContext, .memory, .domain] {
            let base = arena(k)
            var i: UInt64 = 0
            while i < Arena.capacity(base) {
                if !Arena.isFree(base, i) {
                    let data = Arena.data(base, i)
                    if k == .thread { Thread.setState(data, .exited) }          // a thread that ran is not freed by a scrub otherwise
                    if k == .domain { Domain.destroy(data) }
                    Arena.destroy(base, i)
                }
                i += 1
            }
            FrameTable.free(base)
        }
        FrameTable.free(unsafe arenaTable)
        Wait.shutdown()
    }
}
