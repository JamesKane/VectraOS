// SPDX-License-Identifier: BSD-3-Clause

// The launcher's crash records (crash(6)): each fault no thread handled, with the faulting thread's registers, which `debug` REGS_GET reads while
// the thread waits for the verdict. Once the service that keeps them answers (`keepCrashes`), the records go to its volume as `crash/BOOT-N` (the
// volume's boot count, which the launcher keeps in `boot-count`, the fault's number this boot), the last 32 kept; the ones earlier boots left there are read back first, so the `crash` node
// lists them too. The writes are a thread's own (the crash keeper), so the fault thread never waits on the volume.

import IPC
import Node
import Sys

struct CrashRecord {
    var boot: UInt64                 // the boot it is from; 0: this boot, before the volume said which
    var n: UInt64                    // the fault's number in its boot
    var body: String                 // the lines after `crash` and `boot`
    var written = false              // on the volume
}

#if arch(arm64)
let registerNames: [String] = ["x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16",
                                     "x17", "x18", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28", "x29", "x30", "sp", "pc", "pstate"]
#else
let registerNames: [String] = ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15",
                                     "vector", "error", "rip", "cs", "rflags", "rsp", "ss"]
#endif

/// A name like `12-3`: the boot and the number, or nil.
func crashName(_ name: String) -> (boot: UInt64, n: UInt64)? {
    var boot: UInt64 = 0, n: UInt64 = 0, dash = false, digitsBefore = 0, digitsAfter = 0
    for b in name.utf8 {
        if b == 0x2d { if dash { return nil }; dash = true; continue }
        guard b >= 0x30 && b <= 0x39 else { return nil }
        if dash { n = n * 10 + UInt64(b - 0x30); digitsAfter += 1 } else { boot = boot * 10 + UInt64(b - 0x30); digitsBefore += 1 }
    }
    return dash && digitsBefore > 0 && digitsAfter > 0 ? (boot, n) : nil
}

/// The first run of digits in `text` as a number (0 if none).
func leadingNumber(_ text: String) -> UInt64 {
    var n: UInt64 = 0, any = false
    for b in text.utf8 {
        if b >= 0x30 && b <= 0x39 { n = n * 10 + UInt64(b - 0x30); any = true } else if any { break }
    }
    return n
}

func older(_ a: CrashRecord, _ b: CrashRecord) -> Bool { a.boot != b.boot ? a.boot < b.boot : a.n < b.n }

/// The volume's side of the records: sessions on its directory and on its service's `ctl`, used by the keeper's thread alone after `load`.
final class CrashKeeper {
    var client: NodeIPC.NodeClient
    var ctl: NodeIPC.NodeClient?
    var boot: UInt64 = 0
    var toldFirst = false
    init(client: consuming NodeIPC.NodeClient, ctl: consuming NodeIPC.NodeClient?) { self.client = client; self.ctl = ctl }

    /// What was written is on the disk: a machine that stops now keeps it.
    func sync() -> Bool { (try? ctl?.writeText("sync")) != nil }

    /// Counts this boot in the volume's `boot-count`; false if the volume takes no changes.
    func countBoot() -> Bool {
        let n = leadingNumber((try? client.readText("boot-count")) ?? "") + 1
        if (try? client.stat("boot-count", fields: 0)) == nil, (try? client.create("boot-count", kind: .file)) == nil { return false }
        // Counts only grow, so a longer one leaves nothing of the last.
        guard (try? client.write("boot-count", offset: 0, Array((String(n) + "\n").utf8))) != nil, sync() else { return false }
        boot = n
        return true
    }

    /// The records earlier boots left, oldest first (the last 32).
    func load() -> [CrashRecord] {
        _ = try? client.create("crash", kind: .directory)
        var out: [CrashRecord] = []
        guard let entries = try? client.list("crash") else { return out }
        for e in entries {
            guard let (b, n) = crashName(e.name), b != boot, let text = try? client.readText("crash/" + e.name) else { continue }
            out.append(CrashRecord(boot: b, n: n, body: text, written: true))
        }
        out.sort(by: older)
        if out.count > 32 { out.removeFirst(out.count - 32) }
        return out
    }

    /// Writes one record of this boot; false if the volume refused.
    func write(_ n: UInt64, _ body: String) -> Bool {
        let name = String(boot) + "-" + String(n)
        guard (try? client.create(name, kind: .file, in: "crash")) != nil else { return false }
        guard (try? client.write("crash/" + name, offset: 0, Array(body.utf8))) != nil, sync() else { return false }
        if !toldFirst { toldFirst = true; note("the first crash record of this boot is on /data") }
        return true
    }

    /// Only the newest 32 files stay.
    func prune() {
        guard let entries = try? client.list("crash") else { return }
        var names: [(boot: UInt64, n: UInt64, name: String)] = []
        for e in entries { if let (b, n) = crashName(e.name) { names.append((b, n, e.name)) } }
        guard names.count > 32 else { return }
        names.sort { $0.boot != $1.boot ? $0.boot < $1.boot : $0.n < $1.n }
        var i = 0
        while i < names.count - 32 { _ = try? client.remove("crash/" + names[i].name); i += 1 }
    }
}

/// The records: this boot's and the ones read back, the last 32, oldest first.
final class CrashLog: @unchecked Sendable {
    struct State {
        var records: [CrashRecord] = []
        var count: UInt64 = 0
        var boot: UInt64 = 0                 // the volume's boot count, once the keeper has read it
        var keeping = false
    }
    let state = Locked(State())
    let bell: Kept?                        // raised for the keeper when a record is added

    init() { if let made = try? Signal.create() { bell = Kept(made) } else { bell = nil } }

    func add(_ body: String) {
        state.withLock { s in
            s.count += 1
            s.records.append(CrashRecord(boot: 0, n: s.count, body: body))
            if s.records.count > 32 { s.records.removeFirst() }
        }
        if let bell { try? Signal.raise(bell.handle, 1) }
    }

    /// The `crash` file: each record, `crash N` and `boot B` (once the volume has said which) then its lines, apart by a blank line.
    func text() -> String {
        state.withLock { s in
            var out = ""
            var first = true
            for r in s.records {
                if !first { out += "\n" }
                first = false
                out += "crash " + String(r.n) + "\n"
                let b = r.boot != 0 ? r.boot : s.boot
                if b != 0 { out += "boot " + String(b) + "\n" }
                out += r.body
            }
            return out
        }
    }

    /// Counts the boot on the volume `path` of the service `channel` is, reads the records earlier boots left there, then starts the keeper's
    /// thread. Once a boot, and only on a volume that is there.
    func keep(on channel: consuming Handle, at path: String) {
        guard bell != nil, state.withLock({ s in !s.keeping }) else { return }
        var service = NodeIPC.NodeClient(channel: channel)
        guard let client = try? service.open(path) else { return note("no volume to keep crash records on") }
        let keeper = CrashKeeper(client: client, ctl: try? service.open("ctl"))
        guard keeper.countBoot() else { return note("the volume takes no crash records") }
        let boot = keeper.boot, earlier = keeper.load()
        state.withLock { s in s.keeping = true }
        state.withLock { s in
            s.boot = boot
            s.records = earlier + s.records
            if s.records.count > 32 { s.records.removeFirst(s.records.count - 32) }
        }
        note("boot \(boot) of the volume: crash records go to /data/crash, \(earlier.count) from earlier boots")
        _ = try? Worker { [self] in run(keeper) }
    }

    func run(_ keeper: CrashKeeper) {
        while true {
            let todo: [(n: UInt64, body: String)] = state.withLock { s in
                var out: [(n: UInt64, body: String)] = []
                for r in s.records where !r.written && (r.boot == 0 || r.boot == s.boot) { out.append((r.n, r.body)) }
                return out
            }
            for t in todo where keeper.write(t.n, t.body) {
                state.withLock { s in
                    var i = 0
                    while i < s.records.count {
                        if s.records[i].n == t.n, s.records[i].boot == 0 || s.records[i].boot == s.boot { s.records[i].written = true; s.records[i].boot = s.boot }
                        i += 1
                    }
                }
            }
            if !todo.isEmpty { keeper.prune() }
            guard let bell, (try? Signal.wait(bell.handle, mask: 1)) != nil else { return }
        }
    }
}

extension Launcher {
    /// Keeps the crash records on `service`'s volume, the directory `path` of its tree, from now on: called once it answers, before what mounts the volume starts, so a reader
    /// of `crash` sees the earlier boots' too.
    public func keepCrashes(on service: String, at path: String) {
        guard let s = self.service(service), let channel = try? s.place.client() else { return }
        backing.crashes.keep(on: channel, at: path)
    }

    /// The faults no thread handled, as calls: each is written down (service or program, kind, address, pc, sp, syndromes, flags, registers) and its
    /// domain ended, a service's with the code 0x46, when the supervision does what the manifest says, a program's with the one the kernel gives a
    /// fault nobody hears of, which its starter reads. The same endpoint takes what programs tell of those they start.
    func watchFaults() {
        var m = Message()
        while true {
            do throws(Status) {
                let got: Received
                do throws(Status) { got = try Endpoint.receive(backing.faults, into: &m) } catch {
                    if error == .revoked || error == .badHandle { return }
                    continue
                }
                if !got.fromKernel {
                    let result = told(&m, tag: got.tag, from: got.badge)
                    let its = m.count > 0 ? m[0] : 0
                    defer { if its != 0 { close(raw: its) } }                                  // the answer copied it
                    try Endpoint.reply(got.token, tag: result, &m)
                    continue
                }
                if m.count < 8 { continue }
                let s = got.badge < StartedPrograms.firstBadge ? service(badge: got.badge) : nil
                let program = backing.started.find(badge: got.badge)
                var name = "?"
                if let s { name = s.manifest.service } else if let program { name = Self.lastName(program.instance.program) }
                func hex(_ v: UInt64) -> String { String(v, radix: 16) }
                let kinds = ["?", "unmapped", "protection", "bus", "illegal", "alignment", "other"]
                let kind = Int(m[1]) < kinds.count ? kinds[Int(m[1])] : "kind " + String(m[1])
                let who = program != nil ? "program \(name)\npid \(program?.number ?? 0)\n" : "service \(name)\nstart \(s?.place.starts ?? 0)\n"
                var record = who + "thread \(m[0])\nkind \(kind)\naddress 0x\(hex(m[2]))\npc 0x\(hex(m[3]))\nsp 0x\(hex(m[4]))\nsyndrome 0x\(hex(m[5])) 0x\(hex(m[6]))\nflags 0x\(hex(m[7]))\n"
                // The thread waits for the verdict: its registers are saved.
                let made = program?.instance ?? s?.place.running.withLock { $0 }
                if let made { record += Self.registers(domain: made.domain.raw, thread: m[0]) }
                _ = made
                backing.crashes.add(record)
                note("\(name) faulted: \(kind) at 0x\(hex(m[2])), pc 0x\(hex(m[3]))")
                m.count = 1; m.handleCount = 0; m[0] = program == nil ? 0x46 : 0xfa17_0000_0000_0000 | m[2]
                try Endpoint.reply(got.token, tag: 3, &m)                                  // end the domain with the code in word 0
            } catch { continue }                                                       // whoever it was has been ended meanwhile
        }
    }

    /// `registers N`, then a line for each of the faulting thread's saved registers (`name 0xvalue`); empty if they can't be read.
    static func registers(domain: UInt64, thread: UInt64) -> String {
        guard domain != 0 else { return "" }
        let opened = sys(Call.debug, 1, domain, thread)
        guard opened.status == 0 else { return "" }
        defer { _ = sys(Call.capClose, opened.r1) }
        var words: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                    UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                    UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let at = address(of: &words)
        let got = sys(Call.debug, 4, opened.r1, at, 40)
        guard got.status == 0 else { return "" }
        let n = min(Int(got.r1), registerNames.count)
        var out = "registers " + String(n) + "\n"
        var i = 0
        while i < n {
            out += registerNames[i] + " " + hexText(load64(at + UInt64(i) * 8)) + "\n"
            i += 1
        }
        _ = words.0
        return out
    }
}
