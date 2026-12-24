// [BM] The ids a machine tags its cached translations with (arm64's ASIDs): one for each address space that exists, given back when it goes, so
// a machine may start domains for as long as it runs. There is no generation: an id is reused only after every core has dropped what it
// cached under it, once, at the end of its address space, and the switch path does nothing. (A generation would allow more live address spaces
// than ids, at a flush of every core at each rollover. Ids are not what runs out: a CPU with 16-bit ids has more than the domain arena
// holds. With 8-bit ones the 256th live address space is refused, as a domain past the arena's end is.)
//
// Why a reused id finds nothing old. A core makes translations under an id only while its root register holds it, speculative walks included.
//   1. No core's does when `retire` begins: a core leaves the root before the thread that ran on it can be seen as stopped (`Scheduler.leave`
//      goes to the boot address space, whose id is 0, and synchronises, before it stores the thread's state or queues it), and a domain
//      is reaped only after its last thread was counted out, or by a core that has itself gone to the boot address space (`Domain.reap`). The
//      count and the locks order the two cores, so the switch is before the reap; and nothing picks a thread of a dead domain.
//   2. `flush` then drops, on every core, all entries of the id, the cached upper levels of a walk included, and waits until every access and walk
//      that used one is done. After it no core holds any, and none can make one.
//   3. `release` gives the table frames back, and last the id becomes free. The next owner's take of it sees the flush done (the lock).
// An unmap that another core makes late, by the old root, drops an entry too many of the new owner's: harmless.
//
// The lowest free id is given first, so an id is reused at once: a wrong order shows in the first few programs, not after 65 536.
// The record is `words` words, zero to start with: the lock (a leaf), then a bit for each id that is out. Tests: kernel/tests/AddressSpaceIdsTests.swift.

struct AddressSpaceIds {
    /// Twice what the largest domain arena holds (4087, ArenaSizes), for the address spaces being made or ended beside it.
    static let capacity: UInt64 = 8192
    private static let maps = 128
    static let words = 1 + maps
    var storage = InlineArray<129, UInt64>(repeating: 0)

    /// An id from 1 up (0 is the boot tables'), below `limit`, the ids the machine has; `nil` when all are out. At most 128 words are read.
    static func take(_ at: UnsafeMutableRawPointer, limit: UInt64) -> UInt64? {
        unsafe CoreWorld.lock(at)
        defer { unsafe CoreWorld.unlock(at) }
        var w = 0
        while w < maps {
            let p = unsafe at + 8 + w * 8
            let out = unsafe p.load(as: UInt64.self) | (w == 0 ? 1 : 0)
            if out != ~0 {
                let bit = UInt64((~out).trailingZeroBitCount), id = UInt64(w) * 64 + bit
                guard id < limit else { return nil }
                unsafe p.storeBytes(of: out | 1 << bit, as: UInt64.self)
                return id
            }
            w += 1
        }
        return nil
    }

    /// The end of the address space `id` tags, which no core is on: every core drops its translations (`flush`, which returns when they have),
    /// then its tables go (`release`), and only then may the id be another's.
    static func retire(_ at: UnsafeMutableRawPointer, _ id: UInt64, flush: () -> Void, release: () -> Void) {
        flush()
        release()
        unsafe giveBack(at, id)
    }

    /// An id no core has run under is free again.
    static func giveBack(_ at: UnsafeMutableRawPointer, _ id: UInt64) {
        guard id != 0, id < capacity else { return }
        unsafe CoreWorld.lock(at)
        let p = unsafe at + 8 + Int(id / 64) * 8
        unsafe p.storeBytes(of: p.load(as: UInt64.self) & ~(1 << (id % 64)), as: UInt64.self)
        unsafe CoreWorld.unlock(at)
    }
}
