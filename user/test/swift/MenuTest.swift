// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// `menutest TIMES`: Deskbar's menu opened and closed TIMES over with the pointer at rest, and as often with it moving, as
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
        let still = run(ns, times, moving: false)
        let moving = run(ns, times, moving: true)
        say(still + moving == 0 ? "passed (\(2 * times) checks)" : "FAILED: \(still) of \(times) menus with the pointer at rest and \(moving) of \(times) with it moving")
        Process.exit(code: still + moving == 0 ? 0 : 1)
    }

    /// How many menus of `times` showed rows without pixels, or no rows, a second after the click.
    static func run(_ ns: Namespace, _ times: Int, moving: Bool) -> Int {
        var bad = 0, dumped = false
        for n in 1...times {
            let panel = numbers(ns, "panel")
            guard panel.count == 4 else { continue }
            let x = panel[0] + 40
            // The mouse service holds the pointer inside the screen: to the corner, then from there.
            pointer(ns, "m -20000 -20000 0")
            pointer(ns, "m \(x) 12 0")
            pause(50)
            let first = "menu \(n)" + (moving ? " (moving)" : "")
            press(ns, moving: moving)
            let early = look(ns)
            pause(1000)
            let late = look(ns)
            say(first + ": at once: " + early.text + "; after a second: " + late.text)
            if !late.good { bad += 1 }
            // One good opening of each kind and every bad one: the menu's image where its client, the upload and the texture have it.
            if late.good && !dumped { dump(ns, "good menu \(n)"); dumped = true }
            if !late.good {
                dump(ns, "bad menu \(n)")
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
            pointer(ns, "m -20000 -20000 0")
            pointer(ns, "m \(x) 12 0")
            press(ns, moving: false)
            if !within(3000, { popups(ns).isEmpty }) { say(first + ": FAILED: a second click leaves it open") }
        }
        return bad
    }

    static func dump(_ ns: Namespace, _ what: String) {
        for l in BoardGPU.lines(ns.readText("/svc/windows/popupimage") ?? "Radharc says nothing of its image") { say(what + ": " + l) }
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
