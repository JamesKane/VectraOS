// [BM] How devmgr stops a PCI function whose driver has ended (FunctionStop.swift), on functions made of words: with and without a reset, with a
// transaction that ends late or never, by PCI Express's capability and by the Advanced Features one of a conventional function.
import Testing

/// A function: its configuration space, a transaction pending for so many ms after its mastering went off, and a reset that loses what the
/// real one does.
final class FakeFunction: FunctionConfig {
    enum Kind { case plain, express(reset: Bool), advanced(reset: Bool) }
    var bytes = [UInt8](repeating: 0, count: 4096)
    let kind: Kind
    /// For how many more ms it has a transaction under way; nil: for ever, but for a reset.
    var pendingFor: Int? = 0
    /// How long after a reset it answers all ones; nil: for ever.
    var silentFor: Int? = 0
    var asleep = false, resets = 0, slept = 0, dead = false, retries = false
    /// "w<offset>" and "r<offset>" for the registers whose order matters, "s" for a sleep.
    var log: [String] = []

    init(_ kind: Kind) {
        self.kind = kind
        put(0, 0x5678_1234, 4); put(4, 0x0106, 2); put(6, 0x10, 2)
        put(0x0c, 0x10, 4); put(0x10, 0xfe00_0004, 4); put(0x14, 0x18, 4); put(0x3c, 0x010b, 4)
        put(0x34, 0x40, 1)
        put(0x40, 0x5005, 2); put(0x42, 0x81, 2)                     // MSI, enabled
        put(0x50, 0x6011, 2); put(0x52, 0x8003, 2)                   // MSI-X, enabled
        switch kind {
        case .plain: break
        case .express(let reset):
            put(0x60, 0x0010, 2); put(0x62, 0x0002, 2)
            put(0x64, reset ? 1 << 28 : 0, 4); put(0x68, 0x2810, 2); put(0x70, 0x0042, 2); put(0x88, 0x0400, 2)
            put(0x100, 0x1401_0001, 4); put(0x140, 0x0001_0018, 4); put(0x144, 0x1003_1003, 4)
        case .advanced(let reset):
            put(0x60, 0x0013, 2); put(0x63, reset ? 3 : 1, 1)
        }
    }
    func put(_ at: Int, _ v: UInt64, _ n: Int) { for i in 0..<n { bytes[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) } }
    func get(_ at: Int, _ n: Int) -> UInt64 { var v: UInt64 = 0; for i in 0..<n { v |= UInt64(bytes[at + i]) << (8 * UInt64(i)) }; return v }
    var masters: Bool { self.get(4, 2) & 4 != 0 }

    func read(_ at: Int, width: Int) -> UInt64 {
        if asleep, retries, at == 0 { return width == 2 ? 1 : 0xffff_0001 }
        if dead || asleep { return UInt64.max >> (64 - 8 * UInt64(width)) }
        if at == 4 { log.append("r4") }
        var v = get(at, width)
        let pending = pendingFor != 0
        if case .express = kind, at == 0x6a { log.append("pending"); if pending { v |= 0x20 } }
        if case .advanced = kind, at == 0x65 { log.append("pending"); if pending { v |= 1 } }
        return v
    }
    func write(_ at: Int, width: Int, _ value: UInt64) {
        if dead || asleep { return }
        if at == 4 { log.append("w4") }
        if case .express(true) = kind, at == 0x68, value & 0x8000 != 0 { return reset() }
        if case .advanced(true) = kind, at == 0x64, value & 1 != 0 { return reset() }
        put(at, value, width)
    }
    func reset() {
        log.append("reset")
        resets += 1; asleep = true; pendingFor = 0
        for (at, n) in [(4, 2), (0x0c, 4), (0x10, 4), (0x14, 4), (0x3c, 1), (0x42, 2), (0x52, 2)] { put(at, 0, n) }
        if case .express = kind { put(0x68, 0x2010, 2); put(0x70, 0, 2); put(0x88, 0, 2); put(0x144, 0, 4) }
    }
    func sleep(_ ms: Int) {
        slept += ms
        if let p = pendingFor { pendingFor = max(0, p - ms) }
        if asleep, let s = silentFor { silentFor = max(0, s - ms); if s <= ms { asleep = false } }
    }
    func stop(resetting: Bool = true) -> FunctionStop.State { outcome(resetting: resetting).state }
    func outcome(resetting: Bool = true) -> (state: FunctionStop.State, pending: FunctionStop.Pending) {
        FunctionStop.stop(self, resetting: resetting, now: { Int64(self.slept) * 1_000_000 }) { self.sleep($0) }
    }
}

@Suite struct FunctionStopTests {
    @Test func aFunctionThatResetsIsResetOnceItsReadsAreOver() {
        let f = FakeFunction(.express(reset: true)); f.pendingFor = 20
        #expect(f.stop() == .reset)
        #expect(f.resets == 1 && !f.masters)
        // Mastering off, read back (which delivers its writes), then the wait, then the reset.
        let w = f.log.firstIndex(of: "w4")!, flush = f.log[w...].firstIndex(of: "r4")!, wait = f.log.firstIndex(of: "pending")!, reset = f.log.firstIndex(of: "reset")!
        #expect(w < flush && flush < wait && wait < reset)
        #expect(f.log[..<reset].filter { $0 == "pending" }.count == 121)
        #expect(f.log[reset...].contains("pending"))                 // and asked again after it
    }

    @Test func whatFirmwareSetIsPutBackAfterAReset() {
        let f = FakeFunction(.express(reset: true))
        #expect(f.stop() == .reset)
        #expect(f.get(0x10, 4) == 0xfe00_0004 && f.get(0x14, 4) == 0x18 && f.get(0x0c, 4) == 0x10 && f.get(0x3c, 4) == 0x010b)
        #expect(f.get(0x68, 2) == 0x2810 && f.get(0x70, 2) == 0x42 && f.get(0x88, 2) == 0x400 && f.get(0x144, 4) == 0x1003_1003)
        #expect(f.get(4, 2) == 0x400)
        #expect(f.get(0x42, 2) & 1 == 0 && f.get(0x52, 2) & 0x8000 == 0)
    }

    @Test func aConventionalFunctionResetsByItsAdvancedFeatures() {
        let f = FakeFunction(.advanced(reset: true)); f.pendingFor = 3
        #expect(f.stop() == .reset)
        #expect(f.resets == 1 && f.get(0x10, 4) == 0xfe00_0004)
    }

    @Test func aFunctionThatCantResetIsOnlySilent() {
        for kind in [FakeFunction.Kind.plain, .express(reset: false), .advanced(reset: false)] {
            let f = FakeFunction(kind)
            #expect(f.stop() == .silent)
            #expect(f.resets == 0 && !f.masters && f.get(4, 2) & 0x400 != 0)
            #expect(f.get(0x42, 2) & 1 == 0 && f.get(0x52, 2) & 0x8000 == 0)
        }
    }

    @Test func aTransactionThatNeverEndsLeavesItUnsureUnlessAResetEndsIt() {
        let stuck = FakeFunction(.express(reset: false)); stuck.pendingFor = nil
        #expect(stuck.stop() == .unsure)
        #expect(stuck.slept == FunctionStop.patience)
        let reset = FakeFunction(.express(reset: true)); reset.pendingFor = nil
        #expect(reset.stop() == .reset)
    }

    @Test func aFunctionThatIsGoneOrNeverComesBackIsUnsure() {
        let gone = FakeFunction(.express(reset: true)); gone.dead = true
        #expect(gone.stop() == .unsure)
        let lost = FakeFunction(.express(reset: true)); lost.silentFor = nil
        #expect(lost.stop() == .unsure)
        #expect(lost.slept <= FunctionStop.answering + 10)
        let slow = FakeFunction(.express(reset: true)); slow.silentFor = 400
        #expect(slow.stop() == .reset)
        let retried = FakeFunction(.express(reset: true)); retried.silentFor = 400; retried.retries = true
        #expect(retried.stop() == .reset && retried.get(0x10, 4) == 0xfe00_0004)
    }

    @Test func whatWasPendingIsSaid() {
        for (ms, kind, want) in [(0, FakeFunction.Kind.express(reset: true), "no transaction was pending"),
                                 (20, .express(reset: true), "a transaction was pending for 20000 us"),
                                 (7, .advanced(reset: false), "a transaction was pending for 7000 us"),
                                 (nil, .express(reset: true), "a transaction is pending still after 250 ms"),
                                 (5, .plain, "it can't say whether a transaction is pending")] as [(Int?, FakeFunction.Kind, String)] {
            let f = FakeFunction(kind); f.pendingFor = ms
            #expect(f.outcome().pending.text == want)
        }
    }

    @Test func aStoppingMachineResetsNothing() {
        let f = FakeFunction(.express(reset: true)); f.pendingFor = 5
        #expect(f.stop(resetting: false) == .silent)
        #expect(f.resets == 0 && !f.masters)
        // How it interrupts is the next kernel's to find as it was: nothing but bus mastering changed.
        #expect(f.get(4, 2) == 0x0102 && f.get(0x42, 2) == 0x81 && f.get(0x52, 2) == 0x8003)
    }
}
