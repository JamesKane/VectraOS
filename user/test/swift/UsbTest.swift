// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// A board's USB, with nobody needed at it: each controller and what is on
/// its ports, each stick's partitions, then what a keyboard and a mouse
/// send for fifteen seconds, if somebody is there; then the machine is asked
/// to reboot. A device that attaches after the list was printed is said when it
/// comes. Nothing waits for a key, and nothing is written to a stick. What it
/// says is on the serial console alone: this image draws nothing, as a console
/// on the screen needs Radharc, so whoever types watches the serial console.
@main
struct UsbTest {
    static let shown: Int64 = 15

    static func lines(_ text: String) -> [String] {
        var out: [String] = []
        for l in text.utf8.split(separator: 0x0A) { out.append(String(decoding: l, as: UTF8.self)) }
        return out
    }

    static func has(_ text: String, _ part: String) -> Bool {
        let t = Array(text.utf8), p = Array(part.utf8)
        guard p.count <= t.count else { return false }
        for i in 0...(t.count - p.count) where t[i..<(i + p.count)].elementsEqual(p) { return true }
        return false
    }

    static func starts(_ line: String, _ any: [String]) -> Bool {
        for s in any where line.utf8.starts(with: s.utf8) { return true }
        return false
    }

    static func known(_ seen: [String], _ line: String) -> Bool {
        for s in seen where s.utf8.elementsEqual(line.utf8) { return true }
        return false
    }

    static func controllers(_ ns: Namespace) -> [(name: String, status: String)] {
        var out: [(name: String, status: String)] = []
        for e in (try? ns.list("/devmgr/drivers")) ?? [] where starts(e.name, ["xhci-", "ehci-"]) {
            out.append((e.name, ns.readText("/devmgr/drivers/" + e.name + "/status") ?? "no status"))
        }
        return out
    }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        // Until every driver has answered and every bus has been looked at.
        let deadline = Clock.monotonic() + 30_000_000_000
        var found = controllers(ns)
        while Clock.monotonic() < deadline {
            var ready = has(ns.readText("/devmgr/status") ?? "", " unanswered 0\n")
            found = controllers(ns)
            for c in found where !has(c.status, "bus ready\n") && !has(c.status, "FAILED") { ready = false }
            if ready { break }
            sleep(until: Clock.monotonic() + 100_000_000)
        }
        var seen: [String] = []
        for c in found {
            print("usbtest: " + c.name)
            for l in lines(c.status) where starts(l, ["acpi", "pci", "DMA", "xHCI", "EHCI", "legacy", "bus", "root port", "port ", "FAILED", "transfer errors"]) {
                if starts(l, ["port "]) { seen.append(c.name + " " + l) }
                print("usbtest:   " + l)
            }
        }
        for e in (try? ns.list("/dev")) ?? [] where e.name.utf8.starts(with: "sdU".utf8) {
            for l in lines(ns.readText("/dev/" + e.name + "/ctl") ?? "") where !has(l, "inquiry none") && starts(l, ["inquiry", "part"]) && !has(l, "part data 0 0") {
                print("usbtest: " + e.name + ": " + l)
            }
        }
        print("usbtest: \(found.count) controllers, \(seen.count) devices; keys and pointer moves are shown for \(shown) s")
        follow("/dev/kbd", "key")
        follow("/dev/mouse", "pointer")
        let end = Clock.monotonic() + shown * 1_000_000_000
        while Clock.monotonic() < end {
            for c in controllers(ns) {
                for l in lines(c.status) where starts(l, ["port "]) && !known(seen, c.name + " " + l) {
                    seen.append(c.name + " " + l)
                    print("usbtest: attached since: " + c.name + " " + l)
                }
            }
            sleep(until: Clock.monotonic() + 500_000_000)
        }
        for c in controllers(ns) {
            for l in lines(c.status) where starts(l, ["keys to", "pointer reports", "interrupts", "controller status", "slot "]) { print("usbtest: " + c.name + ": " + l) }
        }
        print("usbtest: rebooting")
        var ctl = try? ns.open("/svc/machine/ctl")
        if (try? ctl?.writeText("reboot")) == nil { Process.fail("the reboot was refused") }
    }

    /// Says what comes out of `path`, at most forty lines of it, on a thread
    /// of its own: a read there waits for good if nothing does.
    static func follow(_ path: String, _ what: String) {
        _ = try? Thread.spawn {
            guard let ns = Namespace.process, var file = try? ns.open(path) else { return print("usbtest: no " + path) }
            var said = 0
            while said < 40, let bytes = try? file.read(offset: 0, max: 128), !bytes.isEmpty {
                for m in bytes.split(separator: 0) {
                    print("usbtest: " + what + ": " + String(decoding: m, as: UTF8.self))
                    said += 1
                }
            }
        }.release()
    }
}
