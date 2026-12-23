// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// A board's sound, with nobody to ask it for any: a second and a half of a
/// 440 Hz tone at half scale on the first sound device, at the level its
/// driver starts with; one line of what came of it, and the drivers' lines
/// where there is no sound; then the machine is asked to reboot.
@main
struct ToneTest {
    static var frames: Int { 66150 }

    /// 16-bit stereo at 44,100 frames a second, a quarter wave from a table.
    static func tone(_ first: Int, _ count: Int) -> [UInt8] {
        let quarter: [Int] = [0, 1568, 3122, 4644, 6122, 7538, 8880, 10134, 11314, 12370, 13304, 14110, 14782, 15314, 15706, 15926, 16000]
        var out: [UInt8] = []
        out.reserveCapacity(count * 4)
        for f in first..<(first + count) {
            let k = f * 440 * 64 / 44100 % 64
            let v = k <= 16 ? quarter[k] : k <= 32 ? quarter[32 - k] : k <= 48 ? -quarter[k - 32] : -quarter[64 - k]
            let b = UInt16(bitPattern: Int16(v)), low = UInt8(truncatingIfNeeded: b), high = UInt8(truncatingIfNeeded: b >> 8)
            out += [low, high, low, high]
        }
        return out
    }

    /// The line of `text` that starts with `first`, or nothing.
    static func line(_ text: String, _ first: String) -> String {
        for l in text.utf8.split(separator: 0x0A) where l.starts(with: first.utf8) { return String(decoding: l, as: UTF8.self) }
        return ""
    }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        var found = false
        let deadline = Clock.monotonic() + 20_000_000_000
        while true {
            if (try? ns.open("/dev/audio/0/data")) != nil { found = true }
            if found || Clock.monotonic() >= deadline { break }
            sleep(until: Clock.monotonic() + 100_000_000)
        }
        if found, var f = try? ns.open("/dev/audio/0/data") {
            var done = 0, failed = ""
            while done < frames, failed.isEmpty {
                let n = min(2048, frames - done)
                do throws(NodeIPC.NodeClient.Failure) {
                    if try f.write(offset: 0, tone(done, n)) == UInt32(n * 4) { done += n } else { failed = "cut short" }
                } catch { failed = "refused" }
            }
            // It stops once what it was given is played.
            var stat = ""
            let end = Clock.monotonic() + 10_000_000_000
            while Clock.monotonic() < end {
                stat = ns.readText("/dev/audio/0/stat") ?? ""
                if !line(stat, "out stopped").isEmpty { break }
                sleep(until: Clock.monotonic() + 50_000_000)
            }
            print("tonetest: played \(done) of \(frames) frames" + (failed.isEmpty ? "" : ", then " + failed) + "; " + (line(stat, "out stopped").isEmpty ? line(stat, "out running") : line(stat, "out stopped")))
        } else {
            print("tonetest: no sound device")
        }
        if !found || done(ns) { report(ns) }
        var ctl = try? ns.open("/svc/machine/ctl")
        if (try? ctl?.writeText("reboot")) == nil { Process.fail("the reboot was refused") }
    }

    /// Whether the board's drivers are there to report on.
    static func done(_ ns: Namespace) -> Bool { !(ns.readText("/devmgr/power") ?? "").isEmpty }

    /// devmgr's `power`, and the status of each driver of a platform device.
    static func report(_ ns: Namespace) {
        for l in (ns.readText("/devmgr/power") ?? "").utf8.split(separator: 0x0A) { print("tonetest: power: " + String(decoding: l, as: UTF8.self)) }
        for e in (try? ns.list("/devmgr/drivers")) ?? [] {
            var platform = false
            for name in ["scmi-", "sky1-", "hda-"] where e.name.utf8.starts(with: name.utf8) { platform = true }
            guard platform else { continue }
            for l in (ns.readText("/devmgr/drivers/" + e.name + "/status") ?? "").utf8.split(separator: 0x0A) {
                print("tonetest: " + e.name + ": " + String(decoding: l, as: UTF8.self))
            }
        }
    }
}
