// SPDX-License-Identifier: BSD-3-Clause

// The launcher's `trace` directory: the kernel's sampler (trace(8)). `ctl` takes `start [hz N] [pages N]` and `stop`; `kernel.trace` is the region the
// kernel wrote its samples into (trace(6)); `procs` names the processes by the task number a sample's thread id holds, and where their code is
// mapped in the boot image, for `vx trace profile`. One recording at a time; the region stays readable until the next `start`.

import Directives
import Node
import Sys

/// The sampler's region: a Memory mapped here read only.
final class Sampler: @unchecked Sendable {
    let lock = Lock()
    var memory: UInt64 = 0
    var at: UInt64 = 0
    var size: UInt64 = 0
    var hz: UInt64 = 0
}

extension Backing {
    /// The launcher's Trap for `mask`; `unsupported` in a launcher that has none.
    func trap(_ mask: UInt64) throws(Status) -> UInt64 {
        guard let traps else { throw .unsupported }
        return try traps.raw(mask)
    }
}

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

extension Launcher {
    func traceNodes(_ tree: NodeTree) -> [TreeNode] {
        let trace = backing.sampler
        let dir = tree.directory("trace")
        return [
            tree.text("trace/ctl", read: { "" }, write: { [self] text throws(NodeError) in try traceControl(text) }),
            tree.device("trace/kernel.trace", size: { trace.lock.withLock { trace.size } },
                        read: { (offset, count) throws(NodeError) in Self.region(trace, offset, count) }, write: { (_, _) throws(NodeError) in throw .denied }),
            tree.text("trace/procs", read: { [self] in traceProcesses() }),
            dir,
        ]
    }

    /// `start [hz N] [pages N]`, `stop`.
    func traceControl(_ text: String) throws(NodeError) {
        let trace = backing.sampler
        var bytes = Array(text.utf8)
        if bytes.last == 0x0A { bytes.removeLast() }                                  // echo's
        let words = Directives.words(bytes)
        guard let first = words.first else { throw NodeError.invalid }
        let sampler: UInt64
        if `is`(first, "stop") {
            guard words.count == 1 else { throw NodeError.invalid }
            do throws(Status) { sampler = try backing.trap(Traps.sampler) } catch { throw NodeError.io }
            trace.lock.withLock { trace.hz = 0 }
            _ = sys(Call.lease, 13, sampler, 4, 0, 0)
            return
        }
        guard `is`(first, "start") else { throw NodeError.invalid }
        var hz: UInt64 = 1000, perCore: UInt64 = 0
        var i = 1
        while i < words.count {
            guard i + 1 < words.count, let n = Manifest.number(words[i + 1]) else { throw NodeError.invalid }
            if `is`(words[i], "hz") { hz = n } else if `is`(words[i], "pages") { perCore = n } else { throw NodeError.invalid }
            i += 2
        }
        guard hz > 0, hz <= 20_000 else { throw NodeError.invalid }
        do throws(Status) { sampler = try backing.trap(Traps.sampler) } catch { throw NodeError.io }
        let cores = sys(Call.lease, 13, sampler, 4, 0, 0)                             // stops a recording, and says how many cores
        guard cores.status == 0, cores.r1 > 0 else { throw NodeError.io }
        if perCore == 0 { perCore = min(127, 511 / cores.r1) }
        guard perCore >= 1, perCore * cores.r1 + 1 <= 512 else { throw NodeError.invalid }
        let pages = 1 + perCore * cores.r1
        trace.lock.withLock {
            if trace.at != 0 { try? Memory.unmap(trace.at, length: trace.size); trace.at = 0; trace.size = 0 }
            if trace.memory != 0 { _ = sys(Call.capClose, trace.memory); trace.memory = 0 }
        }
        guard let memory = try? Memory.create(pages: pages, eager: true), let at = try? Memory.map(memory, length: pages << 12, Prot.read) else { throw NodeError.io }
        let raw = memory.release()
        let started = sys(Call.lease, 13, sampler, 4, raw, hz)
        guard started.status == 0 else { try? Memory.unmap(at, length: pages << 12); _ = sys(Call.capClose, raw); throw NodeError.invalid }
        trace.lock.withLock { trace.memory = raw; trace.at = at; trace.size = pages << 12; trace.hz = hz }
    }

    /// Bytes of the region, copied under the lock: a `start` meanwhile unmaps it.
    static func region(_ trace: Sampler, _ offset: UInt64, _ count: Int) -> [UInt8] {
        trace.lock.withLock {
            guard trace.at != 0, offset < trace.size else { return [] }
            let n = min(UInt64(count), trace.size - offset)
            var out = [UInt8](repeating: 0, count: Int(n))
            var i: UInt64 = 0
            while i < n { out[Int(i)] = UInt8(truncatingIfNeeded: load8(trace.at + offset + i)); i += 1 }
            return out
        }
    }

    /// proc's `procs` file of the sampler: what `vx trace profile` needs to name a sample's thread and its counter.
    func traceProcesses() -> String {
        let hz = backing.sampler.lock.withLock { backing.sampler.hz }
        var out = "sampling \(hz)\n"
        let own = Self.task(Process.own)
        out += "process \(own) \(own) launcher\n" + maps(own, launcherCode())
        for p in runningPrograms() where p.number != 0 {                                          // each held: its domain's number stays its own
            out += "process \(p.number) \(p.number) " + Self.lastName(p.instance.program) + "\n" + maps(p.number, p.instance.code)
        }
        return out
    }

    func maps(_ task: UInt64, _ code: [LoadedCode]) -> String {
        var out = ""
        for c in code { out += "map \(task) " + hexText(c.base) + " \(c.size) \(c.offset) " + c.name + "\n" }
        return out
    }

    /// The launcher's own code, at its link-time addresses: userboot loads it, and tells it nothing.
    func launcherCode() -> [LoadedCode] {
        let path = "athanor/launcher"
        guard let file = backing.bootfs.find(path) else { return [] }
        let elf = backing.bootfs.base + file.offset
        guard le(elf, 4) == 0x464c_457f else { return [] }
        let phoff = le(elf + 32, 8), phentsize = le(elf + 54, 2), phnum = le(elf + 56, 2)
        var out: [LoadedCode] = []
        var p: UInt64 = 0
        while p < phnum {
            let ph = elf + phoff + p * phentsize
            p += 1
            guard le(ph, 4) == 1, le(ph + 4, 4) & 1 != 0 else { continue }              // an executable PT_LOAD
            out.append(LoadedCode(base: le(ph + 16, 8), size: le(ph + 40, 8), offset: le(ph + 8, 8), name: path))
        }
        return out
    }
}
