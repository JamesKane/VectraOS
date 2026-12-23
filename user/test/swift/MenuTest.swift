// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// `menutest TIMES`: at 100% and at 150%, Deskbar's menu opened and closed TIMES over with the pointer at rest, and as often with it moving, as
/// a hand does, on a desktop nobody touches: the pointer's records are written where its drivers write theirs. At each opening
/// it says what Deskbar's status lists, and which of the rows show nothing in the pixels Radharc composed.
@main
struct MenuTest {
    static func say(_ s: String) { print("menutest: " + s) }

    /// The pointer's records, on one channel, as a driver writes them: a channel that closes lets its button go.
    nonisolated(unsafe) static var mouse: NodeIPC.NodeClient?

    static func pointer(_ ns: Namespace, _ record: String) {
        if mouse == nil { mouse = try? ns.open("/svc/mouse/mousein") }
        if (try? mouse?.writeText(record + "\n")) == nil { say("FAILED: the mouse service doesn't take " + record) }
    }

    /// The pointer to a place on Radharc's screen: as a share of it, since the mouse service's screen is firmware's framebuffer, which may be another size.
    static func place(_ ns: Namespace, _ x: Int, _ y: Int) {
        let screen = numbers(ns, "screen")
        guard screen.count == 2, screen[0] > 0, screen[1] > 0 else { return say("FAILED: Deskbar says no screen") }
        pointer(ns, "a \(((2 * x + 1) << 30) / screen[0]) \(((2 * y + 1) << 30) / screen[1]) 0")
    }

    static func pause(_ ms: Int64) { sleep(until: Clock.monotonic() + ms * 1_000_000) }

    static func within(_ ms: Int64, _ done: () -> Bool) -> Bool {
        let end = Clock.monotonic() + ms * 1_000_000
        while Clock.monotonic() < end {
            if done() { return true }
            pause(20)
        }
        return done()
    }

    static func main() {
        guard let ns = Namespace.process, let times = Startup.current.args.dropFirst().first.flatMap({ Int($0) }), times > 0 else {
            Process.fail("usage: menutest TIMES")
        }
        guard within(30_000, { numbers(ns, "panel").count == 4 }) else { Process.fail("Deskbar says no place for its panel") }
        pause(3000)
        for l in BoardGPU.lines(ns.readText("/svc/windows/status")) where BoardGPU.starts(l, "renderer ") { say("on " + l) }
        var bad = 0
        for scale in ["100", "150"] {
            // The panel is laid out again at the scale: its width follows.
            let before = numbers(ns, "panel")
            guard ns.writeText("/svc/windows/ctl", "scale " + scale) else { Process.fail("Radharc takes no scale") }
            if !within(10_000, { at(ns, scale) && numbers(ns, "panel").count == 4 }) { Process.fail("the scale is not " + scale + "%") }
            _ = within(3000) { numbers(ns, "panel") != before }
            pause(1000)
            let still = run(ns, times, moving: false), moving = run(ns, times, moving: true)
            say("at " + scale + "%: \(still) of \(times) menus without their rows with the pointer at rest, \(moving) of \(times) with it moving")
            for l in BoardGPU.lines(ns.readText("/svc/windows/status")) where BoardGPU.starts(l, "shown ") || BoardGPU.starts(l, "slowest ") { say(l) }
            bad += still + moving
        }
        _ = ns.writeText("/svc/windows/ctl", "scale auto")
        say(bad == 0 ? "passed (\(4 * times) checks)" : "FAILED: \(bad) of \(4 * times) menus")
        Process.exit(code: bad == 0 ? 0 : 1)
    }

    /// Whether Radharc's first output is at `scale` percent.
    static func at(_ ns: Namespace, _ scale: String) -> Bool {
        let want = Array(scale.utf8) + [0x25]
        for l in BoardGPU.lines(ns.readText("/svc/windows/status")) where BoardGPU.starts(l, "output ") {
            for w in l.utf8.split(separator: 0x20) where w.elementsEqual(want) { return true }
            return false
        }
        return false
    }

    /// How many menus of `times` showed rows without pixels, or no rows, a second after the click.
    static func run(_ ns: Namespace, _ times: Int, moving: Bool) -> Int {
        var bad = 0
        for n in 1...times {
            let panel = numbers(ns, "panel")
            guard panel.count == 4 else { continue }
            let x = panel[0] + 40
            place(ns, x, 12)
            pause(50)
            let first = "menu \(n)" + (moving ? " (moving)" : "")
            press(ns, moving: moving)
            let early = look(ns)
            pause(1000)
            let late = look(ns)
            say(first + ": at once: " + early.text + "; after a second: " + late.text)
            if !late.good { bad += 1 }
            if !late.good {
                for l in status(ns) { say("status: " + l) }
                for l in BoardGPU.lines(ns.readText("/svc/windows/status")) { say("radharc: " + l) }
                // The colours down the menu's middle and across it: its ground, black, or the desk behind it.
                if let p = popups(ns).first, p.count == 5, var f = try? ns.open("/svc/windows/pixel"),
                    (try? f.writeText("\(p[1]) \(p[2]) \(p[3]) \(p[4]) 12 12")) != nil, let text = try? f.readText()
                {
                    for l in BoardGPU.lines(text) { say("pixels: " + l) }
                }
            }
            // A click on the same place closes it.
            place(ns, x, 12)
            press(ns, moving: false)
            if !within(3000, { popups(ns).isEmpty }) { say(first + ": FAILED: a second click leaves it open") }
        }
        return bad
    }

    static func press(_ ns: Namespace, moving: Bool) {
        pointer(ns, "m 0 0 1")
        for _ in 0..<(moving ? 8 : 0) {
            pause(8)
            pointer(ns, "m -1 0 1")
        }
        pause(60)
        pointer(ns, "m 0 0 0")
        // Then left, off the panel and over the menu's rows.
        for _ in 0..<(moving ? 30 : 0) {
            pause(8)
            pointer(ns, "m -6 2 0")
        }
        pause(50)
    }

    static func look(_ ns: Namespace) -> (text: String, good: Bool) {
        let s = status(ns)
        var rows = 0, apps = "no apps line", menu = "no menu line", open = "not open"
        for l in s {
            if l.hasPrefix("item ") { rows += 1 }
            if l.hasPrefix("apps ") { apps = l }
            if l.hasPrefix("menu open ") { open = l } else if l.hasPrefix("menu ") { menu = l }
        }
        let empty = emptyRows(ns)
        let drawn = empty.map { "\($0.count) of them without pixels" } ?? "pixels not judged"
        return (apps + ", " + menu + ", " + open + ", \(rows) rows, \(popups(ns).count) popups, " + drawn, rows > 0 && empty?.isEmpty == true)
    }
}
