// SPDX-License-Identifier: BSD-3-Clause

// The programs the services start (rc's, and what those start), which each starter tells the launcher of (Sys's ProgramCall): so
// that proc(4) lists them, their faults are crash records, and a trace's samples of them have a name. The launcher keeps a handle
// to each one's domain, good to end it and to look into it, until it has ended: a domain's place in the kernel goes with its last handle.

import IPC
import Sys

/// A program some service, or a program of its, started.
final class Started: @unchecked Sendable {
    let instance: Instance
    /// Its domain's number, its pid (proc(4)).
    let number: UInt64
    /// The numbers of the programs above it, its service's first.
    let above: [UInt64]
    /// Its badge on the fault endpoint.
    let badge: UInt64
    init(_ instance: Instance, number: UInt64, above: [UInt64], badge: UInt64) {
        self.instance = instance; self.number = number; self.above = above; self.badge = badge
    }
}

/// The programs running, at most `most`. A thread for each 62 hears of their ends.
final class StartedPrograms: @unchecked Sendable {
    static let shelfHolds = 62, shelvesMost = 8
    static var most: Int { shelfHolds * shelvesMost }
    /// The first badge of a program's; the services' are below it.
    static let firstBadge: UInt64 = 1 << 32

    struct Shelf {
        let ends: EndQueue
        var held = 0
    }
    struct State {
        var programs: [Started] = []
        var shelves: [Shelf] = []
        var next = firstBadge
    }
    let state = Locked(State())

    func all() -> [Started] { state.withLock { $0.programs } }
    func find(badge: UInt64) -> Started? { state.withLock { s in s.programs.first { $0.badge == badge } } }
    func find(number: UInt64) -> Started? { state.withLock { s in s.programs.first { $0.number == number } } }

    /// Keeps `instance`, whose domain is `number`, from now until it ends; nil if it is kept already or there is no room.
    func keep(_ instance: Instance, number: UInt64, above: [UInt64]) -> Started? {
        state.withLock { s -> Started? in
            for p in s.programs where p.number == number { return nil }
            var i = 0
            while i < s.shelves.count, s.shelves[i].held >= Self.shelfHolds { i += 1 }
            if i == s.shelves.count {
                guard i < Self.shelvesMost, let ends = try? EndQueue() else { return nil }
                guard (try? Worker { [self] in while let badge = ends.next(deadline: nil) { ended(badge, shelf: i) } }) != nil else { return nil }
                s.shelves.append(Shelf(ends: ends))
            }
            let made = Started(instance, number: number, above: above, badge: s.next)
            guard (try? s.shelves[i].ends.watch(instance, made.badge)) != nil else { return nil }
            s.next += 1
            s.shelves[i].held += 1
            s.programs.append(made)
            return made
        }
    }

    func ended(_ badge: UInt64, shelf: Int) {
        state.withLock { s in
            s.shelves[shelf].held -= 1
            s.programs.removeAll { $0.badge == badge }
        }
    }
}

extension Launcher {
    /// The programs running now: each service's, then each one a program told of.
    func runningPrograms() -> [(number: UInt64, above: [UInt64], name: String, instance: Instance)] {
        var out: [(number: UInt64, above: [UInt64], name: String, instance: Instance)] = []
        let all = locked { services }
        for s in all {
            guard let i = locked({ s.instance }), !i.ended else { continue }
            out.append((Self.task(i.domain.raw), [], s.manifest.service, i))
        }
        for p in backing.started.all() where !p.instance.ended {
            out.append((p.number, p.above, Self.lastName(p.instance.program), p.instance))
        }
        return out
    }

    /// `memory`: a line for each service, `NAME processes N private P share S`, in bytes, what it started counted with it, and one for the launcher.
    var memory: String {
        var lines: [(number: UInt64, name: String, processes: Int, own: UInt64, share: UInt64)] = []
        for p in runningPrograms() {
            guard let m = try? Domain.memory(p.instance.domain) else { continue }                 // it ended meanwhile
            let service = p.above.first ?? p.number
            if let i = lines.firstIndex(where: { $0.number == service }) {
                lines[i].processes += 1; lines[i].own += m.own; lines[i].share += m.share
            } else if p.above.isEmpty {
                lines.append((service, p.name, 1, m.own, m.share))
            } else {
                lines.append((service, "ended", 1, m.own, m.share))                               // its service has ended, and it runs on
            }
        }
        let me = Handle(raw: Process.own)                                                         // borrowed: given up below, not closed
        if let m = try? Domain.memory(me) { lines.append((0, "launcher", 1, m.own, m.share)) }
        _ = me.release()
        var text = ""
        for l in lines { text += "\(l.name) processes \(l.processes) private \(l.own) share \(l.share)\n" }
        return text
    }

    /// The last name of a path. In a loop (the arm64 short-String rule).
    static func lastName(_ path: String) -> String {
        var name: [UInt8] = []
        for b in path.utf8 { if b == 0x2F { name = [] } else { name.append(b) } }
        return String(decoding: name, as: UTF8.self)
    }

    /// A call on the fault endpoint by a program with badge `from`: one it has started is to be kept. The handles `m` brought are
    /// taken; the answer is in `m`, and its tag the result.
    func told(_ m: inout Message, tag: UInt64, from: UInt64) -> UInt64 {
        let refused: UInt64 = 1
        let count = m.count, handles = m.handleCount
        let first = m[0], second = m[1]
        guard tag == ProgramCall.tag, count == 2, handles == 2 else {
            for h in tailHandles(m) { close(raw: h) }
            m.count = 0; m.handleCount = 0
            return refused
        }
        m.count = 0; m.handleCount = 0
        let given = Handle(raw: first), page = Handle(raw: second)
        // Whose it is: a service's running instance, or a program kept.
        var above: [UInt64] = []
        if from >= StartedPrograms.firstBadge {
            guard let p = backing.started.find(badge: from) else { return refused }
            above = p.above + [p.number]
        } else {
            guard let s = service(badge: from), let i = s.place.running.withLock({ $0 }) else { return refused }
            above = [Self.task(i.domain.raw)]
        }
        // A live domain, by the kernel's word, that nothing else is: not this program's, a service's or one kept already.
        guard let domain = try? given.replace(ProgramCall.rights) else { return refused }
        let info = sys(Call.capInfo, domain.raw)
        let number = info.r3
        guard info.status == 0, info.r1 == 1, number != 0, let life = try? Domain.info(domain), life.state == 0,
              number != Self.task(Process.own) else { return refused }
        let all = locked { services }
        for s in all {
            if let i = s.place.running.withLock({ $0 }), Self.task(i.domain.raw) == number { return refused }
        }
        guard let bytes = Self.firstPage(page), let what = ProgramCall.parse(bytes) else { return refused }
        guard let kept = backing.started.keep(Instance(domain, program: what.name, code: what.code), number: number, above: above) else { return refused }
        guard let its = try? Endpoint.badge(backing.faults, value: kept.badge) else { return refused }
        m[0] = its.release()
        m.count = 1; m.handleCount = 1
        return 0
    }

    /// The service whose badge on the fault endpoint is `badge`.
    func service(badge: UInt64) -> Service? {
        let index = Int(badge) - 1
        return locked { index >= 0 && index < services.count ? services[index] : nil }
    }

    static func firstPage(_ page: borrowing Handle) -> [UInt8]? {
        guard let at = try? Memory.map(shared: page, length: 4096, Prot.read) else { return nil }
        defer { try? Memory.unmap(at, length: 4096) }
        var out = [UInt8](repeating: 0, count: 4096)
        var i = 0
        while i < 4096 { out[i] = UInt8(truncatingIfNeeded: load8(at + UInt64(i))); i += 1 }
        return out
    }
}
