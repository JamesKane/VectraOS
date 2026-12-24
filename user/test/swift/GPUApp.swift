// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// `gpuapp APP SECONDS [APP SECONDS...]`: a board's test of apps on its Mali GPU, one after another. Once the GPU's firmware has booted it has the launcher start each APP, waits for its
/// end, or for SECONDS to pass and then ends it, says how it went, and at last has the firmware halted before it asks for the reboot (BoardGPU.swift).
/// Where there is no Mali the app is started all the same, and says what it finds.
@main
struct GPUApp {
    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        let args = Array(Startup.current.args.dropFirst())
        guard args.count >= 2, args.count % 2 == 0 else { Process.fail("usage: gpuapp APP SECONDS [APP SECONDS...]") }
        let gpu = BoardGPU(ns, name: "gpuapp")
        for i in stride(from: 0, to: args.count, by: 2) {
            guard let seconds = Int64(args[i + 1]) else { Process.fail("no number of seconds: " + args[i + 1]) }
            desktop(gpu)
            if gpu.booted || gpu.host.isEmpty { run(gpu, args[i], seconds) } else { gpu.say("the firmware did not boot: " + args[i] + " is not started") }
        }
        display(gpu)
        gpu.end()
    }

    /// What the display engines' and their transmitters' drivers say, for the console: the mode set, its steps, the link.
    static func display(_ gpu: BoardGPU) {
        for e in (try? gpu.ns.list("/devmgr/drivers")) ?? [] where BoardGPU.starts(e.name, "linlon-") || BoardGPU.starts(e.name, "dptx-") {
            for l in BoardGPU.lines(gpu.ns.readText("/devmgr/drivers/" + e.name + "/status")) { gpu.say(e.name + ": " + l) }
        }
    }

    /// Before each app: says whether the services a desktop to be used needs are running, waiting up to 30 s for them, so that none opens its first window
    /// while an app counts Radharc's. An image without them has no desktop to wait for.
    static func desktop(_ gpu: BoardGPU) {
        let wanted = ["deskbar", "terminal", "notices"]
        if !wanted.contains(where: { !BoardGPU.starts(state(gpu.ns, $0), "not in ") }) { return }
        let deadline = Clock.monotonic() + 30_000_000_000
        while true {
            var missing = ""
            for w in wanted where !BoardGPU.starts(state(gpu.ns, w), "running") { missing += " " + w + " (" + state(gpu.ns, w) + ")" }
            if missing.isEmpty { return gpu.say("desktop: deskbar, terminal and notices run") }
            if Clock.monotonic() >= deadline { return gpu.say("desktop: FAILED: not running:" + missing) }
            sleep(until: Clock.monotonic() + 100_000_000)
        }
    }

    static func run(_ gpu: BoardGPU, _ app: String, _ seconds: Int64) {
        let ctl = "/svc/launcher/ctl"
        guard gpu.ns.writeText(ctl, "start " + app + "\n") else { return gpu.say(app + ": FAILED: the launcher does not start it") }
        gpu.say(app + " is started")
        let start = Clock.monotonic()
        while true {
            let now = Self.state(gpu.ns, app)
            let took = (Clock.monotonic() - start) / 1_000_000
            if BoardGPU.starts(now, "exited ") || BoardGPU.starts(now, "failed ") || BoardGPU.starts(now, "not in ") {
                gpu.say(app + ": " + now + " after \(took) ms")
                if !BoardGPU.starts(now, "exited 0") { driver(gpu) }
                return
            }
            if took >= seconds * 1000 {
                gpu.say(app + ": FAILED: not done in \(seconds) s: it is ended")
                driver(gpu)
                _ = gpu.ns.writeText(ctl, "kill " + app + "\n")
                sleep(until: Clock.monotonic() + 2_000_000_000)
                return gpu.say(app + ": " + Self.state(gpu.ns, app))
            }
            sleep(until: Clock.monotonic() + 100_000_000)
        }
    }

    /// What the GPU's driver says once an app has failed: its groups, its events and the firmware's last requests.
    static func driver(_ gpu: BoardGPU) {
        guard !gpu.host.isEmpty else { return }
        for l in BoardGPU.lines(gpu.ns.readText("/devmgr/drivers/" + gpu.host + "/status")) { gpu.say("driver: " + l) }
    }

    /// What the launcher's status says of `app` past its name: `exited 0 restarts 0`.
    static func state(_ ns: Namespace, _ app: String) -> String {
        for l in BoardGPU.lines(ns.readText("/svc/launcher/status")) where BoardGPU.starts(l, app + " ") {
            return String(decoding: Array(l.utf8).dropFirst(app.utf8.count + 1), as: UTF8.self)
        }
        return "not in the launcher's status"
    }
}
