// [BM] How many objects of each kind the machine can hold (design 07 §4, K.40), and what is said when that, or a domain's handle table, is full.
//
// The arenas are made once, at boot, and never grow: one contiguous run of frames a kind, sized by the machine's RAM. A frame holds 64 slots of
// 64 bytes. The floor is 8 frames (510 objects) a kind, on however small a machine. By kind:
//   - Memory, Signal, Doorbell, Endpoint, Wait_Set: a frame for every 16 MiB of RAM (a slot for every 256 KiB). A session has several of these, and a
//     server many sessions. At most 1024 frames, 65,407 objects, reached at 16 GiB: a lease's notice names its signal in 16 bits (LeaseNotices).
//     Wait_Set stops at 256 frames, 16,351: a thread waits on one at a time.
//   - Thread, Sched_Context: a frame for every 32 MiB, at most 32 frames, 2043 threads. Lists of threads are walked under a spin lock with
//     interrupts masked (a core's deadlines, a priority level's queue when a context is reconfigured, a signal's
//     waiters, an address's), so this number is
//     the bound on that work. (The sampler's thread number has 12 bits, too: 4095 would be its end.)
//   - Domain: a frame for every 64 MiB, at most 16 frames, 1021 domains. There are twice as many address-space ids (AddressSpaceIds); a machine
//     with 8-bit ones has 255.
//   - Lease, Window, Line, Stream, Trap: always the floor. Windows and leases are looked through whole under their tables' locks, whose tables have
//     511 entries (WindowTable, LeaseNotices; Lines has 512 budgets), and there are 252 vectors for lines.
// The cost, slots only (an object's own record is a frame, taken when it is made): 1.7 MiB with 1 GiB of RAM, 5.5 MiB with 4, 17.5 MiB with 16 or more.
//
// Nothing walks the slots that are not taken: each arena has a bit for every slot (Arena), 1022 words of them at most.

enum ArenaSizes {
    /// The frames of the smallest arena.
    static let floor: UInt64 = 8

    /// The frames of the arena of `kind` on a machine with `ram` frames of RAM.
    static func frames(_ kind: Kind, ram: UInt64) -> UInt64 {
        let per: UInt64, most: UInt64
        switch kind {
        case .memory, .signal, .doorbell, .endpoint: per = 4096; most = 1024
        case .waitSet: per = 4096; most = 256
        case .thread, .schedContext: per = 8192; most = 32
        case .domain: per = 16384; most = 16
        default: return floor
        }
        return min(max((ram + per - 1) / per, floor), most)
    }

    /// Makes the arena of `kind`. RAM in pieces may have no run that long: the longest half of a half that there is, down to the floor. 0: not that.
    static func make(_ kind: Kind, ram: UInt64) -> UInt64 {
        var n = frames(kind, ram: ram)
        while true {
            if let f = FrameTable.allocRun(n) { return Arena.format(at: f, bytes: n * FrameTable.pageBytes, kind: kind) == nil ? 0 : f }
            guard n > floor else { return 0 }
            n = max(n / 2, floor)
        }
    }
}

/// An arena or a handle table found full: said on the console once, and again only after an eighth of it has been free. Who finds it may hold an
/// endpoint's lock, so it is only noted, in the core's scheduler record (word 365), and told as the core leaves the kernel (`Kernel.enter`).
/// The note: the arena's kind (0: a handle table) + 1, the domain that asked (its arena index + 1, 0 none) << 8, the table's domain (the same) << 32.
enum Full {
    private static let wNote: UInt64 = 365

    /// `false`: not taken (the core has one untold, or there are no cores yet), so it is to be noted the next time.
    static func note(kind: Kind, table: UInt64 = 0) -> Bool {
        let c = Crucible.currentCore
        guard c < Scheduler.coreCount else { return false }
        let at = Scheduler.rec(c) + wNote * 8, t = Scheduler.current(c)
        guard Crucible.readWord(at) == 0 else { return false }
        Crucible.writeWord(at, UInt64(kind.rawValue) + 1 | (t == 0 ? 0 : Domain.selfIndex(Thread.domain(t))) << 8 | table << 32)
        return true
    }

    /// Told of it: the kernel's own code says it on the console. The kind (`.none`: the handle table of domain `table`) and the domain that asked, both
    /// an arena index + 1, as the console names a domain, 0 for none.
    nonisolated(unsafe) static var begins: (@convention(c) (UInt32, UInt64, UInt64) -> Void)?

    static func tell(_ core: Int) {
        let at = Scheduler.rec(core) + wNote * 8, n = Crucible.readWord(at)
        guard n != 0 else { return }
        Crucible.writeWord(at, 0)
        unsafe begins?(UInt32(truncatingIfNeeded: n & 0xff) - 1, n >> 8 & 0xff_ffff, n >> 32)
    }
}
