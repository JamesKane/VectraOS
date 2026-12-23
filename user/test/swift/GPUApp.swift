// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// `gpuapp APP SECONDS`: a board's test of an app on its Mali GPU. Once the GPU's firmware has booted it has the launcher start APP, waits for its
/// end, or for SECONDS to pass and then ends it, says how it went, and has the firmware halted before it asks for the reboot (BoardGPU.swift).
/// Where there is no Mali the app is started all the same, and says what it finds.
@main
struct GPUApp {
    static func main() {
        guard let ns = Namespace.process else { Process.fail("no namespace") }
        let args = Array(Startup.current.args.dropFirst())
        guard args.count == 2, let seconds = Int64(args[1]) else { Process.fail("usage: gpuapp APP SECONDS") }
        let gpu = BoardGPU(ns, name: "gpuapp")
        if gpu.booted || gpu.host.isEmpty { run(gpu, args[0], seconds) } else { gpu.say("the firmware did not boot: " + args[0] + " is not started") }
        gpu.end()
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
                return gpu.say(app + ": " + now + " after \(took) ms")
            }
            if took >= seconds * 1000 {
                gpu.say(app + ": FAILED: not done in \(seconds) s: it is ended")
                _ = gpu.ns.writeText(ctl, "kill " + app + "\n")
                sleep(until: Clock.monotonic() + 2_000_000_000)
                return gpu.say(app + ": " + Self.state(gpu.ns, app))
            }
            sleep(until: Clock.monotonic() + 100_000_000)
        }
    }

    /// What the launcher's status says of `app` past its name: `exited 0 restarts 0`.
    static func state(_ ns: Namespace, _ app: String) -> String {
        for l in BoardGPU.lines(ns.readText("/svc/launcher/status")) where BoardGPU.starts(l, app + " ") {
            return String(decoding: Array(l.utf8).dropFirst(app.utf8.count + 1), as: UTF8.self)
        }
        return "not in the launcher's status"
    }
}
