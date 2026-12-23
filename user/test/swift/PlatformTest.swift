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

    /// A driver that never stops its device, and then each of `commands` for the machine: what is refused, however often it is asked for, and what
    /// goes on are the launcher's lines, which the host waits for, and this one's end, which ends the launch, changes neither (kernel-athanor/tools/check-passedover.sh).
    static func passedOver(_ commands: [String]) {
        guard var ctl = try? Namespace.process?.open("/devmgr/drivers/" + service + "/ctl") else { return check(false, "its ctl opens") }
        check((try? ctl.writeText("hang")) != nil, "it is told to hang")
        for command in commands {
            guard var machine = try? Namespace.process?.open("/svc/machine/ctl") else { return check(false, "the machine's ctl opens") }
            check((try? machine.writeText(command)) != nil, "a restart is asked for")
        }
    }

    static func main() {
        check(holds(line(), " running dma 0x0+0x10000000000"), "it runs, and its reach is its record's")
        for w in Startup.current.environment {
            if NodeIPC.same(w, "platformtest.step=reboot") { return passedOver(["reboot"]) }
            if NodeIPC.same(w, "platformtest.step=warm") { return passedOver(["warmboot", "warmboot", "reboot"]) }
        }
        let drivers = "/devmgr/drivers/" + service
        check(holds(text(drivers + "/status"), "filled yes"), "its device wrote its memory and interrupted")
        check(holds(text(drivers + "/status"), "firmware 20 absent"), "it reads the file its record names, and misses one the image lacks")
        check(holds(text(drivers + "/status"), "power unknown\n"), "nothing says that a device with no power resource is on")
        check(holds(text(drivers + "/status"), "clocks links .\n"), "it may read its clocks and links, of which its firmware names none")
        // Which instance it is, so that a wait for the next sees it.
        check(holds(text(drivers + "/status"), "instance 1\n"), "it is the first of its hosts")
        guard var ctl = try? Namespace.process?.open(drivers + "/ctl") else { return check(false, "its ctl opens") }
        _ = try? ctl.writeText("crash")
        // Another instance, whose device was reset before it said so.
        until { holds(text(drivers + "/status"), "instance 2\n") && holds(line(), " running ") }
        check(!holds(line(), "kept"), "and then nothing of the first's is kept")
        // Another, that leaves its device's interrupt up: the next host's line has fired before the host has begun, which it must not
        // take for its own request's.
        if var again = try? Namespace.process?.open(drivers + "/ctl") { _ = try? again.writeText("crash standing") }
        until { holds(text(drivers + "/status"), "instance 3\n") && holds(line(), " running ") }
        // Its power, by devmgr's ctl: off ends its host, on starts another.
        guard var manager = try? Namespace.process?.open("/devmgr/ctl") else { return check(false, "devmgr's ctl opens") }
        let power = "/devmgr/power"
        check(holds(text(power), service + " on "), "its device is on")
        check((try? manager.writeText("power " + service + " off")) != nil, "it is asked off")
        until { holds(text(power), service + " off ") }
        until { holds(line(), " powered off ") }
        check(!holds(text(drivers + "/status"), "filled"), "its host is gone")
        check((try? manager.writeText("power \\_SB_.NONE off")) == nil, "a device that isn't one is refused")
        // By its path, once the last transition is done with.
        until { (try? manager.writeText("power \\_SB_.VR00 on")) != nil }
        until { holds(text(power), service + " on ") && holds(line(), " running ") }
        until { holds(text(drivers + "/status"), "filled yes") }
        // The machine stops with this test's end, and this host never answers.
        if var ctl = try? Namespace.process?.open(drivers + "/ctl") { check((try? ctl.writeText("hang")) != nil, "it is told to hang") }
        print("swift: platform passed")
    }
}
