// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// What a board's GPU tests share (GPUFirmware.swift, GPUApp.swift): finding devmgr's Mali, what its driver said of the boot, and the
/// end, where the firmware is halted before the machine is asked to reboot. A reset needn't reset this GPU, so firmware that would not halt
/// has the GPU's power cut first, and if that fails too the machine stays up and says so.
struct BoardGPU {
    let ns: Namespace
    /// The program's lines begin with it.
    let name: String
    /// The driver's name in devmgr's tree, empty where the machine has no Mali.
    private(set) var host = ""
    private(set) var booted = false

    func say(_ line: String) { print(name + ": " + line) }

    static func lines(_ text: String?) -> [String] {
        var out: [String] = []
        for l in (text ?? "").utf8.split(separator: 0x0A) { out.append(String(decoding: l, as: UTF8.self)) }
        return out
    }

    static func starts(_ l: String, _ with: String) -> Bool { l.utf8.starts(with: with.utf8) }

    /// Waits up to 30 s for the driver's status, and says it.
    init(_ ns: Namespace, name: String) {
        self.ns = ns
        self.name = name
        var status: [String] = []
        let deadline = Clock.monotonic() + 30_000_000_000
        while status.isEmpty && Clock.monotonic() < deadline {
            for e in (try? ns.list("/devmgr/drivers")) ?? [] where Self.starts(e.name, "mali-") { host = e.name }
            if !host.isEmpty { status = Self.lines(ns.readText("/devmgr/drivers/" + host + "/status")) }
            if status.isEmpty { sleep(until: Clock.monotonic() + 100_000_000) }
        }
        for l in Self.lines(ns.readText("/devmgr/power")) where !host.isEmpty && Self.starts(l, host) { say("power: " + l) }
        for l in status {
            if l.utf8.elementsEqual("firmware booted".utf8) { booted = true }
            say(l)
        }
        if host.isEmpty { say("no Mali GPU") }
    }

    /// The firmware halted, then the machine asked to reboot; or neither, for good.
    func end() {
        if host.isEmpty || mayReboot() {
            // Long enough to be read on the screen, which goes with the reboot.
            if !host.isEmpty { sleep(until: Clock.monotonic() + 5_000_000_000) }
            var ctl = try? ns.open("/svc/machine/ctl")
            if (try? ctl?.writeText("reboot")) == nil { Process.fail("the reboot was refused") }
            return
        }
        say("NOT REBOOTING: the GPU's firmware may still run, and a reset may not stop it. Turn the board's power off")
        while true { sleep(until: Clock.monotonic() + 60_000_000_000) }
    }

    func mayReboot() -> Bool {
        let tree = "/devmgr/drivers/" + host
        let asked = ns.writeText(tree + "/ctl", "halt\n")
        let said = Self.lines(ns.readText(tree + "/halted")).first ?? "no answer from its driver"
        say((asked ? "halt: " : "halt refused: ") + said)
        let may = Farewell.mayReboot(halted: Self.starts(said, "halted: ")) { powerOff() }
        if may { say("the GPU is stopped: rebooting in 5 s, the power can stay on") }
        return may
    }

    /// devmgr cuts the GPU's power; whether its `power` says so within 10 s.
    func powerOff() -> Bool {
        say("the firmware did not halt: the GPU's power is cut before anything else")
        guard ns.writeText("/devmgr/ctl", "power " + host + " off\n") else {
            say("devmgr refused to cut it")
            return false
        }
        var last = ""
        let deadline = Clock.monotonic() + 10_000_000_000
        while Clock.monotonic() < deadline {
            for l in Self.lines(ns.readText("/devmgr/power")) where Self.starts(l, host + " ") { last = l }
            if Self.starts(last, host + " off") {
                say("power: " + last)
                return true
            }
            sleep(until: Clock.monotonic() + 50_000_000)
        }
        say("the power is not off after 10 s: " + last)
        return false
    }
}
