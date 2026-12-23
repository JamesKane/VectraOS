// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// What devmgr hands an ACPI device's driver, and what becomes of its
/// memory when the driver crashes (kernel-athanor/platform.cmake): over
/// drivers/test/mmio-rng, on QEMU's virtio-mmio entropy device.
@main
struct PlatformTest {
    static let service = "mmio-rng-acpi-_SB_.VR00"

    static func text(_ path: String) -> String {
        guard var f = try? Namespace.process?.open(path), let t = try? f.readText() else { return "" }
        return t
    }
    /// The driver's line of devmgr's `status`.
    static func line() -> String {
        for l in text("/devmgr/status").utf8.split(separator: 0x0A) {
            for w in l.split(separator: 0x20) where w.elementsEqual(service.utf8) { return String(decoding: l, as: UTF8.self) }
        }
        return ""
    }
    static func holds(_ text: String, _ part: String) -> Bool {
        let t = Array(text.utf8), p = Array(part.utf8)
        var i = 0
        while i + p.count <= t.count {
            var k = 0
            while k < p.count, t[i + k] == p[k] { k += 1 }
            if k == p.count { return true }
            i += 1
        }
        return false
    }
    /// The run's limit bounds it.
    static func until(_ condition: () -> Bool) { while !condition() { sleep(until: Clock.monotonic() + 20_000_000) } }

    static func main() {
        check(holds(line(), " running dma 0x0+0x10000000000"), "it runs, and its reach is its record's")
        let drivers = "/devmgr/drivers/" + service
        check(holds(text(drivers + "/status"), "filled yes"), "its device wrote its memory and interrupted")
        guard var ctl = try? Namespace.process?.open(drivers + "/ctl") else { return check(false, "its ctl opens") }
        _ = try? ctl.writeText("crash")
        // Another instance, whose device was reset before it said so.
        until { holds(text(drivers + "/status"), "filled yes") && holds(line(), " running ") }
        check(!holds(line(), "kept"), "and then nothing of the first's is kept")
        print("swift: platform passed")
    }
}
