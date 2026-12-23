// The support page (abi.h): one frame, filled at boot, mapped read-only into every domain at `address`. Time and the core count are read
// from it by user code, with no call.
import Synchronization

enum SupportPage {
    static let address: UInt64 = 0x7f_ffff_e000
    nonisolated(unsafe) static var frame: UInt64 = 0
    private static var page: UInt64 { unsafe frame }

    /// Boot, once, after the frame table and before any test counts frames: allocates and fills the page.
    static func install() {
        guard page == 0, let f = FrameTable.alloc() else { return }
        unsafe frame = f
        refresh()
        if Handoff.isPresent, Handoff.word(42) != 0 {                 // the wall clock: UTC seconds, and the counter they were read at
            Crucible.writeWord(page + 32, Handoff.word(42))
            Crucible.writeWord(page + 40, Handoff.word(43))
        }
    }
    /// The words that change (cores online) or are known late; domain creation calls it.
    static func refresh() {
        guard page != 0 else { return }
        Crucible.writeWord(page, 1)                                   // ATH_ABI_VERSION
        Crucible.writeWord(page + 8, UInt64(Crucible.coreCount))
        Crucible.writeWord(page + 16, Crucible.counterHz)
        Crucible.writeWord(page + 24, Crucible.counterKind)
        Crucible.writeWord(page + 64, FrameTable.total)               // the load words (below) start with the frames counted now
        Crucible.writeWord(page + 72, FrameTable.freeFrames)
    }
    // The wall clock: words 4 and 5, the UTC seconds at a value of the counter, and 6 their sequence, odd while they are written. One writer at a
    // time, under a lock no program can see; a reader reads again if the sequence was odd or has changed.
    private static func lockClock() { unsafe CoreWorld.lock(Crucible.pointer(FrameTable.headerWord(FrameTable.clockLock))) }
    private static func unlockClock() { unsafe CoreWorld.unlock(Crucible.pointer(FrameTable.headerWord(FrameTable.clockLock))) }

    /// SET_UTC (Hardware.swift, Trap function 5): it was `seconds` past 1970 when the counter read `counter`, which can't be to come. A step, either way.
    static func setUTC(seconds: UInt64, counter: UInt64) -> Status {
        guard page != 0 else { return .unsupported }
        guard seconds != 0, counter <= Crucible.counter() else { return .invalid }
        lockClock()
        let seq = Crucible.readWord(page + 48)
        Crucible.writeWord(page + 48, seq | 1)
        atomicMemoryFence(ordering: .releasing)                            // as in `note`
        Crucible.writeWord(page + 32, seconds); Crucible.writeWord(page + 40, counter)
        atomicMemoryFence(ordering: .releasing)
        Crucible.writeWord(page + 48, (seq | 1) + 1)
        unlockClock()
        return .ok
    }
    /// The two words as they are together, for the next kernel (a warm boot).
    static func utc() -> (seconds: UInt64, counter: UInt64)? {
        guard page != 0 else { return nil }
        lockClock(); defer { unlockClock() }
        return (Crucible.readWord(page + 32), Crucible.readWord(page + 40))
    }

    // The load words, which the kernel keeps and any program may read (no call): word 8 (offset 64) the frames in all, 9 the frames free, 10 the time they
    // were counted; then for each core, from offset 128, four words: a sequence (odd while it is written), the nanoseconds the core has spent running a
    // thread up to `since`, `since`, and 1 if it was running a thread at `since` (0 idle). A reader gets the core's busy time now as busy + (state ? now - since : 0),
    // and its load over an interval from two such readings; it re-reads if the sequence was odd or changed.
    static let maxLoadCores: UInt64 = 16
    static let memoryInterval: UInt64 = 250_000_000
    nonisolated(unsafe) private static var lastMemory: UInt64 = 0

    /// `core` begins or goes on running a thread (`busy`) or goes idle, at `now`. Only that core writes its words.
    static func note(core: Int, busy: Bool, now: UInt64) {
        guard page != 0, UInt64(core) < maxLoadCores else { return }
        let w = page + 128 + UInt64(core) * 32
        let seq = Crucible.readWord(w)
        let state = Crucible.readWord(w + 24)
        let since = Crucible.readWord(w + 16)
        Crucible.writeWord(w, seq | 1)
        atomicMemoryFence(ordering: .releasing)                            // the odd sequence is seen before any word it covers changes
        if state == 1, now > since { Crucible.writeWord(w + 8, Crucible.readWord(w + 8) + (now - since)) }
        Crucible.writeWord(w + 16, now)
        Crucible.writeWord(w + 24, busy ? 1 : 0)
        atomicMemoryFence(ordering: .releasing)                            // the words are seen before the even sequence that ends them
        Crucible.writeWord(w, (seq | 1) + 1)
    }

    /// The memory words, counted again at most every 250 ms (a tick on the first core calls it).
    static func updateMemory(now: UInt64) {
        guard unsafe page != 0, unsafe now - lastMemory >= memoryInterval || lastMemory == 0 else { return }
        unsafe lastMemory = now
        Crucible.writeWord(page + 64, FrameTable.total)
        Crucible.writeWord(page + 72, FrameTable.freeFrames)
        Crucible.writeWord(page + 80, now)
    }

    /// Maps the page read-only into a fresh address space. It is in no list of mappings: `Domain.place` keeps every mapping off it.
    static func map(into root: UInt64) {
        guard page != 0 else { return }
        refresh()
        _ = Crucible.map(root, address, page, .read, tableFrame: { FrameTable.alloc() })
    }
}
