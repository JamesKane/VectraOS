// [BM] A Domain's mappings (design 04 §3), sorted by address, in two fixed levels: a root in the Domain's record and up to `chunks` chunks, a
// frame each, of up to `perChunk` mappings of four words (`write`, `read`). The root has a line a chunk: its frame, the lowest address and the end
// of what it holds, how many mappings and how many of them a device's, and the largest free run between two of them; so to find an address or a
// free run looks at the root and one chunk, and to look for device mappings passes over the chunks, and the domains, that have none.
//
// Sorted by address and without overlaps, the mappings are sorted by their ends too. An insertion moves at most one chunk's mappings, unless the
// root is full or no frame is free: then every chunk up to the nearest with room gives its neighbour one, so all `capacity` slots are always
// reachable. What may need a frame is `reserve`, asked before anything changes; `insert` after it cannot fail. A chunk that empties gives its frame back.
//
// Everything here is called under the Domain's lock (Domain.swift). The stuck report alone reads without it, and so may see a list half changed:
// `mapping` answers for any index, and reads only memory that is there.

enum MappingList {
    static let chunks: UInt64 = 16, perChunk: UInt64 = 128
    static var capacity: UInt64 { chunks * perChunk }

    /// The root's words in the record: the lines, then how many are used, all the domain's device mappings, and a frame set aside for the next chunk.
    private static let wLines: UInt64 = 4, lineWords: UInt64 = 5
    private static let wUsed: UInt64 = 84, wDevices: UInt64 = 85, wSpare: UInt64 = 86
    private static let wCount: UInt64 = 1

    /// A mapping's place: good until the list changes.
    struct Place: Equatable { var chunk: UInt64, slot: UInt64 }

    static func format(_ rec: UInt64) {
        var w = wLines
        while w <= wSpare { Crucible.writeWord(rec + w * 8, 0); w += 1 }
        Crucible.writeWord(rec + wCount * 8, 0)
    }
    /// Gives the frames back, with whatever the list still holds.
    static func free(_ rec: UInt64) {
        while used(rec) > 0 { drop(rec, used(rec) - 1) }
        let s = spare(rec)
        if s != 0 { setSpare(rec, 0); FrameTable.free(s) }
    }

    static func count(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wCount * 8) }
    /// How many of the mappings are of a device's memory.
    static func devices(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wDevices * 8) }

    // MARK: the root

    private static func used(_ rec: UInt64) -> UInt64 { min(Crucible.readWord(rec + wUsed * 8), chunks) }
    private static func setUsed(_ rec: UInt64, _ n: UInt64) { Crucible.writeWord(rec + wUsed * 8, n) }
    private static func spare(_ rec: UInt64) -> UInt64 { Crucible.readWord(rec + wSpare * 8) }
    private static func setSpare(_ rec: UInt64, _ f: UInt64) { Crucible.writeWord(rec + wSpare * 8, f) }

    private static func line(_ rec: UInt64, _ c: UInt64) -> UInt64 { rec + (wLines + c * lineWords) * 8 }
    private static func frame(_ rec: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(rec, c)) }
    private static func low(_ rec: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(rec, c) + 8) }
    private static func high(_ rec: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(rec, c) + 16) }
    private static func held(_ rec: UInt64, _ c: UInt64) -> UInt64 { min(Crucible.readWord(line(rec, c) + 24) & 0xffff_ffff, perChunk) }
    private static func devices(_ rec: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(rec, c) + 24) >> 32 }
    private static func run(_ rec: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(rec, c) + 32) }

    /// Chunk `c` holds `n` mappings now: its line is read off them again, and the domain's counts follow.
    private static func settle(_ rec: UInt64, _ c: UInt64, _ n: UInt64) {
        let l = line(rec, c), f = frame(rec, c)
        var i: UInt64 = 0, device: UInt64 = 0, run: UInt64 = 0, end: UInt64 = 0, first: UInt64 = 0
        while i < n {
            let m = read(f, i)
            if i == 0 { first = m.va } else { run = max(run, m.va - end) }
            end = m.end
            if m.access.isDevice { device += 1 }
            i += 1
        }
        Crucible.writeWord(rec + wCount * 8, count(rec) - held(rec, c) + n)
        Crucible.writeWord(rec + wDevices * 8, devices(rec) - devices(rec, c) + device)
        Crucible.writeWord(l + 8, first); Crucible.writeWord(l + 16, end); Crucible.writeWord(l + 24, n | device << 32); Crucible.writeWord(l + 32, run)
    }

    /// A line for a chunk in `f`, empty, as the root's number `c`; those from `c` on move up one.
    private static func open(_ rec: UInt64, _ c: UInt64, frame f: UInt64) {
        let n = used(rec)
        var w = n * lineWords
        while w > c * lineWords { w -= 1; Crucible.writeWord(line(rec, 0) + (w + lineWords) * 8, Crucible.readWord(line(rec, 0) + w * 8)) }
        w = 1
        while w < lineWords { Crucible.writeWord(line(rec, c) + w * 8, 0); w += 1 }
        Crucible.writeWord(line(rec, c), f)
        setUsed(rec, n + 1)
    }
    /// Chunk `c` goes, with what it holds; those after it move down one.
    private static func drop(_ rec: UInt64, _ c: UInt64) {
        let f = frame(rec, c), n = used(rec)
        settle(rec, c, 0)
        var w = c * lineWords
        while w < (n - 1) * lineWords { Crucible.writeWord(line(rec, 0) + w * 8, Crucible.readWord(line(rec, 0) + (w + lineWords) * 8)); w += 1 }
        setUsed(rec, n - 1)
        FrameTable.free(f)
    }

    // MARK: a chunk's mappings

    private static func read(_ f: UInt64, _ i: UInt64) -> Domain.Mapping {
        let e = f + i * 32, w1 = Crucible.readWord(e + 8), w2 = Crucible.readWord(e + 16)
        return Domain.Mapping(va: Crucible.readWord(e), pages: w1 & 0xffff_ffff_ffff, access: Access(bits: UInt8(truncatingIfNeeded: w1 >> 56)),
                              ceiling: Access(bits: UInt8(truncatingIfNeeded: w1 >> 48)), header: UInt32(truncatingIfNeeded: w2), offset: w2 >> 32,
                              lease: Crucible.readWord(e + 24))
    }
    private static func write(_ f: UInt64, _ i: UInt64, _ m: Domain.Mapping) {
        let e = f + i * 32
        Crucible.writeWord(e, m.va)
        Crucible.writeWord(e + 8, m.pages | UInt64(m.ceiling.bits) << 48 | UInt64(m.access.bits) << 56)
        Crucible.writeWord(e + 16, UInt64(m.header) | m.offset << 32)
        Crucible.writeWord(e + 24, m.lease)
    }
    /// `n` mappings from slot `i` of `f` to slot `j` of `g`, which may be the same frame and overlap.
    private static func move(_ f: UInt64, _ i: UInt64, to g: UInt64, _ j: UInt64, _ n: UInt64) {
        let words = n * 4, from = f + i * 32, to = g + j * 32
        var w: UInt64 = 0
        if to <= from { while w < words { Crucible.writeWord(to + w * 8, Crucible.readWord(from + w * 8)); w += 1 } }
        else { w = words; while w > 0 { w -= 1; Crucible.writeWord(to + w * 8, Crucible.readWord(from + w * 8)) } }
    }

    // MARK: looking

    /// The lowest mapping that ends above `va`: the one that holds it, or the next.
    static func from(_ rec: UInt64, _ va: UInt64) -> Place? {
        let n = used(rec)
        var c: UInt64 = 0
        while c < n, high(rec, c) <= va { c += 1 }
        guard c < n else { return nil }
        let f = frame(rec, c)
        var a: UInt64 = 0, b = held(rec, c) - 1                                                 // the last one's end is above it
        while a < b { let k = (a + b) / 2; if read(f, k).end > va { b = k } else { a = k + 1 } }
        return Place(chunk: c, slot: a)
    }
    /// The highest mapping that begins below `va`.
    static func below(_ rec: UInt64, _ va: UInt64) -> Place? {
        guard let p = from(rec, va) else { return used(rec) == 0 ? nil : Place(chunk: used(rec) - 1, slot: held(rec, used(rec) - 1) - 1) }
        return self[rec, p].va < va ? p : before(rec, p)
    }
    /// The mapping holding `va`.
    static func find(_ rec: UInt64, _ va: UInt64) -> Place? {
        guard let p = from(rec, va), self[rec, p].va <= va else { return nil }
        return p
    }
    static subscript(_ rec: UInt64, _ p: Place) -> Domain.Mapping { read(frame(rec, p.chunk), p.slot) }
    /// The next one up, of the chunks that hold a device's if `device`.
    static func after(_ rec: UInt64, _ p: Place, device: Bool = false) -> Place? {
        if p.slot + 1 < held(rec, p.chunk) { return Place(chunk: p.chunk, slot: p.slot + 1) }
        var c = p.chunk + 1
        while c < used(rec), device, devices(rec, c) == 0 { c += 1 }
        return c < used(rec) ? Place(chunk: c, slot: 0) : nil
    }
    private static func before(_ rec: UInt64, _ p: Place) -> Place? {
        if p.slot > 0 { return Place(chunk: p.chunk, slot: p.slot - 1) }
        return p.chunk > 0 ? Place(chunk: p.chunk - 1, slot: held(rec, p.chunk - 1) - 1) : nil
    }
    /// Mapping `i` from the lowest, for who reads the list without the lock; nil past the end.
    static func mapping(_ rec: UInt64, _ i: UInt64) -> Domain.Mapping? {
        var i = i, c: UInt64 = 0
        while c < used(rec) {
            let n = held(rec, c), f = frame(rec, c)
            if i < n { return f == 0 ? nil : read(f, i) }
            i -= n; c += 1
        }
        return nil
    }

    /// The lowest free run of `bytes` in `[bottom, top)`.
    static func gap(_ rec: UInt64, bytes: UInt64, from bottom: UInt64, to top: UInt64) -> UInt64? {
        var at = bottom
        var c: UInt64 = 0
        while c < used(rec) {
            if low(rec, c) - at >= bytes { return at }
            if run(rec, c) >= bytes {
                let f = frame(rec, c)
                var i: UInt64 = 1
                while i < held(rec, c) { let end = read(f, i - 1).end; if read(f, i).va - end >= bytes { return end }; i += 1 }
            }
            at = high(rec, c)
            c += 1
        }
        return at <= top && top - at >= bytes ? at : nil
    }

    // MARK: changing

    /// Whether `extra` more mappings fit, whatever their addresses: from here on inserting so many needs nothing. At most a chunk's worth.
    static func reserve(_ rec: UInt64, _ extra: UInt64) -> Bool {
        guard count(rec) + extra <= capacity else { return false }
        if used(rec) * perChunk - count(rec) >= extra || spare(rec) != 0 { return true }          // short of slots, a chunk is there to be opened
        guard let f = FrameTable.alloc() else { return false }
        setSpare(rec, f)
        return true
    }

    /// Adds a mapping that overlaps none, for which `reserve` answered.
    static func insert(_ rec: UInt64, _ m: Domain.Mapping) {
        var at: Place
        if let p = from(rec, m.va) {
            at = p
            if p.slot == 0, p.chunk > 0, held(rec, p.chunk - 1) < perChunk { at = Place(chunk: p.chunk - 1, slot: held(rec, p.chunk - 1)) }   // between two chunks: the one with room
        } else if used(rec) > 0 {
            at = Place(chunk: used(rec) - 1, slot: held(rec, used(rec) - 1))
        } else {
            open(rec, 0, frame: takeFrame(rec)!)                                                  // reserved: there is no slot at all
            at = Place(chunk: 0, slot: 0)
        }
        if held(rec, at.chunk) == perChunk { at = makeRoom(rec, at) }
        let f = frame(rec, at.chunk), n = held(rec, at.chunk)
        move(f, at.slot, to: f, at.slot + 1, n - at.slot)
        write(f, at.slot, m)
        settle(rec, at.chunk, n + 1)
    }

    /// Another mapping in place `p`, between the same neighbours.
    static func replace(_ rec: UInt64, _ p: Place, _ m: Domain.Mapping) {
        write(frame(rec, p.chunk), p.slot, m)
        settle(rec, p.chunk, held(rec, p.chunk))
    }
    /// The same mapping with another access of the same memory type: nothing the root says changes.
    static func setAccess(_ rec: UInt64, _ p: Place, _ access: Access) {
        var m = self[rec, p]
        m.access = access
        write(frame(rec, p.chunk), p.slot, m)
    }

    static func remove(_ rec: UInt64, _ p: Place) {
        let f = frame(rec, p.chunk), n = held(rec, p.chunk)
        guard n > 1 else { return drop(rec, p.chunk) }
        move(f, p.slot + 1, to: f, p.slot, n - p.slot - 1)
        settle(rec, p.chunk, n - 1)
    }

    private static func takeFrame(_ rec: UInt64) -> UInt64? {
        let s = spare(rec)
        if s != 0 { setSpare(rec, 0); return s }
        return used(rec) < chunks ? FrameTable.alloc() : nil
    }

    /// A slot in or beside the full chunk of `at`, where what belongs at `at` goes. A new chunk takes the upper half, or nothing if `at` is past the
    /// list's end (a list that grows upwards fills its chunks). With none to be had, one mapping moves along to the nearest chunk with room.
    private static func makeRoom(_ rec: UInt64, _ at: Place) -> Place {
        let c = at.chunk
        if used(rec) < chunks, let new = takeFrame(rec) {
            open(rec, c + 1, frame: new)
            if at.slot == perChunk { return Place(chunk: c + 1, slot: 0) }
            let half = perChunk / 2
            move(frame(rec, c), half, to: new, 0, perChunk - half)
            settle(rec, c, half); settle(rec, c + 1, perChunk - half)
            return at.slot <= half ? at : Place(chunk: c + 1, slot: at.slot - half)
        }
        var up = c + 1, down = c
        while up < used(rec), held(rec, up) == perChunk { up += 1 }
        while down > 0, held(rec, down - 1) == perChunk { down -= 1 }                             // `down - 1` has room, or there is none below
        if up < used(rec), down == 0 || up - c <= c - down + 1 {
            while up > c { giveUp(rec, up - 1); up -= 1 }
            return at                                                                             // its last went, so `at` is no further than the end
        }
        var goal = c, slot = at.slot, k = down - 1
        if slot == 0 { goal -= 1; slot = perChunk }                                                  // the end of the full one below (`insert` takes one with room)
        while k < goal { giveDown(rec, k + 1); k += 1 }
        return Place(chunk: goal, slot: slot - 1)
    }
    /// Chunk `c`'s last mapping becomes the first of the one above; its first the last of the one below.
    private static func giveUp(_ rec: UInt64, _ c: UInt64) {
        let f = frame(rec, c), g = frame(rec, c + 1), n = held(rec, c), k = held(rec, c + 1)
        move(g, 0, to: g, 1, k); move(f, n - 1, to: g, 0, 1)
        settle(rec, c, n - 1); settle(rec, c + 1, k + 1)
    }
    private static func giveDown(_ rec: UInt64, _ c: UInt64) {
        let f = frame(rec, c), g = frame(rec, c - 1), n = held(rec, c), k = held(rec, c - 1)
        move(f, 0, to: g, k, 1); move(f, 1, to: f, 0, n - 1)
        settle(rec, c - 1, k + 1); settle(rec, c, n - 1)
    }
}
