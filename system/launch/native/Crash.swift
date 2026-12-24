// SPDX-License-Identifier: BSD-3-Clause

// The launcher's crash records (crash(6)): each fault no thread handled, of a service or of a program one started. The fault's words,
// the thread's registers and its frames are read while it waits for the verdict; services/crashd/lib renders the record and says what
// is merged and what goes. Once the service that keeps them answers (`keepCrashes`), the records are files of its volume, `crash/N`, numbered on
// from the ones there. The writes are a thread's own (the crash keeper), so the fault thread never waits on the volume.

import CrashD
import Fs
import IPC
import Node
import Sys

/// A record of this boot.
struct CrashRecord {
    var number: Int
    var crash: UserCrash
    var written = false                    // on the volume
    var counted = 1                        // the count its file's attribute has
}

/// The frame `debug` REGS_GET gives (ath-debug(2)), by name, and where in it the program counter's fellows are.
#if arch(arm64)
let registerNames: [String] = ["x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16",
                                     "x17", "x18", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28", "x29", "lr", "sp", "pc", "cpsr"]
let frameRegister = 29, linkRegister = 30
#else
let registerNames: [String] = ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15",
                                     "vector", "error", "rip", "cs", "rflags", "rsp", "ss"]
let frameRegister = 6, linkRegister = -1
#endif

/// What a fault's words say it was, by the names a record uses. An instruction the thread could not run comes as a `protection` fault at its
/// pc, and the syndrome says which: arm64's ESR, or on amd64 the trap's vector above its error code.
func faultName(kind: UInt64, syndrome: UInt64) -> String {
    if kind == 7 { return "out-of-memory" }                              // a page fault too, by the syndrome
    #if arch(arm64)
    if CrashFile.isExternalAbort(syndrome: syndrome) { return "external-abort" }
    let why = syndrome >> 26 & 0x3f
    if why == 0x3c { return "sw-breakpoint" }
    if why == 0x00 || why == 0x0e { return "undefined-instruction" }
    if why == 0x22 || why == 0x26 { return "unaligned-access" }
    let page = why == 0x20 || why == 0x24
    #else
    let why = syndrome >> 32
    if why == 3 { return "sw-breakpoint" }
    if why == 1 { return "hw-breakpoint" }
    if why == 6 { return "undefined-instruction" }
    if why == 17 { return "unaligned-access" }
    let page = why == 0
    #endif
    if kind == 4 { return "undefined-instruction" }
    if kind == 5 { return "unaligned-access" }
    return page && (kind == 1 || kind == 2) ? "fatal-page-fault" : "general"
}

/// The first run of digits in `text` as a number (0 if none).
func leadingNumber(_ text: String) -> UInt64 {
    var n: UInt64 = 0, any = false
    for b in text.utf8 {
        if b >= 0x30 && b <= 0x39 { n = n * 10 + UInt64(b - 0x30); any = true } else if any { break }
    }
    return n
}

/// The volume's side of the records, used by the keeper's thread alone after `load`.
final class CrashKeeper {
    var volume: FsIPC.DirectoryClient
    /// Its service's `ctl`.
    var ctl: NodeIPC.NodeClient?
    var toldFirst = false
    init(volume: consuming FsIPC.DirectoryClient, ctl: consuming NodeIPC.NodeClient?) { self.volume = volume; self.ctl = ctl }

    /// What was written is on the disk: a machine that stops now keeps it.
    func sync() -> Bool { (try? ctl?.writeText("sync")) != nil }

    /// Counts this boot in the volume's `boot-count`; nil if the volume takes no changes.
    func countBoot(_ root: consuming NodeIPC.NodeClient) -> UInt64? {
        let n = leadingNumber((try? root.readText("boot-count")) ?? "") + 1
        if (try? root.stat("boot-count", fields: 0)) == nil, (try? root.create("boot-count", kind: .file)) == nil { return nil }
        // Counts only grow, so a longer one leaves nothing of the last.
        guard (try? root.write("boot-count", offset: 0, Array((String(n) + "\n").utf8))) != nil, sync() else { return nil }
        return n
    }

    /// The directory, made if `create` and need be: a volume that has had no crash has none.
    func folder(create: Bool) -> FsIPC.DirectoryClient? {
        if let dir = try? volume.directory("crash") { return dir }
        return create ? try? volume.makeDirectory("crash") : nil
    }

    /// The records there, for their numbers and the bounds.
    func load() -> [CrashBook.Entry] {
        var out: [CrashBook.Entry] = []
        guard var dir = folder(create: false) else { return out }
        for e in (try? dir.listAll(attributes: ["Crash:Time"])) ?? [] {
            guard let n = Self.number(e.name) else { continue }
            var time: Int64 = 0
            for a in e.attributes where NodeIPC.same(a.name, "Crash:Time") { time = a.int64Value ?? 0 }
            out.append(CrashBook.Entry(number: n, cause: nil, time: time, size: Int(e.size)))
        }
        return out
    }

    /// A record's name as its number: digits alone.
    static func number(_ name: String) -> Int? {
        var n = 0, digits = 0
        for b in name.utf8 {
            guard b >= 0x30, b <= 0x39, digits < 9 else { return nil }
            n = n * 10 + Int(b - 0x30); digits += 1
        }
        return digits > 0 ? n : nil
    }

    /// Writes a record and its attributes; false if the volume refused.
    func write(_ r: CrashRecord) -> Bool {
        guard var dir = folder(create: true), var file = try? dir.makeFile(String(r.number)) else { return false }
        guard (try? file.write(Array(CrashFile.render(r.crash).utf8))) != nil else { return false }
        let attributes: [FsIPC.Attribute] = [
            .string("Crash:Kind", "user"), .string("Crash:Program", r.crash.program), .int64("Crash:Pid", Int64(bitPattern: r.crash.pid)),
            .int64("Crash:Time", r.crash.time), .string("Crash:Fault", r.crash.exception),
            .string("Crash:Address", CrashFile.hex(r.crash.address)), .int64("Crash:Count", Int64(r.crash.count)),
        ]
        for a in attributes { _ = try? file.setAttribute(a) }
        guard sync() else { return false }
        if !toldFirst { toldFirst = true; note("the first crash record of this boot is on /data") }
        return true
    }

    func count(_ number: Int, _ count: Int) {
        guard var dir = folder(create: false), var file = try? dir.file(String(number)) else { return }
        _ = try? file.setAttribute(.int64("Crash:Count", Int64(count)))
    }

    func remove(_ number: Int) {
        guard let dir = try? volume.walk(to: "crash") else { return }
        var client = NodeIPC.NodeClient(channel: dir)
        _ = try? client.remove(String(number))
    }
}

/// This boot's records, oldest first, and the book that bounds them with the volume's.
final class CrashRecords: @unchecked Sendable {
    struct State {
        var book = CrashBook()
        var records: [CrashRecord] = []
        var gone: [Int] = []                 // numbers to remove from the volume
        var keeping = false
    }
    let state = Locked(State())
    let bell: Kept?                        // raised for the keeper when there is something to write

    init() { if let made = try? Signal.create() { bell = Kept(made) } else { bell = nil } }

    func add(_ crash: UserCrash) {
        let cause = CrashCause(program: crash.program, exception: crash.exception, pc: CrashFile.relative(crash.pc, crash.objects))
        let size = CrashFile.render(crash).utf8.count
        state.withLock { s in
            switch s.book.note(cause, time: crash.time, size: size) {
            case .merge(let number, let count):
                var i = 0
                while i < s.records.count { if s.records[i].number == number { s.records[i].crash.count = count }; i += 1 }
            case .new(let number, let evict):
                for n in evict {
                    s.records.removeAll { $0.number == n }
                    if s.keeping { s.gone.append(n) }
                }
                s.records.append(CrashRecord(number: number, crash: crash))
            }
        }
        if let bell { try? Signal.raise(bell.handle, 1) }
    }

    /// Waits until the volume has every record, `deadline` at most; at once where none are kept.
    func written(by deadline: Int64) {
        while Clock.monotonic() < deadline {
            let waits = state.withLock { s -> Bool in
                guard s.keeping else { return false }
                for r in s.records where !r.written || r.counted != r.crash.count { return true }
                return false
            }
            guard waits else { return }
            sleep(until: Clock.monotonic() + 5_000_000)
        }
    }

    /// The `crash` file: this boot's records as their files are, apart by a blank line, with how often each has happened by now.
    func text() -> String {
        let records = state.withLock { $0.records }
        var out = ""
        for r in records {
            if !out.isEmpty { out += "\n" }
            out += CrashFile.render(r.crash)
        }
        return out
    }

    /// Counts the boot on the volume, the directory `path` of the tree `channel` is, reads which records it has, numbers this boot's on
    /// from them, and starts the keeper's thread. Once a boot, and only on a volume that is there.
    func keep(on channel: consuming Handle, at path: String) {
        guard bell != nil, state.withLock({ s in !s.keeping }) else { return }
        var service = NodeIPC.NodeClient(channel: channel)
        guard let root = try? service.open(path), let dir = try? service.open(path),
              let volume = try? FsIPC.DirectoryClient(connect: dir.takeChannel()) else { return note("no volume to keep crash records on") }
        let keeper = CrashKeeper(volume: volume, ctl: try? service.open("ctl"))
        guard let boot = keeper.countBoot(root) else { return note("the volume takes no crash records") }
        let earlier = keeper.load()
        var last = 0
        for e in earlier where e.number > last { last = e.number }
        state.withLock { s in
            s.keeping = true
            var entries = earlier
            for e in s.book.entries { var moved = e; moved.number += last; entries.append(moved) }
            s.book = CrashBook(existing: entries)
            var i = 0
            while i < s.records.count { s.records[i].number += last; i += 1 }
        }
        note("boot \(boot) of the volume: crash records go to /data/crash, \(earlier.count) from earlier boots")
        _ = try? Worker { [self] in run(keeper) }
    }

    func run(_ keeper: CrashKeeper) {
        while true {
            let (gone, todo) = state.withLock { s -> ([Int], [CrashRecord]) in
                var out: [CrashRecord] = []
                for r in s.records where !r.written || r.counted != r.crash.count { out.append(r) }
                defer { s.gone = [] }
                return (s.gone, out)
            }
            for n in gone { keeper.remove(n) }
            for r in todo {
                if r.written { keeper.count(r.number, r.crash.count) } else if !keeper.write(r) { continue }
                state.withLock { s in
                    var i = 0
                    while i < s.records.count {
                        if s.records[i].number == r.number { s.records[i].written = true; s.records[i].counted = r.crash.count }
                        i += 1
                    }
                }
            }
            guard let bell, (try? Signal.wait(bell.handle, mask: 1)) != nil else { return }
        }
    }
}

extension Launcher {
    /// Keeps the crash records on `service`'s volume, the directory `path` of its tree, from now on: called once it answers, before what mounts the
    /// volume starts.
    public func keepCrashes(on service: String, at path: String) {
        guard let s = self.service(service), let channel = try? s.place.client() else { return }
        backing.crashes.keep(on: channel, at: path)
    }

    /// How long the reset after a fault of the one that holds the hardware waits for its record to be on the volume.
    static var recordPatience: Int64 { 1_000_000_000 }

    /// The faults no thread handled, as calls: each is written down (`crash`) and its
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
                // The thread waits for the verdict: its registers are saved.
                let made = program?.instance ?? s?.place.running.withLock { $0 }
                let kinds = ["?", "unmapped", "protection", "bus", "illegal", "alignment", "other", "out of memory"]
                let kind = m[1] < UInt64(kinds.count) ? kinds[Int(m[1])] : "kind " + String(m[1])
                var what = "\(kind) at \(hexText(m[2]))"
                #if arch(arm64)
                if CrashFile.isExternalAbort(syndrome: m[5]) {
                    // An SError comes some instructions after the access, and says no address.
                    what = "external abort, " + (m[5] >> 26 & 0x3f == 0x2f ? "an access before this pc was refused" : "refused at \(hexText(m[2]))")
                        + ", syndrome \(hexText(m[5]))"
                }
                #endif
                note("\(name) faulted: \(what), pc \(hexText(m[3]))")
                let root = program == nil && s.map { holdsRoot($0) } ?? false
                var frames = ""
                // Out of memory, a record of the one that holds the hardware would only be more to ask for.
                if let made, !(root && m[1] == 7) {
                    let crash = Self.crash(name, made, [m[0], m[1], m[2], m[3], m[4], m[5]])
                    for at in crash.backtrace.prefix(10) { frames += " " + CrashFile.locate(at, crash.objects) }
                    backing.crashes.add(crash)
                }
                if !frames.isEmpty { note("\(name) was in" + frames) }                   // for a machine with nobody to read the record
                if root {
                    // The thread waits for the verdict, so its domain lives and its devices' memory is theirs still. The machine goes down with
                    // it so: no verdict is given, not even where the reset is refused.
                    backing.crashes.written(by: Clock.monotonic() + Self.recordPatience)
                    // Its other threads may still be able to quiet the devices, unless the one that waits holds what they need.
                    var said = Devices.mayRunOn
                    if let d = s?.manifest.shutdown { said = Devices(tell(name, d.file, d.text, last: shutdownPatience.said)) }
                    resetMachine("\(name) can't go on", devices: said)
                    continue
                }
                m.count = 1; m.handleCount = 0; m[0] = program == nil ? 0x46 : 0xfa17_0000_0000_0000 | m[2]
                try Endpoint.reply(got.token, tag: 3, &m)                                  // end the domain with the code in word 0
            } catch { continue }                                                       // whoever it was has been ended meanwhile
        }
    }

    /// What is known of the fault whose message was `words`, in the domain of `made`: `name`'s.
    static func crash(_ name: String, _ made: Instance, _ words: [UInt64]) -> UserCrash {
        let thread = words[0], kind = words[1], address = words[2], pc = words[3], sp = words[4], syndrome = words[5]
        let domain = made.domain.raw
        var objects: [CrashObject] = []
        for c in made.code { objects.append(CrashObject(base: c.base, size: c.size, permissions: "r-x", offset: c.offset, name: c.name)) }
        let saved = registers(domain: domain, thread: thread)
        var named: [(String, UInt64)] = []
        var i = 0
        while i < saved.count { named.append((registerNames[i], saved[i])); i += 1 }
        let frame = frameRegister < saved.count ? saved[frameRegister] : 0
        let link = linkRegister >= 0 && linkRegister < saved.count ? saved[linkRegister] : 0
        let calls = CrashFile.backtrace(pc: pc, fp: frame, link: link, record: 0) { at, count in
            read(domain: domain, at: at, count: count)
        }
        let exception = faultName(kind: kind, syndrome: syndrome)
        // An instruction's fault has its own address in place of one it reached for.
        let reached = kind == 1 || address != pc ? address : 0
        return UserCrash(program: name, pid: task(domain), tid: thread, time: Clock.realtime() / 1_000_000_000, exception: exception,
                         address: reached, pc: pc, sp: sp, threads: [(thread, named)], backtrace: calls, objects: objects)
    }

    /// The faulting thread's saved registers, in the frame's order; empty if they can't be read.
    static func registers(domain: UInt64, thread: UInt64) -> [UInt64] {
        let opened = sys(Call.debug, 1, domain, thread)
        guard opened.status == 0 else { return [] }
        defer { close(raw: opened.r1) }
        var words = [UInt64](repeating: 0, count: 40)
        let got = words.withUnsafeMutableBufferPointer { b in
            sys(Call.debug, 4, opened.r1, unsafe UInt64(UInt(bitPattern: b.baseAddress)), 40)
        }
        guard got.status == 0 else { return [] }
        words.removeLast(40 - min(Int(got.r1), registerNames.count))
        return words
    }

    /// `count` bytes (whole words) of the domain's memory at `address`, if it can read them itself.
    static func read(domain: UInt64, at address: UInt64, count: Int) -> [UInt8]? {
        guard address & 7 == 0, count & 7 == 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        let got = bytes.withUnsafeMutableBytes { b in
            sys(Call.debug, 6, domain, address, unsafe UInt64(UInt(bitPattern: b.baseAddress)), UInt64(count / 8))
        }
        return got.status == 0 && got.r1 == UInt64(count / 8) ? bytes : nil
    }
}
