// [BM] The TLB shootdown of a machine whose cores each invalidate for themselves (amd64): the core that changed an entry asks every other core to
// drop its translations and waits until each has. Generic over the machine (`ShootdownWorld`), so that the model checker runs the file the kernel
// compiles (kernel/tests/Model/ShootdownModel.swift).
//
// Each core has two counts: what was asked of it, and what it has served. The order is what makes it right:
//   - the entry is changed before the count goes up, so a core that sees the count sees the entry;
//   - a core reads the count, then flushes, then says it has served that count, so a request counted after its read is not answered by a flush
//     that may have come before the entry it is about;
//   - whoever waits, for the others here or for a lock, with its interrupts masked, serves what is asked of it meanwhile (`serve`), or two that
//     wait for each other wait for ever.
// Every other core is asked, whichever address space it is in: no record says who runs what, so there is none to be wrong.

protocol ShootdownWorld {
    static func asked(_ core: Int) -> UInt64
    static func served(_ core: Int) -> UInt64
    /// One more request of `core`, in one atomic step that no store before it comes after.
    static func ask(_ core: Int)
    /// Its interrupt, for a core in a program or asleep.
    static func interrupt(_ core: Int)
    static func setServed(_ core: Int, _ count: UInt64)
    /// This core drops every translation it holds.
    static func flush()
    /// Between two looks at what is waited for. The caller serves its own requests itself.
    static func pause()
}

enum Shootdown<W: ShootdownWorld> {
    /// Returns once each of the `cores` but `me` has flushed after this call began.
    static func everyOther(than me: Int, of cores: Int) {
        var c = 0
        while c < cores {                                                       // ask them all, then wait for each
            if c != me { W.ask(c); W.interrupt(c) }
            c += 1
        }
        c = 0
        while c < cores {
            if c != me { while W.served(c) < W.asked(c) { serve(me); W.pause() } }
            c += 1
        }
    }

    /// This core serves what has been asked of it: one flush answers every request counted before it.
    static func serve(_ me: Int) {
        let asked = W.asked(me)
        if W.served(me) < asked { W.flush(); W.setServed(me, asked) }
    }
}
