// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sd
import Sys

/// A board's PCI drivers, each killed once while its device works, with nobody
/// needed at it: every NVMe disk is read, and nothing else, by four rings at
/// once, and a network card sends frames to its own address. What devmgr did
/// with each device is its own line in the log (devmgr(8)); this says whether the
/// next driver answered, works, and has none of the last one's memory kept. Then
/// the machine is asked to reboot, whatever was found.
@main
struct KillTest {
    /// All the kills must be over by then: a board resets itself 120 s after its kernel starts.
    static let until = Clock.monotonic() + 75_000_000_000

    /// One thread's work: until its driver goes.
    final class Load: @unchecked Sendable {
        let path: String
        let lock = Lock()
        var state = (done: 0, over: false)
        init(_ path: String) { self.path = path }

        var now: (done: Int, over: Bool) { lock.withLock { state } }
        func did() { lock.withLock { state.done += 1 } }
        func over() { lock.withLock { state.over = true } }

        /// Reads 1 MiB after 1 MiB of the disk at `path`, all of it asked for at once.
        func read(_ ns: Namespace, from start: UInt64) {
            defer { over() }
            guard var data = try? ns.open(path + "/data"), var ring = try? NodeBulkChannel(attachingTo: &data, slots: 16, dataSize: 1 << 20) else { return }
            var k: UInt64 = 0
            while true {
                guard let bytes = try? ring.read(at: (start + k % 16) << 20, count: 1 << 20), !bytes.isEmpty else { return }
                k += 1
                did()
            }
        }

        /// Sends the card at `path` frames to itself, of an Ethernet type kept for experiments (0x88b5 or 0x88b6, one a conversation): no other
        /// machine takes one.
        func send(_ ns: Namespace, type: UInt8) {
            defer { over() }
            guard let to = KillTest.address(ns, path), let open = KillTest.conversation(ns, path, type) else { return }
            var frame = to + to + [0x88, type]
            while frame.count < 1514 { frame.append(UInt8(truncatingIfNeeded: frame.count)) }
            var c = open
            while (try? c.data.write(offset: 0, frame)) != nil { did() }
        }
    }

    /// A conversation with a card: open while it is held.
    final class Conversation {
        var ctl: NodeIPC.NodeClient, data: NodeIPC.NodeClient
        init(_ ctl: consuming NodeIPC.NodeClient, _ data: consuming NodeIPC.NodeClient) { self.ctl = ctl; self.data = data }
    }

    static func conversation(_ ns: Namespace, _ card: String, _ type: UInt8 = 0xb5) -> Conversation? {
        guard var ctl = try? ns.open(card + "/clone"), let said = try? ctl.readText() else { return nil }
        var number = ""
        for b in said.utf8 where b >= 0x30 && b <= 0x39 { number += String(decoding: [b], as: UTF8.self) }
        guard (try? ctl.writeText(type == 0xb5 ? "connect 0x88b5" : "connect 0x88b6")) != nil, let data = try? ns.open(card + "/" + number + "/data") else { return nil }
        return Conversation(ctl, data)
    }

    static func address(_ ns: Namespace, _ card: String) -> [UInt8]? {
        var out: [UInt8] = [], high: UInt8?
        for b in (ns.readText(card + "/addr") ?? "").utf8 {
            let digit: UInt8
            switch b {
            case 0x30...0x39: digit = b - 0x30
            case 0x61...0x66: digit = b - 0x57
            case 0x41...0x46: digit = b - 0x37
            default: continue
            }
            if let h = high { out.append(h << 4 | digit); high = nil } else { high = digit }
        }
        return out.count == 6 ? out : nil
    }

    static func has(_ text: String, _ part: String) -> Bool {
        let t = Array(text.utf8), p = Array(part.utf8)
        guard p.count <= t.count else { return false }
        for i in 0...(t.count - p.count) where t[i..<(i + p.count)].elementsEqual(p) { return true }
        return false
    }

    static func starts(_ s: String, _ with: String) -> Bool { s.utf8.starts(with: with.utf8) }

    static func wait(_ what: () -> Bool) -> Bool {
        while !what() {
            guard Clock.monotonic() < until else { return false }
            sleep(until: Clock.monotonic() + 20_000_000)
        }
        return true
    }

    /// The line of `file` that has `word`.
    static func line(_ ns: Namespace, _ file: String, _ word: String) -> String {
        for l in (ns.readText(file) ?? "").utf8.split(separator: 0x0A) {
            let s = String(decoding: l, as: UTF8.self)
            if has(s, word) { return s }
        }
        return ""
    }

    static func status(_ ns: Namespace, _ driver: String) -> String { ns.readText("/devmgr/drivers/" + driver + "/status") ?? "" }

    static func disks(_ ns: Namespace) -> [String] {
        var out: [String] = []
        for e in (try? ns.list("/dev")) ?? [] where starts(e.name, "sdN") { out.append("/dev/" + e.name) }
        return out
    }

    /// The start of each disk, to compare.
    static func heads(_ ns: Namespace, _ disks: [String]) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for d in disks {
            var head: [UInt8] = []
            _ = wait {
                guard let f = try? SdFile(d + "/data", in: ns, patience: 1_000_000_000), let b = try? f.read(at: 0, count: 65536) else { return false }
                head = b
                return true
            }
            out.append(head)
        }
        return out
    }

    /// Whether `driver` was killed and the next one is well.
    static func kill(_ ns: Namespace, _ driver: String) -> Bool {
        var loads: [Load] = []
        let isDisk = starts(driver, "nvme-"), card = "/devmgr/drivers/" + driver + "/ether"
        let isCard = address(ns, card) != nil
        let units = isDisk ? disks(ns) : []
        let before = heads(ns, units)
        // Which of the disks is this driver's isn't asked: all are read.
        for d in units { for k in 0..<4 { let l = Load(d); loads.append(l); _ = try? Thread.spawn { l.read(ns, from: UInt64(k) * 16) } } }
        if isCard { for t in [0xb5, 0xb6] as [UInt8] { let l = Load(card); loads.append(l); _ = try? Thread.spawn { l.send(ns, type: t) } } }
        for l in loads { _ = wait { l.now.done >= 20 || l.now.over } }
        var working = 0
        for l in loads where !l.now.over { working += 1 }
        let was = line(ns, "/devmgr/hosts/status", driver + " ")
        guard ns.writeText("/devmgr/hosts/ctl", "kill " + driver) else { print("killtest: \(driver): FAILED: not killed"); return false }
        let again = wait {
            let l = line(ns, "/devmgr/hosts/status", driver + " ")
            return has(l, " running") && !l.utf8.elementsEqual(was.utf8)
        }
        var why = ""
        if !again { why = "no next driver" }
        else if has(status(ns, driver), "FAILED") { why = "the next driver failed" }
        else if !wait({ !has(line(ns, "/devmgr/status", " " + driver + " "), " kept") }) { why = "memory is still kept" }
        else if isDisk {
            let after = heads(ns, units)
            for (i, h) in before.enumerated() where h.isEmpty || h != after[i] { why = units[i] + " doesn't read as before" }
        } else if isCard {
            guard let to = address(ns, card), let c = conversation(ns, card) else { print("killtest: \(driver): FAILED: the card doesn't answer"); return false }
            var frame = to + to + [0x88, 0xb5]
            while frame.count < 60 { frame.append(0) }
            if (try? c.data.write(offset: 0, frame)) == nil { why = "the card sends nothing" }
        }
        print("killtest: \(driver): " + (why.isEmpty ? "killed with \(working) at work, and the next one works; no memory is kept" : "FAILED: " + why))
        return why.isEmpty
    }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        _ = wait { has(ns.readText("/devmgr/status") ?? "", " unanswered 0\n") }
        // Those of the PCI functions: a platform device's service has `acpi-` in its name.
        var drivers: [String] = [], bad = 0
        for e in (try? ns.list("/devmgr/drivers")) ?? [] where !has(e.name, "-acpi-") { drivers.append(e.name) }
        for d in drivers {
            guard Clock.monotonic() < until else { print("killtest: \(d): FAILED: no time left"); bad += 1; continue }
            if !kill(ns, d) { bad += 1 }
        }
        print("killtest: \(drivers.count) drivers killed, \(bad) of them badly")
        print("killtest: rebooting")
        guard ns.writeText("/svc/machine/ctl", "reboot") else { Process.fail("killtest: the machine isn't rebooted") }
    }
}
