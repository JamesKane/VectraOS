// SPDX-License-Identifier: BSD-3-Clause

// How a PCI function whose driver has ended is stopped, so that the memory it was given can be another's (PCI Express Base 6.0 sections 2.4.1,
// 6.6.2, 7.5.3; PCI 3.0 section 6.2.2; the Advanced Features ECN for a conventional function). In this order:
//
//   1. Its messages, its pin and its bus mastering go off: it starts nothing new.
//   2. Its command register is read. The answer comes the way its writes went and may not pass them, so once it is here every bridge and port
//      between has delivered the writes the function had posted.
//   3. Its reads of memory under way are waited for: Transactions Pending, where it has the bit.
//   4. It is reset, where it can reset itself (a function level reset), and given back what firmware had put in its configuration.
//
// Only the reset makes it forget what its driver had asked of it. A function that was silenced and not reset takes its old work up again as its
// next driver turns bus mastering on, before that driver has reset it: its memory is kept until then (`KeptStreams`), as a platform device's is.
// Pure code, over `FunctionConfig`; the host's tests drive it with functions made of words.

/// A function's configuration space.
public protocol FunctionConfig {
    func read(_ offset: Int, width: Int) -> UInt64
    func write(_ offset: Int, width: Int, _ value: UInt64)
}

extension FunctionConfig {
    /// The offsets of its capabilities.
    public var capabilities: [Int] {
        var list: [Int] = []
        guard read(6, width: 2) & 0x10 != 0 else { return list }
        var at = Int(read(0x34, width: 1) & 0xfc)
        while at != 0, list.count < 48 { list.append(at); at = Int(read(at + 1, width: 1) & 0xfc) }
        return list
    }
    /// The offset of its capability `id`, or nil.
    public func capability(_ id: UInt64) -> Int? {
        for at in capabilities where read(at, width: 1) == id { return at }
        return nil
    }
    /// The offset of its extended capability `id` (PCI Express: from 0x100), or nil.
    func extendedCapability(_ id: UInt64) -> Int? {
        var at = 0x100, seen = 0
        while at >= 0x100, seen < 64 {
            let head = read(at, width: 4)
            if head == 0 || head == 0xffff_ffff { return nil }
            if head & 0xffff == id { return at }
            at = Int(head >> 20 & 0xffc); seen += 1
        }
        return nil
    }
}

public enum FunctionStop {
    /// What is known of the function now.
    public enum State: Equatable, Sendable {
        /// It was reset: nothing its driver asked of it is left.
        case reset
        /// It masters nothing, and has nothing under way as far as it can say; what it was asked is still in it.
        case silent
        /// It still says a transaction is pending, or it doesn't answer.
        case unsure
    }

    static let command = 4, busMaster: UInt64 = 4, pinOff: UInt64 = 0x400
    /// The longest wait for its transactions, in ms: past the 50 ms a completion may take by default (Device Control 2).
    public static let patience = 250
    /// A reset function is left alone for 100 ms, and has answered within a second (section 6.6.1).
    static let settling = 100, answering = 1000

    /// Where Transactions Pending is, and the write that resets the function, if it has them.
    struct Means {
        var pending: (at: Int, width: Int, bit: UInt64)? = nil
        var reset: (at: Int, width: Int, bit: UInt64)? = nil
        var express: Int? = nil

        init(_ f: some FunctionConfig) {
            if let at = f.capability(0x10) {
                express = at
                pending = (at + 0xa, 2, 0x20)
                if f.read(at + 4, width: 4) & 1 << 28 != 0 { reset = (at + 8, 2, 0x8000) }
            } else if let at = f.capability(0x13) {
                let has = f.read(at + 3, width: 1)
                if has & 1 != 0 { pending = (at + 5, 1, 1) }
                if has & 2 != 0 { reset = (at + 4, 1, 1) }
            }
        }
    }

    /// All ones: nobody is there. A vendor of 1 is a root port's word that the function asks to be asked again (section 2.3.2).
    static func answers(_ f: some FunctionConfig) -> Bool {
        let vendor = f.read(0, width: 2)
        return vendor != 0xffff && vendor != 1
    }

    /// Steps 1 and 2. False if the function doesn't answer. `interrupts` false: only its mastering goes, and how it interrupts is left as it is.
    @discardableResult
    public static func silence(_ f: some FunctionConfig, interrupts: Bool = true) -> Bool {
        guard answers(f) else { return false }
        if interrupts, let at = f.capability(0x11) { f.write(at + 2, width: 2, f.read(at + 2, width: 2) & ~0xc000) }
        if interrupts, let at = f.capability(0x05) { f.write(at + 2, width: 2, f.read(at + 2, width: 2) & ~1) }
        f.write(command, width: 2, (f.read(command, width: 2) & ~busMaster) | (interrupts ? pinOff : 0))
        return f.read(command, width: 2) & busMaster == 0 && answers(f)
    }

    /// Whether its reads of memory were still under way once it was silent.
    public enum Pending: Equatable, Sendable {
        case unknown, never
        /// For so many nanoseconds, or still when they had gone by.
        case cleared(Int64), still(Int64)
        public var text: String {
            switch self {
            case .unknown: return "it can't say whether a transaction is pending"
            case .never: return "no transaction was pending"
            case .cleared(let ns): return "a transaction was pending for \(ns / 1000) us"
            case .still(let ns): return "a transaction is pending still after \(ns / 1_000_000) ms"
            }
        }
    }

    /// Step 3: whether nothing is under way, as far as it can say. `sleep`: for so many ms; `now`: the time in ns.
    static func settled(_ f: some FunctionConfig, _ means: Means, patience: Int, now: () -> Int64, sleep: (Int) -> Void) -> (Bool, Pending) {
        var pending = means.pending == nil ? Pending.unknown : .never
        if let p = means.pending {
            let since = now()
            var waited = 0, looks = 0
            while f.read(p.at, width: p.width) & p.bit != 0 {
                guard waited < patience else { return (false, .still(now() - since)) }
                looks += 1
                if looks > 100 { sleep(1); waited += 1 }                     // most are over within microseconds
            }
            if looks > 0 { pending = .cleared(now() - since) }
        }
        // What it wrote while it was waited for has arrived too, as in step 2.
        return (f.read(command, width: 2) & busMaster == 0 && answers(f), pending)
    }

    /// All of it, or without the reset (`resetting` false: the machine is stopping, and nobody is given the memory;
    /// its interrupts stay as they are, for a kernel that starts without firmware finds them so).
    /// `patience`: the longest wait for its transactions, in ms. What is said to be pending is what was before a reset.
    public static func stop(_ f: some FunctionConfig, resetting: Bool = true, patience: Int = patience, now: () -> Int64,
                            sleep: (Int) -> Void) -> (state: State, pending: Pending) {
        guard silence(f, interrupts: resetting) else { return (.unsure, .unknown) }
        let means = Means(f)
        let (quiet, pending) = settled(f, means, patience: patience, now: now, sleep: sleep)
        // One whose transactions never end is reset all the same, and asked again.
        guard resetting, let r = means.reset else { return (quiet ? .silent : .unsure, pending) }
        let kept = Saved(f, express: means.express)
        f.write(r.at, width: r.width, f.read(r.at, width: r.width) | r.bit)
        sleep(settling)
        var waited = settling
        while !answers(f) {
            guard waited < answering else { return (.unsure, pending) }
            sleep(10); waited += 10
        }
        kept.restore(f)
        return (settled(f, means, patience: patience, now: now, sleep: sleep).0 ? .reset : .unsure, pending)
    }

    /// What firmware set that a reset loses: the header, and of PCI Express the controls, the latencies it tolerates and the L1 substates.
    struct Saved {
        var header: [(at: Int, value: UInt64)] = []
        var words: [(at: Int, value: UInt64)] = []
        var link: (at: Int, value: UInt64)? = nil

        init(_ f: some FunctionConfig, express: Int?) {
            for at in [0x3c, 0x30, 0x24, 0x20, 0x1c, 0x18, 0x14, 0x10, 0x0c] { header.append((at, f.read(at, width: 4))) }
            guard let express else { return }
            words.append((express + 8, f.read(express + 8, width: 2) & ~0x8000))
            if f.read(express + 2, width: 2) & 15 >= 2 { words.append((express + 0x28, f.read(express + 0x28, width: 2))) }
            if let at = f.extendedCapability(0x18) { words.append((at + 4, f.read(at + 4, width: 4))) }                        // the latency tolerances
            if let at = f.extendedCapability(0x1e) { for r in [0xc, 8] { words.append((at + r, f.read(at + r, width: 4))) } }  // the substates' timing, then which are on
            // A root complex's own function (type 9) has no link. Its L1 is off while the substates are set.
            if f.read(express + 2, width: 2) >> 4 & 15 != 9 {
                let control = f.read(express + 0x10, width: 2)
                link = (express + 0x10, control)
                f.write(express + 0x10, width: 2, control & ~3)
            }
        }

        /// The command register last, its pin off: the function decodes nothing and masters nothing until it is granted again.
        func restore(_ f: some FunctionConfig) {
            for w in words { f.write(w.at, width: w.at >= 0x100 ? 4 : 2, w.value) }
            for w in header { f.write(w.at, width: 4, w.value) }
            if let link { f.write(link.at, width: 2, link.value) }
            f.write(command, width: 2, pinOff)
        }
    }
}
