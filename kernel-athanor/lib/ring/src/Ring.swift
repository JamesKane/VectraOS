// [BM] The ring of design/02 §2-3, written from that text (not adapted from VectraOS's).
//
// Layout (§2): a queue pair is two regions split by writer. For ONE ring, the *producer
// region* holds its tail, the producer's `wake_at` and the slots; the *consumer region* holds
// its head and the consumer's `wake_at'`. A region's header describes the ring whose slots it
// holds. Each cursor and each threshold has its own 128-byte line.

/// The sleeping policy. `recheck` is a test seam: the checker's "no re-check" mutation
/// (02 §9) conforms its own type. Production uses `Sound`.
public protocol Policy { static var recheck: Bool { get } }
public enum Sound: Policy { public static var recheck: Bool { true } }

/// What `prepareWait` decided.
public enum Wait { case go, sleep }

public enum Layout {
    public static var line: Int { 128 }
    public static var header: Int { 0 }
    /// Producer region: the ring's tail, and the producer's wake_at (waiting for space).
    public static var tail: Int { 128 }
    public static var producerWake: Int { 256 }
    /// Consumer region: the ring's head, and the consumer's wake_at' (waiting for entries).
    public static var head: Int { 384 }
    public static var consumerWake: Int { 512 }
    public static var slots: Int { 640 }
    /// "I am not waiting".
    public static var never: UInt64 { ~0 }
    public static var magic: UInt64 { 0x5248_5441 }  // "ATHR"
    public static var version: UInt64 { 1 }
    public static var maxSlotSize: Int { 65536 }
    public static var maxSlots: Int { 1 << 20 }

    /// Bytes a producer region of `count` slots of `slotSize` takes; nil if invalid.
    public static func size(slotSize: Int, count: Int) -> Int? {
        guard slotSize > 0, slotSize % 8 == 0, slotSize <= maxSlotSize else { return nil }
        guard count > 0, count <= maxSlots, count & (count - 1) == 0 else { return nil }
        return slots + slotSize * count
    }
}

/// `R.5` to `R.7`, written once for both sides.
enum Sync<M: Memory, P: Policy> {
    /// Moves a cursor I own by `n`. True if this step crossed the peer's threshold, so its
    /// doorbell must be rung.
    @inline(__always)
    static func advance(cursor: UnsafeMutableRawPointer, old: UInt64, by n: UInt64,
                        peerWake: UnsafeRawPointer) -> Bool {
        // Release: the slots (or, for a consumer, its slot copies) are done before the cursor
        // is seen. Pairs with the peer's acquire load of the cursor (R.5).
        unsafe M.store(cursor, old &+ n, .release)
        // Full fence: pairs with the fence in prepareWait (R.6).
        M.fence()
        // Relaxed: the fence orders it; the threshold only decides whether to ring.
        let w = unsafe M.load(peerWake, .relaxed)
        return old < w && w <= old &+ n
    }

    /// About to sleep until the peer's cursor reaches `target`.
    @inline(__always)
    static func prepareWait(wake: UnsafeMutableRawPointer, peerCursor: UnsafeRawPointer,
                            target: UInt64) -> Wait {
        // Relaxed store, then a full fence, then the re-check (R.6): either this side sees the
        // peer's new cursor, or the peer's `advance` sees this threshold.
        unsafe M.store(wake, target, .relaxed)
        M.fence()
        // Acquire: if we go on to read slots, their bytes arrive with the cursor.
        if P.recheck, unsafe M.load(peerCursor, .acquire) >= target {
            unsafe M.store(wake, Layout.never, .relaxed)
            return .go
        }
        return .sleep
    }

    @inline(__always)
    static func endWait(wake: UnsafeMutableRawPointer) {
        unsafe M.store(wake, Layout.never, .relaxed)
    }

    /// `R.3`: read the producer region's header once, into locals, and check it against what
    /// this side expects. The slot count, or nil.
    static func attach(producerRegion: UnsafeMutableRawPointer, producerSize: Int,
                       consumerSize: Int, slotSize: Int, format: UInt64) -> UInt64? {
        guard consumerSize >= Layout.slots else { return nil }
        let w0 = unsafe M.load(producerRegion + Layout.header, .relaxed)       // magic, version
        let w1 = unsafe M.load(producerRegion + Layout.header + 8, .relaxed)   // features, slot_size
        let w2 = unsafe M.load(producerRegion + Layout.header + 16, .relaxed)  // slot_count
        let w3 = unsafe M.load(producerRegion + Layout.header + 24, .relaxed)  // format
        let theirSlotSize = Int(truncatingIfNeeded: w1 >> 32)
        let count = Int(truncatingIfNeeded: w2)
        guard w0 == Layout.magic | Layout.version << 32,
              w1 & 0xffff_ffff == 0,  // an unknown required feature refuses the ring
              w2 >> 32 == 0, w3 == format, theirSlotSize == slotSize,
              let need = Layout.size(slotSize: slotSize, count: count), need <= producerSize
        else { return nil }
        return UInt64(count)
    }

    /// Writes a producer region's header, and its threshold (NEVER). Before it is sealed.
    static func formatProducer(_ region: UnsafeMutableRawPointer, size: Int, slotSize: Int, count: Int,
                               format: UInt64) -> Bool {
        guard let need = Layout.size(slotSize: slotSize, count: count), need <= size else { return false }
        unsafe M.store(region + Layout.header, Layout.magic | Layout.version << 32, .relaxed)
        unsafe M.store(region + Layout.header + 8, UInt64(slotSize) << 32, .relaxed)
        unsafe M.store(region + Layout.header + 16, UInt64(count), .relaxed)
        unsafe M.store(region + Layout.header + 24, format, .relaxed)
        unsafe M.store(region + Layout.producerWake, Layout.never, .relaxed)
        return true
    }

    static func formatConsumer(_ region: UnsafeMutableRawPointer, size: Int) -> Bool {
        guard size >= Layout.slots else { return false }
        unsafe M.store(region + Layout.consumerWake, Layout.never, .relaxed)
        return true
    }
}

/// The producing side of one ring.
@safe
public struct RingProducer<M: Memory, P: Policy>: ~Copyable {
    private let pbase: UnsafeMutableRawPointer
    private let cbase: UnsafeMutableRawPointer
    public let slotSize: Int
    public let slotCount: UInt64
    private let mask: UInt64
    private var tail: UInt64
    private var head: UInt64
    /// The consumer broke the protocol (R.8): every call fails from here on.
    public private(set) var broken = false

    @unsafe
    public static func format(_ region: UnsafeMutableRawPointer, size: Int, slotSize: Int, count: Int,
                              format: UInt64) -> Bool {
        unsafe Sync<M, P>.formatProducer(region, size: size, slotSize: slotSize, count: count, format: format)
    }

    /// Attaches to the ring whose producer region is `producerRegion` and consumer region is
    /// `consumerRegion`; both mapped for the sizes given. The peer may be hostile.
    @unsafe
    public init?(producerRegion: UnsafeMutableRawPointer, producerSize: Int,
                 consumerRegion: UnsafeMutableRawPointer, consumerSize: Int, slotSize: Int, format: UInt64) {
        guard let count = unsafe Sync<M, P>.attach(producerRegion: producerRegion, producerSize: producerSize,
                                                  consumerSize: consumerSize, slotSize: slotSize, format: format)
        else { return nil }
        unsafe pbase = producerRegion
        unsafe cbase = consumerRegion
        self.slotSize = slotSize
        slotCount = count
        mask = count &- 1
        tail = unsafe M.load(producerRegion + Layout.tail, .relaxed)
        head = unsafe M.load(consumerRegion + Layout.head, .acquire)
    }

    /// How many slots are free to fill (0: full, or broken).
    public mutating func space() -> UInt64 {
        guard !broken else { return 0 }
        // Acquire: the consumer's copies of the slots it freed are done (R.5).
        head = unsafe M.load(cbase + Layout.head, .acquire)
        let used = tail &- head
        guard used <= slotCount else {  // head ran past tail: R.8
            broken = true
            return 0
        }
        return slotCount - used
    }

    /// Fills the `i`th free slot (`i < space()`) from `source`. Invisible until `publish`.
    @unsafe
    public func put(_ i: UInt64, from source: UnsafeRawPointer) {
        unsafe M.copy(pbase + Layout.slots + Int((tail &+ i) & mask) * slotSize, source, slotSize)
    }

    /// Publishes the next `n` slots (`n <= space()`). True if the consumer's threshold was
    /// crossed and its doorbell must be rung.
    public mutating func publish(_ n: UInt64) -> Bool {
        let old = tail
        tail &+= n
        return unsafe Sync<M, P>.advance(cursor: pbase + Layout.tail, old: old, by: n,
                                         peerWake: cbase + Layout.consumerWake)
    }

    /// About to sleep until `k` slots are free (`1 <= k <= slotCount`).
    public mutating func prepareWait(slots k: UInt64) -> Wait {
        precondition(k >= 1 && k <= slotCount)
        // target = tail + k - count would be negative: there is room already.
        if tail &+ k <= slotCount { return .go }
        return unsafe Sync<M, P>.prepareWait(wake: pbase + Layout.producerWake,
                                             peerCursor: cbase + Layout.head,
                                             target: tail &+ k &- slotCount)
    }

    /// Awake again: withdraw the threshold.
    public func endWait() { unsafe Sync<M, P>.endWait(wake: pbase + Layout.producerWake) }
}

/// The consuming side of one ring.
@safe
public struct RingConsumer<M: Memory, P: Policy>: ~Copyable {
    private let pbase: UnsafeMutableRawPointer
    private let cbase: UnsafeMutableRawPointer
    public let slotSize: Int
    public let slotCount: UInt64
    private let mask: UInt64
    private var head: UInt64
    private var tail: UInt64
    public private(set) var broken = false

    @unsafe
    public static func format(_ region: UnsafeMutableRawPointer, size: Int) -> Bool {
        unsafe Sync<M, P>.formatConsumer(region, size: size)
    }

    @unsafe
    public init?(producerRegion: UnsafeMutableRawPointer, producerSize: Int,
                 consumerRegion: UnsafeMutableRawPointer, consumerSize: Int, slotSize: Int, format: UInt64) {
        guard let count = unsafe Sync<M, P>.attach(producerRegion: producerRegion, producerSize: producerSize,
                                                  consumerSize: consumerSize, slotSize: slotSize, format: format)
        else { return nil }
        unsafe pbase = producerRegion
        unsafe cbase = consumerRegion
        self.slotSize = slotSize
        slotCount = count
        mask = count &- 1
        head = unsafe M.load(consumerRegion + Layout.head, .relaxed)
        tail = unsafe M.load(producerRegion + Layout.tail, .acquire)
    }

    /// How many entries are ready (0: empty, or broken).
    public mutating func ready() -> UInt64 {
        guard !broken else { return 0 }
        // Acquire: the slots the producer published are visible (R.5).
        tail = unsafe M.load(pbase + Layout.tail, .acquire)
        let n = tail &- head
        guard n <= slotCount else {  // tail ran ahead of what fits: R.8
            broken = true
            return 0
        }
        return n
    }

    /// Copies the `i`th ready entry (`i < ready()`) out to `destination`, once (R.8).
    @unsafe
    public func get(_ i: UInt64, to destination: UnsafeMutableRawPointer) {
        unsafe M.copy(destination, pbase + Layout.slots + Int((head &+ i) & mask) * slotSize, slotSize)
    }

    /// Frees the next `n` entries (`n <= ready()`). True if the producer's threshold was
    /// crossed and its doorbell must be rung.
    public mutating func release(_ n: UInt64) -> Bool {
        let old = head
        head &+= n
        return unsafe Sync<M, P>.advance(cursor: cbase + Layout.head, old: old, by: n,
                                         peerWake: pbase + Layout.producerWake)
    }

    /// About to sleep until `k` entries are ready (`1 <= k <= slotCount`). `k > 1` batches
    /// (R.7): such a waiter MUST sleep with a deadline.
    public mutating func prepareWait(entries k: UInt64) -> Wait {
        precondition(k >= 1 && k <= slotCount)
        return unsafe Sync<M, P>.prepareWait(wake: cbase + Layout.consumerWake,
                                             peerCursor: pbase + Layout.tail, target: head &+ k)
    }

    public func endWait() { unsafe Sync<M, P>.endWait(wake: cbase + Layout.consumerWake) }
}
