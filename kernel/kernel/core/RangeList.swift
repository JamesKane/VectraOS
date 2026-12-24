// [BM] A sorted list of ranges that do not overlap: a Domain's mappings, by address (Domain.swift; design 04 §3), and a Stream's attachments, by
// memory and page (Streams.swift; design 05 §5). In two fixed levels: a root in its owner's record and up to `E.chunks` chunks, a frame each, of up
// to 128 entries of four words. The root has a line a chunk: its frame, the lowest position and the end of what it holds, how many entries and
// how many of them are marked (a device's mappings), and the largest free run between two of them; so to find a position or a free run looks at the
// root and one chunk, and to look for marked entries passes over the chunks, and the lists, that have none.
//
// Sorted and without overlaps, the entries are sorted by their ends too. An insertion moves at most one chunk's entries, unless the root is full or no
// frame is free: then every chunk up to the nearest with room gives its neighbour one, so all `capacity` slots are always reachable. What may need a
// frame is `reserve`, asked before anything changes; `insert` after it cannot fail. A chunk that empties gives its frame back.
//
// `l` is the root's address in the record. Everything here is called under the owner's lock. The stuck report alone reads a domain's list without it,
// and so may see one half changed: `entry` answers for any index, and reads only memory that is there.

/// What a list holds: `[low, end)` and what goes with it, in four words.
protocol RangeEntry {
    static var chunks: UInt64 { get }
    var low: UInt64 { get }
    var end: UInt64 { get }
    var marked: Bool { get }
    static func read(_ at: UInt64) -> Self
    func write(_ at: UInt64)
}

typealias MappingList = RangeList<Domain.Mapping>

/// An entry's place: good until the list changes.
struct RangePlace: Equatable { var chunk: UInt64, slot: UInt64 }

enum RangeList<E: RangeEntry> {
    typealias Place = RangePlace
    static var perChunk: UInt64 { 128 }
    static var chunks: UInt64 { E.chunks }
    static var capacity: UInt64 { chunks * perChunk }

    /// The root's words: the entries, the lines used, the marked entries, and a frame set aside for the next chunk; then the lines.
    private static var wCount: UInt64 { 0 }
    private static var wUsed: UInt64 { 1 }
    private static var wMarked: UInt64 { 2 }
    private static var wSpare: UInt64 { 3 }
    private static var wLines: UInt64 { 4 }
    private static var lineWords: UInt64 { 5 }
    /// How many words of the record the root takes.
    static var rootWords: UInt64 { wLines + chunks * lineWords }

    static func format(_ l: UInt64) {
        var w: UInt64 = 0
        while w < rootWords { Crucible.writeWord(l + w * 8, 0); w += 1 }
    }
    /// Gives the frames back, with whatever the list still holds.
    static func free(_ l: UInt64) {
        while used(l) > 0 { drop(l, used(l) - 1) }
        let s = spare(l)
        if s != 0 { setSpare(l, 0); FrameTable.free(s) }
    }

    static func count(_ l: UInt64) -> UInt64 { Crucible.readWord(l + wCount * 8) }
    static func marked(_ l: UInt64) -> UInt64 { Crucible.readWord(l + wMarked * 8) }

    // MARK: the root

    private static func used(_ l: UInt64) -> UInt64 { min(Crucible.readWord(l + wUsed * 8), chunks) }
    private static func setUsed(_ l: UInt64, _ n: UInt64) { Crucible.writeWord(l + wUsed * 8, n) }
    private static func spare(_ l: UInt64) -> UInt64 { Crucible.readWord(l + wSpare * 8) }
    private static func setSpare(_ l: UInt64, _ f: UInt64) { Crucible.writeWord(l + wSpare * 8, f) }

    private static func line(_ l: UInt64, _ c: UInt64) -> UInt64 { l + (wLines + c * lineWords) * 8 }
    private static func frame(_ l: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(l, c)) }
    private static func low(_ l: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(l, c) + 8) }
    private static func high(_ l: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(l, c) + 16) }
    private static func held(_ l: UInt64, _ c: UInt64) -> UInt64 { min(Crucible.readWord(line(l, c) + 24) & 0xffff_ffff, perChunk) }
    private static func marked(_ l: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(l, c) + 24) >> 32 }
    private static func run(_ l: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(line(l, c) + 32) }

    /// Chunk `c` holds `n` entries now: its line is read off them again, and the list's counts follow.
    private static func settle(_ l: UInt64, _ c: UInt64, _ n: UInt64) {
        let at = line(l, c), f = frame(l, c)
        var i: UInt64 = 0, marks: UInt64 = 0, run: UInt64 = 0, end: UInt64 = 0, first: UInt64 = 0
        while i < n {
            let m = read(f, i)
            if i == 0 { first = m.low } else { run = max(run, m.low - end) }
            end = m.end
            if m.marked { marks += 1 }
            i += 1
        }
        Crucible.writeWord(l + wCount * 8, count(l) - held(l, c) + n)
        Crucible.writeWord(l + wMarked * 8, marked(l) - marked(l, c) + marks)
        Crucible.writeWord(at + 8, first); Crucible.writeWord(at + 16, end); Crucible.writeWord(at + 24, n | marks << 32); Crucible.writeWord(at + 32, run)
    }

    /// A line for a chunk in `f`, empty, as the root's number `c`; those from `c` on move up one.
    private static func open(_ l: UInt64, _ c: UInt64, frame f: UInt64) {
        let n = used(l)
        var w = n * lineWords
        while w > c * lineWords { w -= 1; Crucible.writeWord(line(l, 0) + (w + lineWords) * 8, Crucible.readWord(line(l, 0) + w * 8)) }
        w = 1
        while w < lineWords { Crucible.writeWord(line(l, c) + w * 8, 0); w += 1 }
        Crucible.writeWord(line(l, c), f)
        setUsed(l, n + 1)
    }
    /// Chunk `c` goes, with what it holds; those after it move down one.
    private static func drop(_ l: UInt64, _ c: UInt64) {
        let f = frame(l, c), n = used(l)
        settle(l, c, 0)
        var w = c * lineWords
        while w < (n - 1) * lineWords { Crucible.writeWord(line(l, 0) + w * 8, Crucible.readWord(line(l, 0) + (w + lineWords) * 8)); w += 1 }
        setUsed(l, n - 1)
        FrameTable.free(f)
    }

    // MARK: a chunk's entries

    private static func read(_ f: UInt64, _ i: UInt64) -> E { E.read(f + i * 32) }
    private static func write(_ f: UInt64, _ i: UInt64, _ e: E) { e.write(f + i * 32) }
    /// `n` entries from slot `i` of `f` to slot `j` of `g`, which may be the same frame and overlap.
    private static func move(_ f: UInt64, _ i: UInt64, to g: UInt64, _ j: UInt64, _ n: UInt64) {
        let words = n * 4, from = f + i * 32, to = g + j * 32
        var w: UInt64 = 0
        if to <= from { while w < words { Crucible.writeWord(to + w * 8, Crucible.readWord(from + w * 8)); w += 1 } }
        else { w = words; while w > 0 { w -= 1; Crucible.writeWord(to + w * 8, Crucible.readWord(from + w * 8)) } }
    }

    // MARK: looking

    /// The lowest entry that ends above `x`: the one that holds it, or the next.
    static func from(_ l: UInt64, _ x: UInt64) -> Place? {
        let n = used(l)
        var c: UInt64 = 0
        while c < n, high(l, c) <= x { c += 1 }
        guard c < n else { return nil }
        let f = frame(l, c)
        var a: UInt64 = 0, b = held(l, c) - 1                                                 // the last one's end is above it
        while a < b { let k = (a + b) / 2; if read(f, k).end > x { b = k } else { a = k + 1 } }
        return Place(chunk: c, slot: a)
    }
    /// The highest entry that begins below `x`.
    static func below(_ l: UInt64, _ x: UInt64) -> Place? {
        guard let p = from(l, x) else { return last(l) }
        return self[l, p].low < x ? p : before(l, p)
    }
    static func last(_ l: UInt64) -> Place? { used(l) == 0 ? nil : Place(chunk: used(l) - 1, slot: held(l, used(l) - 1) - 1) }
    /// The entry holding `x`.
    static func find(_ l: UInt64, _ x: UInt64) -> Place? {
        guard let p = from(l, x), self[l, p].low <= x else { return nil }
        return p
    }
    static subscript(_ l: UInt64, _ p: Place) -> E { read(frame(l, p.chunk), p.slot) }
    /// The next one up, of the chunks that hold a marked one if `only`.
    static func after(_ l: UInt64, _ p: Place, marked only: Bool = false) -> Place? {
        if p.slot + 1 < held(l, p.chunk) { return Place(chunk: p.chunk, slot: p.slot + 1) }
        var c = p.chunk + 1
        while c < used(l), only, marked(l, c) == 0 { c += 1 }
        return c < used(l) ? Place(chunk: c, slot: 0) : nil
    }
    private static func before(_ l: UInt64, _ p: Place) -> Place? {
        if p.slot > 0 { return Place(chunk: p.chunk, slot: p.slot - 1) }
        return p.chunk > 0 ? Place(chunk: p.chunk - 1, slot: held(l, p.chunk - 1) - 1) : nil
    }
    /// Entry `i` from the lowest, for who reads the list without the lock; nil past the end.
    static func entry(_ l: UInt64, _ i: UInt64) -> E? {
        var i = i, c: UInt64 = 0
        while c < used(l) {
            let n = held(l, c), f = frame(l, c)
            if i < n { return f == 0 ? nil : read(f, i) }
            i -= n; c += 1
        }
        return nil
    }

    /// The lowest free run of `bytes` in `[bottom, top)`.
    static func gap(_ l: UInt64, bytes: UInt64, from bottom: UInt64, to top: UInt64) -> UInt64? {
        var at = bottom
        var c: UInt64 = 0
        while c < used(l) {
            if low(l, c) - at >= bytes { return at }
            if run(l, c) >= bytes {
                let f = frame(l, c)
                var i: UInt64 = 1
                while i < held(l, c) { let end = read(f, i - 1).end; if read(f, i).low - end >= bytes { return end }; i += 1 }
            }
            at = high(l, c)
            c += 1
        }
        return at <= top && top - at >= bytes ? at : nil
    }

    // MARK: changing

    /// Whether `extra` more entries fit, whatever their addresses: from here on inserting so many needs nothing. At most a chunk's worth.
    static func reserve(_ l: UInt64, _ extra: UInt64) -> Bool {
        guard count(l) + extra <= capacity else { return false }
        if used(l) * perChunk - count(l) >= extra || spare(l) != 0 { return true }          // short of slots, a chunk is there to be opened
        guard let f = FrameTable.alloc() else { return false }
        setSpare(l, f)
        return true
    }

    /// Adds an entry that overlaps none, for which `reserve` answered.
    static func insert(_ l: UInt64, _ e: E) {
        var at: Place
        if let p = from(l, e.low) {
            at = p
            if p.slot == 0, p.chunk > 0, held(l, p.chunk - 1) < perChunk { at = Place(chunk: p.chunk - 1, slot: held(l, p.chunk - 1)) }   // between two chunks: the one with room
        } else if used(l) > 0 {
            at = Place(chunk: used(l) - 1, slot: held(l, used(l) - 1))
        } else {
            open(l, 0, frame: takeFrame(l)!)                                                  // reserved: there is no slot at all
            at = Place(chunk: 0, slot: 0)
        }
        if held(l, at.chunk) == perChunk { at = makeRoom(l, at) }
        let f = frame(l, at.chunk), n = held(l, at.chunk)
        move(f, at.slot, to: f, at.slot + 1, n - at.slot)
        write(f, at.slot, e)
        settle(l, at.chunk, n + 1)
    }

    /// Another entry in place `p`, between the same neighbours.
    static func replace(_ l: UInt64, _ p: Place, _ e: E) {
        write(frame(l, p.chunk), p.slot, e)
        settle(l, p.chunk, held(l, p.chunk))
    }
    /// Another entry in place `p` over the same range, marked or not as it was: nothing the root says changes.
    static func update(_ l: UInt64, _ p: Place, _ e: E) { write(frame(l, p.chunk), p.slot, e) }

    static func remove(_ l: UInt64, _ p: Place) {
        let f = frame(l, p.chunk), n = held(l, p.chunk)
        guard n > 1 else { return drop(l, p.chunk) }
        move(f, p.slot + 1, to: f, p.slot, n - p.slot - 1)
        settle(l, p.chunk, n - 1)
    }

    private static func takeFrame(_ l: UInt64) -> UInt64? {
        let s = spare(l)
        if s != 0 { setSpare(l, 0); return s }
        return used(l) < chunks ? FrameTable.alloc() : nil
    }

    /// A slot in or beside the full chunk of `at`, where what belongs at `at` goes. A new chunk takes the upper half, or nothing if `at` is past the
    /// list's end (a list that grows upwards fills its chunks). With none to be had, one entry moves along to the nearest chunk with room.
    private static func makeRoom(_ l: UInt64, _ at: Place) -> Place {
        let c = at.chunk
        if used(l) < chunks, let new = takeFrame(l) {
            open(l, c + 1, frame: new)
            if at.slot == perChunk { return Place(chunk: c + 1, slot: 0) }
            let half = perChunk / 2
            move(frame(l, c), half, to: new, 0, perChunk - half)
            settle(l, c, half); settle(l, c + 1, perChunk - half)
            return at.slot <= half ? at : Place(chunk: c + 1, slot: at.slot - half)
        }
        var up = c + 1, down = c
        while up < used(l), held(l, up) == perChunk { up += 1 }
        while down > 0, held(l, down - 1) == perChunk { down -= 1 }                             // `down - 1` has room, or there is none below
        if up < used(l), down == 0 || up - c <= c - down + 1 {
            while up > c { giveUp(l, up - 1); up -= 1 }
            return at                                                                             // its last went, so `at` is no further than the end
        }
        var goal = c, slot = at.slot, k = down - 1
        if slot == 0 { goal -= 1; slot = perChunk }                                                  // the end of the full one below (`insert` takes one with room)
        while k < goal { giveDown(l, k + 1); k += 1 }
        return Place(chunk: goal, slot: slot - 1)
    }
    /// Chunk `c`'s last entry becomes the first of the one above; its first the last of the one below.
    private static func giveUp(_ l: UInt64, _ c: UInt64) {
        let f = frame(l, c), g = frame(l, c + 1), n = held(l, c), k = held(l, c + 1)
        move(g, 0, to: g, 1, k); move(f, n - 1, to: g, 0, 1)
        settle(l, c, n - 1); settle(l, c + 1, k + 1)
    }
    private static func giveDown(_ l: UInt64, _ c: UInt64) {
        let f = frame(l, c), g = frame(l, c - 1), n = held(l, c), k = held(l, c - 1)
        move(f, 0, to: g, k, 1); move(f, 1, to: f, 0, n - 1)
        settle(l, c - 1, k + 1); settle(l, c, n - 1)
    }
}
