// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// A board's Mali GPU, with nobody to ask: how devmgr powered it up and what
/// its driver read, every line of both; then the machine is asked to reboot.
/// The image has no firmware for the GPU, so its driver stops once it has
/// identified it, before the first thing it would make the GPU do.
@main
struct GPUProbe {
    static func lines(_ text: String?) -> [String] {
        var out: [String] = []
        for l in (text ?? "").utf8.split(separator: 0x0A) { out.append(String(decoding: l, as: UTF8.self)) }
        return out
    }

    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        print("gpuprobe: a Mali GPU is powered up and read next; if its power-up is wrong the machine stops there, and needs its power cycled")
        var host = "", status: [String] = []
        let deadline = Clock.monotonic() + 20_000_000_000
        while status.isEmpty && Clock.monotonic() < deadline {
            for e in (try? ns.list("/devmgr/drivers")) ?? [] where e.name.utf8.starts(with: "mali-".utf8) { host = e.name }
            if !host.isEmpty { status = lines(ns.readText("/devmgr/drivers/" + host + "/status")) }
            if status.isEmpty { sleep(until: Clock.monotonic() + 100_000_000) }
        }
        for l in lines(ns.readText("/devmgr/power")) { print("gpuprobe: power: " + l) }
        for l in status { print("gpuprobe: " + l) }
        var probed = false
        for l in status where l.utf8.elementsEqual("probed".utf8) { probed = true }
        print(host.isEmpty ? "gpuprobe: no Mali GPU" : probed ? "gpuprobe: the GPU answered" : "gpuprobe: the GPU did not answer")
        var ctl = try? ns.open("/svc/machine/ctl")
        if (try? ctl?.writeText("reboot")) == nil { Process.fail("the reboot was refused") }
    }
}
