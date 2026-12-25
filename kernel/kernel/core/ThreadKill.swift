// [BM] Ending threads from outside (domain_kill, design 01 §4, 10 §6): `kill` marks a thread and takes it out of whatever it waits on;
// it never runs again. A thread on a run queue is discarded when a core picks it (`Scheduler.pickNext`); one running on another core
// is kicked and ends at its next entry to the kernel (`Kernel.enter`); a blocked one is taken out of its object's queue and woken to
// be discarded. Whoever takes a thread out of what it waits on OWES IT THE WAKE, and nobody else wakes it: a kill that finds it taken
// leaves it. So a blocked thread that a kernel step has in hand (a waker writing its results, a delivery, a reply) stays blocked and counted in its
// domain until that step wakes it, killed or not, and its domain, whose reap waits for the count, keeps its record, its table and its
// address space for the whole step: the step needs no pin for them. After the wake the thread and its domain may be gone.
// A call a server has taken is ended too: the call's serial moves on, so the server's reply finds it `Revoked`. A step has a call in hand from
// the moment it takes it (`Thread.callDelivering`, `callAnswering`), and the call's lock decides between it and a kill.
// Across cores the kill and the thread race: the kill stores the mark and then reads the state, a thread going to sleep or being
// picked stores the state and then reads the mark (both sequentially consistent), so one of them always sees the other.
// `ended` counts a thread out of its domain; the last thread of a dying domain reaps the domain.

enum Threads {
    static func kill(_ t: UInt64) {
        Thread.setKilled(t)                                                          // then the state: sequentially consistent (Thread.state)
        switch Thread.state(t) {
        case .created:
            if Thread.claim(t) { Thread.setState(t, .exited); ended(t) }             // else a start took it first: it is queued, discarded when picked
        case .exited, .ready:
            break                                                                    // ready: discarded when picked
        case .running:
            Crucible.kick(Thread.lastCore(t))                                        // it sees the mark at its next entry
        case .blocked:
            unblock(t)
        }
    }

    /// A killed thread that is blocked: out of what it waits on, then woken so a core discards it; or left to whoever took it out first.
    /// (A thread killed as it goes to sleep takes itself out, under the object's lock: `Ipc.submit`, `Signals.wait` and the like.)
    static func unblock(_ t: UInt64) {
        if Thread.blockedOn(t) == Scheduler.parked { _ = Scheduler.wake(t); return }     // a debugger's: a resume may wake it too, the claim decides
        Thread.lockCall(t)
        let served = Thread.callState(t) == Thread.callTaken                            // a server holds its call: its reply is Revoked
        if served { endCall(t) }
        Thread.unlockCall(t)
        if served || Deadlines.cancelWait(t) { _ = Scheduler.wake(t) }                  // else someone has it in hand, and wakes it
    }
    /// The call is over with no reply to come (its lock held).
    static func endCall(_ t: UInt64) { Thread.setCallState(t, Thread.callNone); _ = Thread.nextCallSerial(t) }

    /// The steps that have a call in hand (Ipc.swift): each ends with one of these, or wakes the client itself.
    /// The delivery's end: the server has its token, a reply is owed. If the client was killed meanwhile, or the token closed, the call ends here.
    static func delivered(_ t: UInt64) -> Bool {
        Thread.lockCall(t)
        let dropped = Thread.callState(t) == Thread.callDropped, killed = Thread.killed(t)
        if killed { endCall(t) } else if !dropped { Thread.setCallState(t, Thread.callTaken) }
        Thread.unlockCall(t)
        if killed { _ = Scheduler.wake(t) }
        return killed || !dropped
    }
    /// Takes the call `serial` to answer it: `over` if there is none, `taken` while another step has it (the token stays, in case that one is refused).
    enum Claim { case mine, taken, over }
    static func claimCall(_ t: UInt64, serial: UInt64) -> Claim {
        Thread.lockCall(t); defer { Thread.unlockCall(t) }
        guard Thread.callSerial(t) == serial else { return .over }
        switch Thread.callState(t) {
        case Thread.callTaken: Thread.setCallState(t, Thread.callAnswering); return .mine
        case Thread.callDelivering, Thread.callAnswering: return .taken
        default: return .over
        }
    }
    /// The answer was refused: the call is the token's again, or over if the client was killed meanwhile.
    static func unclaimCall(_ t: UInt64) {
        Thread.lockCall(t)
        let killed = Thread.killed(t)
        if killed { endCall(t) } else { Thread.setCallState(t, Thread.callTaken) }
        Thread.unlockCall(t)
        if killed { _ = Scheduler.wake(t) }
    }

    /// Thread `t` has ended (exited, or discarded): it gives up its hold on its slot, so its record may go here, the domain loses a thread, and
    /// the last one of a dying domain reaps it.
    static func ended(_ t: UInt64) {
        let d = Thread.domain(t)
        CpuTime<TimeWords>.ends(t, in: d)
        // Its slot goes with its last handle (`CapTable.living`): closed already, perhaps. The domain is there: this thread is still counted in it.
        if CapTable.counting(Domain.capTable(d)) { Arena.endUnheld(Kernel.arena(.thread), Thread.selfIndex(t), data: t) }
        Arena.endHold(Kernel.arena(.thread), Thread.selfIndex(t), data: t)
        if Domain.threadEnded(d) { Domain.reap(d) }
    }
}
