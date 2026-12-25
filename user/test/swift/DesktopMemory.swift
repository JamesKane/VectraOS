// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// What the idle desktop holds, for a board (desktop-memory(8)): at 45 s after the kernel's entry, with nobody at the desk, the launcher's
/// `memory`, a line for each service, and the sum of the shares of all but this program as `desktop.rss`; how long reading it takes; then the
/// GPU's firmware is halted and the machine asked to reboot.
@main
struct DesktopMemory {
    static func say(_ line: String) { print("desktop-memory: " + line) }

    static func number(_ digits: ArraySlice<UInt8>) -> UInt64? {
        var n: UInt64 = 0
        for d in digits {
            guard d >= 0x30, d <= 0x39 else { return nil }
            n = n * 10 + UInt64(d - 0x30)
        }
        return digits.isEmpty ? nil : n
    }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        let gpu = BoardGPU(ns, name: "desktop-memory")
        sleep(until: 45_000_000_000)
        var failed = 0, total: UInt64 = 0, desktop = 0
        for line in BoardGPU.lines(ns.readText("/svc/launcher/memory")) {
            say(line)
            let words = Array(line.utf8).split(separator: 0x20)
            guard words.count == 7, let own = number(words[4]), let share = number(words[6]), own <= share else {
                say("not a line of the launcher's memory")
                failed += 1
                continue
            }
            if words[0].elementsEqual("desktop-memory".utf8) { continue }
            total += share
            for name in ["windows", "tracker", "deskbar"] where words[0].elementsEqual(name.utf8) && own > 0 { desktop += 1 }
        }
        if desktop != 3 {
            say("the window server, Tracker and Deskbar don't each hold memory")
            failed += 1
        }
        for l in BoardGPU.lines(ns.readText("/proc/memory")) { say("machine: " + l) }
        // The first reading is above, so these find the caches warm, as a program that refreshes does.
        var took: [Int64] = []
        for _ in 0..<21 {
            let start = Clock.monotonic()
            if (ns.readText("/svc/launcher/memory") ?? "").isEmpty { failed += 1 }
            took.append(Int64(Clock.monotonic() - start))
            sleep(until: Clock.monotonic() + 100_000_000)
        }
        took.sort()
        say("a reading takes \(took[10]) ns, the median of 21, from \(took[0]) to \(took[20])")
        print("budget name=desktop.rss value=\(total) unit=bytes limit=268435456")
        say(failed == 0 ? "passed" : "FAILED, \(failed) checks")
        gpu.end()
    }
}
