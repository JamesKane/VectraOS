// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import IPC
import Node
import Sys

/// time(4) in two services of this program: `clock`, in a clock driver's
/// place, whose clock stands still; and the test, a program that reads the
/// machine's clock while the time service sets it.
@main
struct TimeTest {
    static let first = "2031-02-03T04:05:06Z", second = "2028-02-29T23:59:58Z", refused = "2099-01-01T00:00:00Z"

    static func main() {
        let args = Startup.current.args
        if args.count > 1, same(args[1], "clock") { serve() }
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        while !starts(status(ns), "set from /mnt/devmgr/dev/rtc0/rtc \(first) utc ") { sleep(until: Clock.monotonic() + 20_000_000) }
        check(isNow(first), "the clock is the driver's, for a program that was running")
        check(ns.writeText("/svc/time/ctl", "set \(second)\n"), "it is set by hand")
        check(same(ns.readText("/mnt/clock/dev/rtc0/rtc") ?? "", second + "\n"), "and the driver's with it")
        check(isNow(second), "back three years, at once")
        check(starts(status(ns), "set from /mnt/devmgr/dev/rtc0/rtc \(second) utc "), "status says so")
        for bad in ["set 2027-02-29T00:00:00Z", "set 1970-01-01T00:00:00Z", "set", "set \(first) \(first)", "stop \(first)", "set \(refused)"] {
            check(!ns.writeText("/svc/time/ctl", bad + "\n"), "no date, no command, or one the driver refuses")
        }
        check(isNow(second), "which leave the clock alone")
        print("swift: time service passed")
    }

    static func status(_ ns: Namespace) -> String { ns.readText("/svc/time/status") ?? "" }

    /// Whether the clock went to `date` during this test: at it or later, and before the boot's limit after it.
    static func isNow(_ date: String) -> Bool {
        guard let utc = RTC.unixNanoseconds(text: date) else { return false }
        let now = Clock.realtime()
        return now >= utc && now < utc + 3600 * 1_000_000_000
    }

    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
    static func starts(_ a: String, _ b: String) -> Bool { a.utf8.starts(with: b.utf8) }

    final class Held: @unchecked Sendable { var date = TimeTest.first }

    static func serve() -> Never {
        do throws(Status) {
            guard let export = Startup.current.export() else { throw .badHandle }
            let dispatcher = try IPCDispatcher()
            let tree = NodeTree(dispatcher: dispatcher)
            let held = Held()
            tree.text("dev/rtc0/rtc", read: { held.date + "\n" }, write: { (text: String) throws(NodeError) in
                let date = String(decoding: text.utf8.filter { $0 != 0x0A }, as: UTF8.self)
                if same(date, refused) { throw .invalid }
                held.date = date
            })
            try tree.serve(export)
            dispatcher.run()
        } catch { Process.fail("can't serve") }
        Process.fail("ended")
    }
}
