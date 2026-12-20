// The launcher's crash records (crash(6)): each fault no thread handled, with the faulting thread's registers, which `debug` REGS_GET reads while
// the thread waits for the verdict. Once taisced answers, the records go to the volume as `/data/crash/BOOT-N` (the volume's boot count, the
// fault's number this boot), the last 32 kept; the ones earlier boots left there are read back first, so the `crash` node lists them too.
// The writes are a thread's own (the crash keeper), so the fault thread never waits on the volume.

import Sys
import IPC
import Node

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

/// The volume's side of the records: a session on taisced's tree, used by the keeper's thread alone after `load`.
final class CrashKeeper {
    var client: NodeIPC.NodeClient
    let boot: UInt64
    var toldFirst = false
    init(client: consuming NodeIPC.NodeClient, boot: UInt64) { self.client = client; self.boot = boot }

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
        guard (try? client.write("crash/" + name, offset: 0, Array(body.utf8))) != nil else { return false }
        if !toldFirst { toldFirst = true; say("the first crash record of this boot is on /data") }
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

extension Launch {
    /// The `crash` node: each record, `crash N` and `boot B` (once the volume has said which) then its lines, apart by a blank line.
    func crashText() -> String {
        var out = ""
        var first = true
        for r in crashes {
            if !first { out += "\n" }
            first = false
            out += "crash " + String(r.n) + "\n"
            let b = r.boot != 0 ? r.boot : thisBoot
            if b != 0 { out += "boot " + String(b) + "\n" }
            out += r.body
        }
        return out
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

    /// Once taisced answers: reads the volume's boot count and the records earlier boots left (before anything that mounts /data starts, so a
    /// reader of `crash` sees them), then starts the keeper's thread, which writes this boot's records as they come.
    func keepCrashes(on endpoint: UInt64) {
        let copy = sys(Call.capCopy, endpoint, Rights.call.bits | Rights.grant.bits)
        guard copy.status == 0 else { return }
        guard let session = try? IPCSession.attach(to: Handle(raw: copy.r1)) else { return }
        var client = NodeIPC.NodeClient(session: session)
        let boot = leadingNumber((try? client.readText("boot-count")) ?? "")
        let keeper = CrashKeeper(client: client, boot: boot)
        let earlier = keeper.load()
        let signal = sys(Call.signalCreate)
        guard signal.status == 0 else { return }
        lock.withLock {
            thisBoot = boot
            crashes = earlier + crashes
            if crashes.count > 32 { crashes.removeFirst(crashes.count - 32) }
            crashSignal = signal.r1
        }
        say("crash records go to /data/crash, \(earlier.count) from earlier boots")
        _ = try? Thread.spawn { self.runKeeper(keeper) }.release()
    }

    func runKeeper(_ keeper: CrashKeeper) {
        while true {
            let todo: [(n: UInt64, body: String)] = lock.withLock {
                var out: [(n: UInt64, body: String)] = []
                for r in crashes where !r.written && (r.boot == 0 || r.boot == thisBoot) { out.append((r.n, r.body)) }
                return out
            }
            for t in todo where keeper.write(t.n, t.body) {
                lock.withLock {
                    var i = 0
                    while i < crashes.count {
                        if crashes[i].n == t.n, crashes[i].boot == 0 || crashes[i].boot == thisBoot { crashes[i].written = true; crashes[i].boot = thisBoot }
                        i += 1
                    }
                }
            }
            if !todo.isEmpty { keeper.prune() }
            let waited = sys(Call.signalWait, crashSignal, 1, 0)
            if waited.status != 0 { return }
        }
    }
}
