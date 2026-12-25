// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys
import VX

/// What a person at the desktop would notice: a window that draws every frame it is given, and a faint tone through the audio service, with a line a
/// second of the frames drawn, the longest time between two, and the service's own count of periods it mixed late. It runs until the machine stops.
final class Tone: Sendable {
    let wrote = Locked<UInt64>(0)
    let failed = Locked(false)

    /// 16-bit stereo at 44,100 frames a second, 440 Hz at about a hundredth of full scale.
    func play(_ ns: Namespace) {
        let quarter: [Int] = [0, 29, 59, 87, 115, 141, 167, 190, 212, 232, 249, 265, 277, 287, 294, 299, 300]
        guard var f = try? ns.open("/svc/audio/audio") else { failed.withLock { $0 = true }; return }
        var at = 0
        while true {
            var out: [UInt8] = []
            out.reserveCapacity(4096)
            for i in at..<(at + 1024) {
                let k = i * 440 * 64 / 44100 % 64
                let v = k <= 16 ? quarter[k] : k <= 32 ? quarter[32 - k] : k <= 48 ? -quarter[k - 32] : -quarter[64 - k]
                let b = UInt16(bitPattern: Int16(v)), low = UInt8(truncatingIfNeeded: b), high = UInt8(truncatingIfNeeded: b >> 8)
                out += [low, high, low, high]
            }
            guard (try? f.write(offset: 0, out)) == UInt32(out.count) else { failed.withLock { $0 = true }; return }
            at = (at + 1024) % 44100
            wrote.withLock { $0 += 1024 }
        }
    }
}

@main
struct SmoothTest {
    /// The lines of `text` that start with one of `words`, joined.
    static func pick(_ text: String, _ words: [String]) -> String {
        var out = ""
        for l in text.utf8.split(separator: 0x0A) where words.contains(where: { l.starts(with: $0.utf8) }) { out += "; " + String(decoding: l, as: UTF8.self) }
        return out
    }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        guard var loop = try? Loop(), let win = try? loop.openWindow("smooth", width: 640, height: 400) else { Process.fail("no window") }
        let tone = Tone()
        if (try? Thread.spawn { tone.play(ns) }.release()) == nil { Process.fail("no thread") }
        var seq: UInt64 = 0, frames = 0, longest: Int64 = 0, last = Clock.monotonic(), said = last, second = 0
        loop.requestFrame(win)
        while true {
            for e in loop.wait(until: Deadline(ns: Deadline.now.ns &+ 100_000_000)) where e.window == win {
                switch e.payload {
                case .configure(let c): seq = c.configSeq
                case .frame(let f):
                    let now = Clock.monotonic()
                    longest = max(longest, now - last)
                    last = now
                    if let px = loop.cpuSurface(win) {
                        let t = UInt32(truncatingIfNeeded: f.target.ns / 16_000_000)
                        px.fill((t &* 3 & 0xff) << 16 | (t &* 5 & 0xff) << 8 | (t &* 7 & 0xff))
                        try? loop.present(win, px, configSeq: seq)
                        frames += 1
                    }
                    loop.requestFrame(win)
                default: break
                }
            }
            let now = Clock.monotonic()
            guard now - said >= 1_000_000_000 else { continue }
            second += 1
            let sound = tone.failed.withLock { $0 } ? "; the tone FAILED" : pick(ns.readText("/svc/audio/status") ?? "", ["leases", "streams", "stream "])
            print("smoothtest: \(second) s: \(frames) frames in \((now - said) / 1_000_000) ms, longest wait \(max(longest, now - last) / 1000) us"
                + pick(ns.readText("/svc/windows/status") ?? "", ["late", "slowest"]) + sound)
            said = now; frames = 0; longest = 0
        }
    }
}
