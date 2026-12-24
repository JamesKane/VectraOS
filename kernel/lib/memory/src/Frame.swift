// [BM] The frame record (design/04 §2), as a real type so that sizes are measured (VF-6), and the
// limits of its counters (S7). The design said `map_refs`, `sharers`, `dma_loans` : u16 and about
// 16 bytes. S7 found u16 too narrow for the 1 TB, 256-core profile (see `Limits`); this layout
// keeps 16 bytes with 32-bit `map_refs` and `sharers`.

public enum FrameState: UInt8 { case free = 0, allocated, draining, reserved, bad }

public struct Frame {
    public var mapRefs: UInt32      // page-table entries naming the frame
    public var sharers: UInt32      // memory objects (and index nodes) holding it
    public var link: UInt32         // free-list / pool link, a frame number
    public var dmaLoans: UInt16
    public var state: UInt8
    public var pool: UInt8
    public init() { mapRefs = 0; sharers = 0; link = 0; dmaLoans = 0; state = 0; pool = 0 }
}

/// What happens when a count would pass its limit: the operation is REFUSED (`Limit`), never
/// wrapped and never saturated. A saturating count that stops decrementing makes a frame immortal
/// (a leak anyone who can map a page 2^16 times could force); a refused mapping or clone is an
/// ordinary error the caller already handles.
///
/// The check is one fetch-add then an undo (CC-2: no compare-exchange loop on the hot path). The
/// limit sits `headroom` below the type's maximum. THE BOUND ASSUMES at most one add/undo in flight
/// per core, plus one more nested in it (a fault or interrupt handler that runs the same operation
/// between the add and the undo): each core overshoots by at most two, so `limit + 2 * cores`
/// cannot wrap. A handler that nests deeper needs more headroom.
public enum Limits {
    public static func headroom(cores: Int) -> UInt64 { 2 * UInt64(cores) + 1 }
    public static func mapRefs(cores: Int) -> UInt64 { UInt64(UInt32.max) - headroom(cores: cores) }
    public static func sharers(cores: Int) -> UInt64 { UInt64(UInt32.max) - headroom(cores: cores) }
    public static func dmaLoans(cores: Int) -> UInt64 { UInt64(UInt16.max) - headroom(cores: cores) }
    /// The decision after `old = fetch_add(count, 1)`: accepted, or refused (the caller subtracts 1).
    public static func accept(old: UInt64, limit: UInt64) -> Bool { old < limit }
}
