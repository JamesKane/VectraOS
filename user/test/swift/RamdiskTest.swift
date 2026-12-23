// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// ramdisk(4) as fs uses a disk: what it says it is, sectors written and
/// read back at both ends, writes it refuses, and empty again once its
/// service has been started anew (kernel-athanor/programs.cmake's
/// ramdisktest).
@main
struct RamdiskTest {
    static let size = 1 << 20, sector = 4096
    static let data = "/svc/ramdisk/sdZ0/data"

    static func main() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        let ctl = ns.readText("/svc/ramdisk/sdZ0/ctl") ?? ""
        check(has(ctl, "inquiry ramdisk0") && has(ctl, "geometry 256 4096") && has(ctl, "part data 0 256"), "its ctl says what it is")
        check(empty(ns, 0) && empty(ns, size - sector), "it starts empty")
        for at in [0, size - 3 * sector] {
            check(write(ns, at, pattern(at)), "three sectors written")
            check(read(ns, at, 3 * sector) == pattern(at), "and read back")
        }
        check(read(ns, size - 100, 100) == Array(pattern(size - 3 * sector).suffix(100)), "a read that is no whole sector")
        check(!write(ns, 10, [1, 2, 3]) && !write(ns, size, [UInt8](repeating: 1, count: sector)), "a part of a sector and one past the end are refused")
        check(ns.writeText("/svc/ramdisk/sdZ0/ctl", "flush\n"), "it flushes")
        check(ns.writeText("/svc/launcher/ctl", "restart ramdisk"), "its service is restarted")
        while !has(ns.readText("/svc/launcher/status") ?? "", "ramdisk running restarts 1") { sleep(until: Clock.monotonic() + 20_000_000) }
        while read(ns, 0, sector) == nil { sleep(until: Clock.monotonic() + 20_000_000) }  // running, and not yet answering
        check(empty(ns, 0) && empty(ns, size - sector), "the new one's disk is empty")
        print("swift: ramdisk passed")
    }

    static func pattern(_ seed: Int) -> [UInt8] {
        var out: [UInt8] = []
        for i in 0..<(3 * sector) { out.append(UInt8(truncatingIfNeeded: i &* 13 &+ (i >> 12) &* 5 &+ seed >> 12 &+ 1)) }
        return out
    }

    static func empty(_ ns: Namespace, _ at: Int) -> Bool {
        guard let bytes = read(ns, at, sector) else { return false }
        for b in bytes where b != 0 { return false }
        return true
    }

    static func read(_ ns: Namespace, _ at: Int, _ count: Int) -> [UInt8]? {
        guard var file = try? ns.open(data), let bytes = try? file.read(offset: UInt64(at), max: UInt32(count)), bytes.count == count else { return nil }
        return bytes
    }

    static func write(_ ns: Namespace, _ at: Int, _ bytes: [UInt8]) -> Bool {
        guard var file = try? ns.open(data), let n = try? file.write(offset: UInt64(at), bytes) else { return false }
        return Int(n) == bytes.count
    }

    /// Whether some line of `text` is `line`.
    static func has(_ text: String, _ line: String) -> Bool {
        for l in text.utf8.split(separator: 0x0A) where l.elementsEqual(line.utf8) { return true }
        return false
    }
}
