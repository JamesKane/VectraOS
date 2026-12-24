// [BM] The kernel's sampler (trace(6), trace(8)): while it is on, every core's timer tick that finds a thread running writes that thread's program counter
// as a record (kind 64) into the core's own ring of a trace region, which is a Memory the launcher made and the kernel holds a reference to. The region is
// laid out as trace(6) says (a header page; then one one-shot ring of 40-byte slots for each core), so the Memory's bytes are `kernel.trace` as they are.
// A core writes only its own ring, without a lock: it sets the slot's sequence to all ones, writes the record, sets the sequence to the cursor and
// publishes the cursor. `stop` clears `on` and waits until no core is inside `tick`, and only then lets go of the Memory.
// `start` and `stop` run one at a time, whichever cores call them, under one lock: a start finds what the last one set up either whole or over, never being
// changed. What they do under it has a fixed bound (512 pages of zeros; a core inside `tick` writes one record and takes no lock), and the Memory is let go after it.
// Only a user thread's counter is sampled: the kernel runs with interrupts masked and an idle core has no timer running.

enum Sample {
    static let maxCores = 16
    static let maxPages: UInt64 = 512
    static let sampleKind: UInt64 = 64
    static let slotSize: UInt64 = 40
    static let ringPreamble: UInt64 = 128 + 384                        // the trace header, then the one ring's lines and header

    /// Makes a region of `frames` (the Memory's, `pages` of them, page 0 the header) for `cores` rings and turns sampling on at `hz`. Needs at least one
    /// slot a core.
    static func start(frames: InlineArray<512, UInt64>, pages: UInt64, hz: UInt64, cores: Int, holding: (index: UInt64, generation: UInt64)) -> Bool {
        lock(); defer { unlock() }
        guard !on, let words = flagWords(), cores > 0, cores <= maxCores, pages >= UInt64(cores) + 1, pages <= maxPages, hz > 0, hz <= 20_000 else { return false }
        let ringPages = (pages - 1) / UInt64(cores)
        var slots: UInt64 = 1
        guard ringPages << 12 > ringPreamble + slotSize else { return false }
        while slots * 2 * slotSize <= (ringPages << 12) - ringPreamble { slots *= 2 }
        unsafe sampleFrames = frames
        unsafe sampleRingBytes = ringPages << 12
        unsafe sampleSlots = slots
        unsafe sampleCores = cores
        unsafe samplePeriod = 1_000_000_000 / hz
        unsafe sampleHolding = holding
        let now = Crucible.nanoseconds()
        var w: UInt64 = 0
        while w < pages << 9 { put(w * 8, 0); w += 1 }                          // a region of zeros (a recording before may have left records)
        put(0, 0x72746474 | 2 << 32)                                              // "tdtr", version 2
        put(8, 1_000_000_000)                                                     // the counter is nanoseconds
        put(16, now)
        put(24, UInt64(cores) << 32)                                              // process id 0, ring count
        unsafe put(32, sampleRingBytes)
        put(40, 4096)                                                             // the strings (none) and the first ring
        put(64, 4096)
        put(72, UInt64(cores))                                                    // rings claimed (low half), flags 0: one-shot
        var c = 0
        while c < cores {
            let r = ringOffset(c)
            put(r, 1_000_000_000); put(r + 8, now)
            put(r + 40, UInt64(c) << 32)                                          // mode 0 (one-shot), the cpu
            put(r + 48, 0x676e_6972)                                              // magic "ring", tid 0
            let h = r + 128 + 256
            put(h, 0x474e_5256 | 1 << 32 | 1 << 48)                              // "VRNG", version 1, OVERWRITE
            put(h + 8, slotSize | slots << 32)
            put(h + 16, 0x32435254)                                               // "TRC2"
            unsafe sampleNext[c] = now + samplePeriod
            unsafe sampleCursor[c] = 0
            c += 1
        }
        _ = unsafe NativeWorld.exchange(Crucible.pointer(words), 1, .acqRel)
        return true
    }

    /// The page that holds the flags: word 0 `on`, and for each core a line of its own, which says the core is inside `tick`. Made once, under the lock.
    static func flagWords() -> UInt64? {
        if unsafe sampleFlags == 0 { unsafe sampleFlags = FrameTable.alloc() ?? 0 }
        return unsafe sampleFlags == 0 ? nil : sampleFlags
    }
    static var on: Bool { unsafe sampleFlags != 0 && NativeWorld.load(Crucible.pointer(sampleFlags), .acquire) != 0 }
    static func busyWord(_ core: Int) -> UInt64 { unsafe sampleFlags + 128 + UInt64(core) * 128 }

    /// Turns sampling off, waits for the cores inside `tick`, and gives up the Memory.
    static func stop() {
        lock()
        guard on else { unlock(); return }
        _ = unsafe NativeWorld.exchange(Crucible.pointer(sampleFlags), 0, .acqRel)
        var c = 0
        while c < maxCores {
            while unsafe NativeWorld.load(Crucible.pointer(busyWord(c)), .acquire) != 0 { Crucible.relax() }
            c += 1
        }
        let held = unsafe sampleHolding
        unsafe sampleHolding = nil
        unlock()
        if let h = held { Arena.release(Kernel.arena(.memory), h.index, generation: h.generation) }           // its end may free every page
    }
    private static func lock() { unsafe withUnsafeMutablePointer(to: &sampleLock) { unsafe CoreWorld.lock(UnsafeMutableRawPointer($0)) } }
    private static func unlock() { unsafe withUnsafeMutablePointer(to: &sampleLock) { unsafe CoreWorld.unlock(UnsafeMutableRawPointer($0)) } }

    /// A call that starts or stops a recording asks for a sample at its own return (a call ends on the core it began on, so the mark is that core's), so a recording of a idle machine still holds one (and says who made it).
    static func askForPoint() { let c = Crucible.currentCore; if c < maxCores { unsafe sampleForced[c] = true } }
    /// Whether the call returning on `core` asked; once.
    static func pointAsked(_ core: Int) -> Bool {
        guard core < maxCores, unsafe sampleForced[core] else { return false }
        unsafe sampleForced[core] = false
        return true
    }

    /// When `core` next samples; 0 when sampling is off.
    static func next(_ core: Int) -> UInt64 { on && core < maxCores ? (unsafe sampleNext[core]) : 0 }

    /// A tick on `core` found `thread` of `domain` running at `frame`: the sample, if one is due.
    static func tick(core: Int, domain: UInt64, thread: UInt64, frame: UInt64, force: Bool = false) {
        guard core < maxCores, on else { return }
        let busy = unsafe Crucible.pointer(busyWord(core))
        _ = unsafe NativeWorld.exchange(busy, 1, .acqRel)
        defer { unsafe NativeWorld.store(busy, 0, .release) }
        guard on else { return }
        let now = Crucible.nanoseconds()
        guard unsafe force || now >= sampleNext[core] else { return }
        unsafe sampleNext[core] = now + samplePeriod
        record(core, time: now, tid: (Domain.selfIndex(domain) + 1) << 12 | Thread.selfIndex(thread) & 0xfff, pc: Crucible.programCounter(frame))
    }

    /// One record on `core`'s ring (a one-shot ring: past the last slot it counts what it drops).
    static func record(_ core: Int, time: UInt64, tid: UInt64, pc: UInt64) {
        let r = ringOffset(core)
        let cursor = unsafe sampleCursor[core]
        if unsafe cursor >= sampleSlots {
            let dropped = get(r + 16)
            put(r + 16, dropped + 1)
            if dropped == 0 { put(r + 24, time) }
            put(r + 32, time)
            return
        }
        let slot = r + ringPreamble + cursor * slotSize
        put(slot, ~0)
        put(slot + 8, time)
        put(slot + 16, UInt64(core) << 16 | sampleKind | tid << 32)
        put(slot + 24, pc)
        put(slot + 32, 0)
        put(slot, cursor)
        unsafe sampleCursor[core] = cursor + 1
        put(r + 128, cursor + 1)                                                  // the producer's line: the cursor
    }

    static func ringOffset(_ core: Int) -> UInt64 { unsafe 4096 + UInt64(core) * sampleRingBytes }
    @inline(__always) static func address(_ offset: UInt64) -> UInt64 { unsafe sampleFrames[Int(offset >> 12)] + (offset & 4095) }
    @inline(__always) static func put(_ offset: UInt64, _ value: UInt64) { Crucible.writeWord(address(offset), value) }
    @inline(__always) static func get(_ offset: UInt64) -> UInt64 { Crucible.readWord(address(offset)) }
}

nonisolated(unsafe) var sampleForced = InlineArray<16, Bool>(repeating: false)
nonisolated(unsafe) var sampleLock: UInt64 = 0
nonisolated(unsafe) var sampleFlags: UInt64 = 0
nonisolated(unsafe) var sampleFrames = InlineArray<512, UInt64>(repeating: 0)
nonisolated(unsafe) var sampleNext = InlineArray<16, UInt64>(repeating: 0)
nonisolated(unsafe) var sampleCursor = InlineArray<16, UInt64>(repeating: 0)
nonisolated(unsafe) var sampleRingBytes: UInt64 = 0
nonisolated(unsafe) var sampleSlots: UInt64 = 0
nonisolated(unsafe) var sampleCores = 0
nonisolated(unsafe) var samplePeriod: UInt64 = 0
nonisolated(unsafe) var sampleHolding: (index: UInt64, generation: UInt64)? = nil
