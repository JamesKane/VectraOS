// [BM] Ending threads from outside (domain_kill, design 01 §4, 10 §6): `kill` marks a thread and takes it out of whatever it waits on;
// it never runs again. A thread on a run queue is discarded when a core picks it (`Scheduler.pickNext`); one running on another core
// is kicked and ends at its next entry to the kernel (`Kernel.enter`); a blocked one is taken out of its object's queue and woken to
// be discarded. Whoever takes a thread out of an object's queue first wins (a waker or this), so a wait ends once; the waker that
// won may still be on its way to `Scheduler.wake` when this wakes the thread too, and the thread's claim lets only one of the two
// queue it. A call a server has taken is ended too: the call's serial moves on, so the server's reply finds it `Revoked`.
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

    /// A killed thread that is (going to be) blocked: out of the object's queue, then woken so a core discards it.
    static func unblock(_ t: UInt64) {
        if Thread.callState(t) == 2 { Thread.setCallState(t, 0); _ = Thread.nextCallSerial(t) }      // a server holds its call: its reply is Revoked
        _ = Deadlines.cancelWait(t)
        Deadlines.remove(t)
        _ = Scheduler.wake(t)                                                        // false if it was woken already: it is on a queue then
    }

    /// Thread `t` has ended (exited, or discarded): it gives up its hold on its slot, so its record may go here, the domain loses a thread, and
    /// the last one of a dying domain reaps it.
    static func ended(_ t: UInt64) {
        let d = Thread.domain(t)
        // Its slot goes with its last handle (`CapTable.living`): closed already, perhaps. The domain is there: this thread is still counted in it.
        if CapTable.counting(Domain.capTable(d)) { Arena.endUnheld(Kernel.arena(.thread), Thread.selfIndex(t), data: t) }
        Arena.endHold(Kernel.arena(.thread), Thread.selfIndex(t), data: t)
        if Domain.threadEnded(d) { Domain.reap(d) }
    }
}
