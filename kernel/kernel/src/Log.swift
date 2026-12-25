// [BM] The system log: every byte the kernel's console shows is also kept, as records in one OVERWRITE ring (the one ring format, lib/ring/ring.h,
// D43) that the first program maps read only. A record is one 64-byte slot: the ring's sequence word, the time (ns since the log began), the core, the kind (0, text),
// the length, and up to 40 bytes of text; a record ends at a newline or when it is full. The ring never waits: a reader that falls behind is told
// how many records it missed. One writer: the console's, which holds the console lock (lines of the panic path may race, and only mix).
// Before the first program the ring is in frames of its own; the program's Memory takes it over (`share`), and gives it back when its domain ends.

enum Log {
    static let slotSize: UInt64 = 64
    static let slotCount: UInt64 = 512
    static let slotsOffset: UInt64 = 384
    static let headerOffset: UInt64 = 256
    static let pages: UInt64 = (slotsOffset + slotSize * slotCount + 4095) >> 12
    static let format: UInt64 = 0x4c4f_4701
    static let payload = 40

    /// Makes the ring in frames of its own (after the frame table is up) and starts keeping the log.
    static func start() {
        var i: UInt64 = 0
        while i < pages {
            guard let pa = FrameTable.alloc() else { logOn = false; return }
            unsafe logFrames[Int(i)] = pa
            i += 1
        }
        let h = frame(headerOffset)
        Crucible.writeWord(h, 0x474e_5256 | 1 << 32 | 1 << 48)             // "VRNG", version 1, OVERWRITE
        Crucible.writeWord(h + 8, slotSize | slotCount << 32)
        Crucible.writeWord(h + 16, format)
        logStart = Crucible.nanoseconds()                                  // a machine's counter needn't start at zero: some run on through a reset
        logOn = true
    }

    /// The physical address of the ring's byte at `offset`.
    @inline(__always) static func frame(_ offset: UInt64) -> UInt64 { unsafe logFrames[Int(offset >> 12)] + (offset & 4095) }

    static func put(_ c: UInt8) {
        guard logOn else { return }
        unsafe logBuffer[logLength] = c
        logLength += 1
        if c == 10 || logLength == payload { flush() }
    }

    static func flush() {
        guard logLength > 0 else { return }
        let sequence = logTail
        let at = frame(slotsOffset + (sequence & (slotCount - 1)) * slotSize)
        _ = unsafe NativeWorld.exchange(Crucible.pointer(at), ~0, .acqRel)                 // the mark before the bytes
        Crucible.writeWord(at + 8, Crucible.nanoseconds() &- logStart)
        Crucible.writeWord(at + 16, UInt64(Crucible.currentCore) | UInt64(logLength) << 16)
        var w = 0
        while w < 5 {
            var word: UInt64 = 0, b = 0
            while b < 8 {
                let i = w * 8 + b
                if i < logLength { word |= UInt64(unsafe logBuffer[i]) << UInt64(b * 8) }
                b += 1
            }
            Crucible.writeWord(at + 24 + UInt64(w) * 8, word)
            w += 1
        }
        unsafe NativeWorld.store(Crucible.pointer(at), sequence, .release)
        logTail = sequence &+ 1
        unsafe NativeWorld.store(Crucible.pointer(frame(0)), logTail, .release)
        logLength = 0
    }

    /// The ring now lives in `frames` (a Memory's), copied across; the console lock is held so that no line is half in either.
    static func share(_ frames: InlineArray<9, UInt64>) {
        guard logOn else { return }
        console {
            var i = 0
            while i < Int(pages) {
                var w: UInt64 = 0
                while w < 4096 { Crucible.writeWord(frames[i] + w, Crucible.readWord(unsafe logFrames[i] + w)); w += 8 }
                i += 1
            }
            unsafe logActive = logFrames
            unsafe logFrames = frames
        }
    }

    /// The Memory the ring is in, which the kernel holds a reference to until `unshare`.
    nonisolated(unsafe) static var holding: (index: UInt64, generation: UInt64)? = nil

    /// The ring goes back to the frames it began in (its program's Memory is about to go), copied across.
    static func unshare() {
        guard logOn else { return }
        console {
            let from = unsafe logFrames
            var i = 0
            while i < Int(pages) {
                var w: UInt64 = 0
                while w < 4096 { Crucible.writeWord(unsafe logActive[i] + w, Crucible.readWord(from[i] + w)); w += 8 }
                i += 1
            }
            unsafe logFrames = logActive
        }
        if let h = holding { Arena.release(Kernel.arena(.memory), h.index, generation: h.generation); holding = nil }
    }
}

nonisolated(unsafe) var logOn = false
nonisolated(unsafe) var logStart: UInt64 = 0
nonisolated(unsafe) var logTail: UInt64 = 0
nonisolated(unsafe) var logLength = 0
nonisolated(unsafe) var logBuffer = InlineArray<40, UInt8>(repeating: 0)
nonisolated(unsafe) var logFrames = InlineArray<9, UInt64>(repeating: 0)
nonisolated(unsafe) var logActive = InlineArray<9, UInt64>(repeating: 0)

/// Called by the console for every byte it writes.
@inline(__always) func logPut(_ c: UInt8) { Log.put(c) }
