// SPDX-License-Identifier: BSD-3-Clause

import IPC
import Node
import Radharc
import Sys

/// `marktest APP CLOSED`: two apps that draw in a window, started one after the other. APP must have its window, have Radharc show images of its,
/// and end with 0 by itself. CLOSED, the same program drawing without an end, must end once its window is asked to close, as Deskbar and the
/// close box ask. What they drew and how fast isn't judged.
@main
struct MarkTest {
    nonisolated(unsafe) static var name = ""
    nonisolated(unsafe) static var checks = 0

    static func check(_ ok: Bool, _ what: String) {
        guard ok else { Process.fail("FAILED: " + what) }
        checks += 1
        print(name + ": ok: " + what)
    }

    static func within(_ seconds: Int64, _ done: () -> Bool) -> Bool {
        let end = Clock.monotonic() + seconds * 1_000_000_000
        while Clock.monotonic() < end {
            if done() { return true }
            sleep(until: Clock.monotonic() + 50_000_000)
        }
        return done()
    }

    /// The images Radharc has taken from windows, sampled where they lie or uploaded: `images imported 3 uploaded 8` of its status.
    static func images(_ ns: Namespace) -> Int {
        for l in BoardGPU.lines(ns.readText("/svc/windows/status")) where BoardGPU.starts(l, "images imported ") {
            var sum = 0
            for w in l.utf8.split(separator: 0x20).prefix(5) { sum += Int(String(decoding: w, as: UTF8.self)) ?? 0 }
            return sum
        }
        return 0
    }

    /// What the launcher's status says of `app` past its name: `exited 0 restarts 0`.
    static func state(_ ns: Namespace, _ app: String) -> String {
        for l in BoardGPU.lines(ns.readText("/svc/launcher/status")) where BoardGPU.starts(l, app + " ") {
            return String(decoding: Array(l.utf8).dropFirst(app.utf8.count + 1), as: UTF8.self)
        }
        return "not in the launcher's status"
    }

    /// Whether it ran and is over: the launcher says `stopped` until it has started it.
    static func ended(_ ns: Namespace, _ app: String) -> Bool {
        let how = state(ns, app)
        return BoardGPU.starts(how, "exited ") || BoardGPU.starts(how, "failed ")
    }

    static func main() {
        let args = Array(Startup.current.args.dropFirst())
        guard let ns = Namespace.process, args.count == 2, let ch = try? ns.connect("/svc/windows/windows") else {
            Process.fail("usage: marktest APP CLOSED, with Radharc's windows")
        }
        var windows = RadharcIPC.WindowsClient(channel: ch)
        // Both are titled as the program is, which APP is named for.
        func window() -> UInt32? {
            for e in (try? windows.entries()) ?? [] where e.title.utf8.elementsEqual(args[0].utf8) { return e.id }
            return nil
        }
        name = args[0] + "-test"
        for l in BoardGPU.lines(ns.readText("/svc/windows/status")) where BoardGPU.starts(l, "renderer ") { print(name + ": Radharc: " + l) }
        for app in args {
            check(within(10) { window() == nil }, "no window of its is open before " + app)
            let before = images(ns)
            check(ns.writeText("/svc/launcher/ctl", "start " + app + "\n"), app + " is started")
            var id: UInt32?
            _ = within(60) {
                id = window()
                return id != nil || ended(ns, app)
            }
            guard let id else { Process.fail("FAILED: " + app + " has no window: " + state(ns, app)) }
            check(within(60) { images(ns) >= before + 10 || ended(ns, app) } && images(ns) >= before + 10, "Radharc shows the frames of " + app)
            if app.utf8.elementsEqual(args[1].utf8) {
                check(!ended(ns, app), app + " draws on")
                check((try? windows.close(id: id)) != nil, app + " is asked to close its window")
            }
            check(within(60) { ended(ns, app) }, app + " has ended")
            let how = state(ns, app)
            check(BoardGPU.starts(how, "exited 0 "), app + " ended with 0: " + how)
        }
        print(name + ": passed (\(checks) checks)")
    }
}
