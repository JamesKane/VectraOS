// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// A run of the volume on a board, with nobody to ask (volume-run(8)): one
/// step, named on the boot's command line, and then the machine is asked to
/// restart, which has fs commit and devmgr quiet the disks first. Everything
/// it writes is in one directory of its own on the volume, and it says each
/// path before it touches it. With no step it does nothing.
@main
struct VolumeRun {
    static var folder: String { "/data/volume-run" }
    /// The files of `files`, by number from 1, and what each holds: a few bytes, a block, one that ends inside a block, and two of many blocks.
    static var sizes: [Int] { [1, 4096, 100_001, 1 << 20, 6 << 20] }
    /// How long a step has once the volume is open, unless `volume-run.seconds=` says.
    static var patience: Int64 { 300 }

    /// What it is doing, for the deadline's line.
    static let doing = Locked<StaticString>("starting")
    /// When the deadline began to count; 0 while a passphrase is waited for.
    static let began = Locked<Int64>(0)
    /// `volume-run.hold=`: the path said, as `removing:3`, at which it goes no further, for a test to end the machine there.
    nonisolated(unsafe) static var hold: [UInt8] = []

    static func main() {
        var step: [UInt8] = [], seconds = patience
        for w in Startup.current.environment {
            if let v = value(w, "volume-run.step=") { step = v }
            if let v = value(w, "volume-run.seconds="), let n = number(v), n > 0 { seconds = n }
        }
        for w in Startup.current.environment { if let v = value(w, "volume-run.hold=") { unsafe hold = v } }
        guard !step.isEmpty else { return print("volume-run: no step is named (volume-run.step=): nothing is done") }
        guard let ns = Namespace.process else { return print("volume-run: FAILED: no namespace") }
        began.withLock { $0 = Clock.monotonic() }
        let most = seconds * 1_000_000_000
        _ = try? Thread.spawn {
            while true {
                sleep(until: Clock.monotonic() + 200_000_000)
                let from = began.withLock { $0 }
                if from != 0, Clock.monotonic() - from > most { break }
            }
            let at = doing.withLock { $0 }
            print("volume-run: FAILED: out of time, \(most / 1_000_000_000) s, at: \(at)")
            restart(ns)
        }.release()

        let passed: Bool
        switch step {
        case Array("dry".utf8): passed = dry(ns)
        case Array("count".utf8): passed = opened(ns) && count(ns)
        case Array("files".utf8): passed = opened(ns) && files(ns)
        case Array("wait".utf8):
            now("waiting for the deadline, as `wait` does")
            while true { sleep(until: Clock.monotonic() + 1_000_000_000) }
        default: passed = no("no step of that name")
        }
        now("ending")
        report(ns)
        print("volume-run: " + String(decoding: step, as: UTF8.self) + (passed ? ": passed" : ": FAILED"))
        restart(ns)
    }

    // MARK: The steps

    /// The image that writes nothing: no disk may be written, and fs serves no volume.
    static func dry(_ ns: Namespace) -> Bool {
        now("waiting for fs to say it has no volume")
        while true {
            let status = lines(ns, "/svc/fs/status")
            if let first = status.first {
                if first.elementsEqual("volume failed".utf8) { break }
                return no("fs has a volume, and none was to be mounted")
            }
            pause()
        }
        now("reading the disks' statuses")
        let disks = disks(ns)
        guard !disks.isEmpty else { return no("no NVMe disk") }
        for d in disks where !d.contains(Array("read-only true".utf8)) || !d.contains(Array("writable -".utf8)) {
            return no("a disk may be written")
        }
        return true
    }

    /// The volume is open and passed its check, on the one partition of an NVMe disk that may be written.
    static func opened(_ ns: Namespace) -> Bool {
        now("waiting for the volume to open and be checked")
        var asked = false
        while true {
            var passed = false, failed = false, locked = false, missing = false
            for l in lines(ns, "/svc/fs/status") {
                if l.starts(with: "check passed".utf8) { passed = true }
                if l.starts(with: "check FAILED".utf8) { failed = true }
                if l.starts(with: "volume locked".utf8) { locked = true }
                if l.elementsEqual("volume failed".utf8) { missing = true }
            }
            if failed { return no("the volume did not pass its check: nothing of this program's is written") }
            if missing { return no("fs could not open the volume") }
            if locked != asked {
                asked = locked
                let t = locked ? 0 : Clock.monotonic()
                began.withLock { $0 = t }
                print(locked ? "volume-run: waiting for the volume's passphrase, for as long as it takes" : "volume-run: the volume is unlocked")
            }
            if passed { break }
            pause()
        }
        var writable = 0
        for d in disks(ns) {
            for l in d where l.starts(with: "writable ".utf8) && !l.elementsEqual("writable -".utf8) { writable += 1 }
            if !d.contains(Array("read-only true".utf8)) { return no("a whole disk may be written") }
        }
        return writable == 1 || no("not one partition may be written, but another number")
    }

    /// One write, the launcher's: the volume's count of its boots.
    static func count(_ ns: Namespace) -> Bool {
        now("reading /data/boot-count")
        var text: [UInt8] = []
        while text.isEmpty {
            if let t = ns.readText("/data/boot-count") { text = Array(t.utf8.prefix { $0 != 0x0A }) }
            if text.isEmpty { pause() }
        }
        guard synced(ns) else { return false }
        guard let after = ns.readText("/data/boot-count") else { return no("/data/boot-count can't be read again") }
        print("volume-run: /data/boot-count is " + String(decoding: Array(after.utf8.prefix { $0 != 0x0A }), as: UTF8.self)
            + ", which the launcher wrote; this program wrote nothing")
        return true
    }

    /// Two boots: the first writes the files, the second finds them and removes them. `complete` is there from when they are durable, and
    /// `removing` from before the first is removed, so a boot after a power cut knows which it is.
    static func files(_ ns: Namespace) -> Bool {
        now("looking for the directory of an earlier boot")
        guard let there = try? ns.list(folder, fields: 0) else { return write(ns) }
        var names: [[UInt8]] = []
        for e in there { names.append(Array(e.name.utf8)) }
        var known: [[UInt8]] = [Array("complete".utf8), Array("last".utf8), Array("removing".utf8)]
        for n in 1...sizes.count { known.append(name(n)) }
        for n in names where !known.contains(n) { return no("the directory holds a file that isn't this program's: it is left as it is") }
        if names.contains(Array("removing".utf8)) {
            print("volume-run: files: an earlier boot was cut as it removed them: the rest goes")
            return removeAll(ns, names)
        }
        guard names.contains(Array("complete".utf8)) else {
            print("volume-run: files: an earlier boot was cut before they were durable: they are written again")
            return removeAll(ns, names) && write(ns)
        }
        now("reading the files of an earlier boot")
        for n in 1...sizes.count {
            guard right(ns, name(n), n) else { return no("a file that was durable is not what was written: all are left as they are") }
        }
        // Written after the last sync: the restart's own commit is what keeps it.
        let last = names.contains(Array("last".utf8)) ? (try? read(ns, Array("last".utf8))) ?? [] : []
        guard last.isEmpty || last == Array("last".utf8) else { return no("`last` is not what was written: all are left as they are") }
        print("volume-run: files: all \(sizes.count) are what an earlier boot wrote")
        print(last.isEmpty ? "volume-run: files: the write after the last sync isn't there: that boot was cut"
            : "volume-run: files: the write after the last sync is there: the restart kept it")
        return removeAll(ns, names)
    }

    static func write(_ ns: Namespace) -> Bool {
        now("writing the files")
        say("making ", [])
        guard (try? ns.create(folder, kind: .directory)) != nil else { return no("the directory can't be made") }
        for n in 1...sizes.count {
            guard put(ns, name(n), count: sizes[n - 1], file: n) else { return no("a write failed") }
        }
        guard synced(ns) else { return false }
        now("reading them back")
        for n in 1...sizes.count { guard right(ns, name(n), n) else { return no("a file reads back differently") } }
        print("volume-run: files: all \(sizes.count) read back")
        guard put(ns, Array("complete".utf8), count: 1, file: 0), synced(ns) else { return no("`complete` can't be written") }
        print("volume-run: files: durable; the next boot looks for them")
        now("writing after the last sync")
        guard put(ns, Array("last".utf8), text: Array("last".utf8)) else { return no("`last` can't be written") }
        return true
    }

    static func removeAll(_ ns: Namespace, _ names: [[UInt8]]) -> Bool {
        now("removing the files")
        let removing = Array("removing".utf8), complete = Array("complete".utf8)
        if !names.contains(removing) {
            guard put(ns, removing, count: 1, file: 0), synced(ns) else { return no("`removing` can't be written") }
        }
        for n in names where n != removing && n != complete { guard remove(ns, n) else { return no("a file can't be removed") } }
        guard synced(ns) else { return false }
        if names.contains(complete), !remove(ns, complete) { return no("`complete` can't be removed") }
        guard remove(ns, removing), remove(ns, []), synced(ns) else { return no("the directory can't be removed") }
        guard (try? ns.list(folder, fields: 0)) == nil else { return no("the directory is still there") }
        print("volume-run: files: removed, and nothing else was touched")
        return true
    }

    // MARK: The files

    static func name(_ n: Int) -> [UInt8] { [0x30 + UInt8(n)] }

    static func path(_ name: [UInt8]) -> String {
        var p = Array(folder.utf8)
        if !name.isEmpty { p.append(0x2F); p += name }
        return String(decoding: p, as: UTF8.self)
    }

    /// `what` ("writing "), and the path; where the command line says so, no further.
    static func say(_ what: StaticString, _ name: [UInt8]) {
        print("volume-run: \(what)" + path(name))
        var at: [UInt8] = []
        var i = 0
        while i < what.utf8CodeUnitCount - 1 { at.append(unsafe what.utf8Start[i]); i += 1 }
        at.append(0x3A)
        at += name
        guard unsafe at == hold else { return }
        now("held, as volume-run.hold= says")
        print("volume-run: held")
        while true { sleep(until: Clock.monotonic() + 1_000_000_000) }
    }

    /// File `n`'s byte at `i`: no two blocks of it, and no two files, hold the same.
    static func byte(_ n: Int, _ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: i &* 31 &+ (i >> 8) &* 7 &+ (i >> 16) &* 13 &+ n &* 53) }

    static func put(_ ns: Namespace, _ name: [UInt8], count: Int, file: Int) -> Bool {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        var i = 0
        while i < count { bytes.append(byte(file, i)); i += 1 }
        return put(ns, name, text: bytes)
    }

    static func put(_ ns: Namespace, _ name: [UInt8], text bytes: [UInt8]) -> Bool {
        say("writing ", name)
        guard var f = try? ns.create(path(name), kind: .file) else { return false }
        var at = 0
        while at < bytes.count {
            let n = min(NodeIPC.maxIO, bytes.count - at)
            guard let went = try? f.write(offset: UInt64(at), Array(bytes[at..<(at + n)])), went > 0 else { return false }
            at += Int(went)
        }
        return true
    }

    static func read(_ ns: Namespace, _ name: [UInt8]) throws -> [UInt8] {
        var f = try ns.open(path(name))
        return try f.readAll()
    }

    static func right(_ ns: Namespace, _ name: [UInt8], _ n: Int) -> Bool {
        say("reading ", name)
        guard let bytes = try? read(ns, name), bytes.count == sizes[n - 1] else { return false }
        var i = 0
        while i < bytes.count { if bytes[i] != byte(n, i) { return false }; i += 1 }
        return true
    }

    static func remove(_ ns: Namespace, _ name: [UInt8]) -> Bool {
        say("removing ", name)
        guard var f = try? ns.open(path(name)) else { return false }
        return (try? f.remove()) != nil
    }

    /// fs commits, and answers once it is on the disk.
    static func synced(_ ns: Namespace) -> Bool {
        guard ns.writeText("/svc/fs/ctl", "sync") else { return no("fs's sync failed") }
        print("volume-run: synced")
        return true
    }

    // MARK: Saying

    static func now(_ what: StaticString) { doing.withLock { $0 = what } }
    static func pause() { sleep(until: Clock.monotonic() + 100_000_000) }
    static func no(_ why: StaticString) -> Bool { print("volume-run: FAILED: \(why)"); return false }

    /// Asks for the restart, the launcher's: it tells fs to commit and devmgr to quiet the disks, and then asks firmware.
    static func restart(_ ns: Namespace) {
        if !ns.writeText("/svc/machine/ctl", "reboot") { print("volume-run: FAILED: the restart was refused") }
    }

    static func lines(_ ns: Namespace, _ path: String) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for l in (ns.readText(path) ?? "").utf8.split(separator: 0x0A) { out.append(Array(l)) }
        return out
    }

    /// The status of each NVMe disk's driver.
    static func disks(_ ns: Namespace) -> [[[UInt8]]] {
        var out: [[[UInt8]]] = []
        for e in (try? ns.list("/devmgr/drivers")) ?? [] where e.name.utf8.starts(with: "nvme-".utf8) {
            out.append(lines(ns, "/devmgr/drivers/" + e.name + "/status"))
        }
        return out
    }

    /// What a person judges the run by, said again at its end: a serial console drops lines.
    static func report(_ ns: Namespace) {
        for d in disks(ns) {
            for l in d {
                for key in ["place ", "serial ", "read-only ", "writable ", "requests "] where l.starts(with: key.utf8) {
                    print("volume-run: disk: " + String(decoding: l, as: UTF8.self))
                }
            }
        }
        for l in lines(ns, "/svc/fs/status") {
            for key in ["volume ", "device ", "txg ", "check "] where l.starts(with: key.utf8) { print("volume-run: fs: " + String(decoding: l, as: UTF8.self)) }
        }
    }

    static func value(_ word: String, _ key: StaticString) -> [UInt8]? {
        let w = Array(word.utf8), n = key.utf8CodeUnitCount
        guard w.count > n else { return nil }
        var i = 0
        while i < n { if unsafe key.utf8Start[i] != w[i] { return nil }; i += 1 }
        return Array(w[n...])
    }

    static func number(_ digits: [UInt8]) -> Int64? {
        var n: Int64 = 0
        for d in digits { guard d >= 0x30, d <= 0x39, n < 1_000_000 else { return nil }; n = n * 10 + Int64(d - 0x30) }
        return digits.isEmpty ? nil : n
    }
}
