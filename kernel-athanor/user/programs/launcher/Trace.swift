// The launcher's /svc/launcher/trace: the kernel's sampler (trace(8)). `ctl` takes `start [hz N] [pages N]` and `stop`; `kernel.trace` is the region the
// kernel wrote its samples into (trace(6)); `procs` names the processes by the task number a sample's thread id holds, and where their code is
// mapped in the boot image, for `vx trace profile`. One recording at a time; the region stays readable until the next `start`.

import Sys
import Node

func hexText(_ v: UInt64) -> String {
    var digits: [UInt8] = []
    var x = v
    repeat { let d = UInt8(x & 15); digits.append(d < 10 ? 0x30 + d : 0x57 + d); x >>= 4 } while x != 0
    return "0x" + String(decoding: digits.reversed(), as: UTF8.self)
}

private func le(_ at: UInt64, _ bytes: UInt64) -> UInt64 {
    var v: UInt64 = 0, i: UInt64 = 0
    while i < bytes { v |= load8(at + i) << (i * 8); i += 1 }
    return v
}

extension Launch {
    /// `start [hz N] [pages N]`, `stop`.
    func traceControl(_ text: String) throws(NodeError) {
        var words: [String] = []
        for w in text.split(whereSeparator: { $0 == " " || $0.isNewline }) { words.append(String(w)) }
        guard let first = words.first else { throw NodeError.invalid }
        if same(first, "stop") {
            guard words.count == 1 else { throw NodeError.invalid }
            lock.withLock { traceHz = 0 }
            let root = sys(Call.lease, 0)
            guard root.status == 0 else { throw NodeError.io }
            let trap = sys(Call.lease, 12, root.r1, 16)
            guard trap.status == 0 else { throw NodeError.io }
            _ = sys(Call.lease, 13, trap.r1, 4, 0, 0)
            _ = sys(Call.capClose, trap.r1)
            return
        }
        guard same(first, "start") else { throw NodeError.invalid }
        var hz: UInt64 = 1000, perCore: UInt64 = 0
        var i = 1
        while i < words.count {
            guard i + 1 < words.count, let n = number(words[i + 1]) else { throw NodeError.invalid }
            if same(words[i], "hz") { hz = n } else if same(words[i], "pages") { perCore = n } else { throw NodeError.invalid }
            i += 2
        }
        guard hz > 0, hz <= 20_000 else { throw NodeError.invalid }
        let root = sys(Call.lease, 0)
        guard root.status == 0 else { throw NodeError.io }
        let trap = sys(Call.lease, 12, root.r1, 16)
        guard trap.status == 0 else { throw NodeError.io }
        defer { _ = sys(Call.capClose, trap.r1) }
        let cores = sys(Call.lease, 13, trap.r1, 4, 0, 0)                                // stops a recording, and says how many cores
        guard cores.status == 0, cores.r1 > 0 else { throw NodeError.io }
        if perCore == 0 { perCore = min(127, 511 / cores.r1) }
        guard perCore >= 1, perCore * cores.r1 + 1 <= 512 else { throw NodeError.invalid }
        let pages = 1 + perCore * cores.r1
        lock.withLock {
            if traceAt != 0 { _ = try? Memory.unmap(traceAt, length: traceSize); traceAt = 0 }
            if traceMemory != 0 { _ = sys(Call.capClose, traceMemory); traceMemory = 0 }
        }
        guard let memory = try? Memory.create(pages: pages, eager: true), let at = try? Memory.map(memory, length: pages << 12, Prot.read) else { throw NodeError.io }
        let raw = memory.release()
        let started = sys(Call.lease, 13, trap.r1, 4, raw, hz)
        guard started.status == 0 else { _ = sys(Call.capClose, raw); throw NodeError.invalid }
        lock.withLock { traceMemory = raw; traceAt = at; traceSize = pages << 12; traceHz = hz }
    }

    func traceRegion(_ offset: UInt64, _ count: Int) -> [UInt8] {
        let (at, size) = lock.withLock { (traceAt, traceSize) }
        guard at != 0, offset < size else { return [] }
        let n = min(UInt64(count), size - offset)
        var out = [UInt8](repeating: 0, count: Int(n))
        var i: UInt64 = 0
        while i < n { out[Int(i)] = UInt8(truncatingIfNeeded: load8(at + offset + i)); i += 1 }
        return out
    }

    /// proc's `procs` file of the sampler: what `vx trace profile` needs to name a sample's thread and its counter.
    func traceProcesses() -> String {
        var out = "sampling " + "\(lock.withLock { traceHz })" + "\n"
        var domains: [(handle: UInt64, program: String)] = [(Process.own, "athanor/launcher")]
        lock.withLock {
            for r in running where r.domain != 0 && r.state == 0 { domains.append((r.domain, all[r.manifest].program)) }
        }
        for d in domains {
            let info = sys(Call.capInfo, d.handle)
            guard info.status == 0, info.r3 != 0 else { continue }
            let task = info.r3
            var name = ""
            for b in d.program.utf8 { if b == 0x2f { name = "" } else { name.append(Character(Unicode.Scalar(b))) } }
            out += "process \(task) \(task) " + name + "\n"
            guard let file = bootfs.find(d.program) else { continue }
            let elf = bootfs.base + file.offset
            guard le(elf, 4) == 0x464c_457f else { continue }
            let phoff = le(elf + 32, 8), phentsize = le(elf + 54, 2), phnum = le(elf + 56, 2)
            var p: UInt64 = 0
            while p < phnum {
                let ph = elf + phoff + p * phentsize
                p += 1
                guard le(ph, 4) == 1, le(ph + 4, 4) & 1 != 0 else { continue }          // an executable PT_LOAD
                out += "map \(task) " + hexText(le(ph + 16, 8)) + " \(le(ph + 40, 8)) \(le(ph + 8, 8)) " + d.program + "\n"
            }
        }
        return out
    }
}
