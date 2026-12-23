// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// kbdfs(4) and mouse(4) as an input driver and a program at the console use
/// them, with no driver and nothing else that reads: keys written to
/// /dev/kbin come out of /dev/cons and /dev/kbd, and records written to
/// /dev/mousein out of /dev/mouse (kernel-athanor/programs-started.cmake's
/// inputtest).
@main
struct InputTest {
    static func main() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        keys(ns)
        pointer(ns)
        print("swift: input passed")
    }

    static func open(_ ns: Namespace, _ path: String) -> NodeIPC.NodeClient {
        do throws(NamespaceError) { return try ns.open(path) } catch { Process.fail("inputtest: \(path): \(error.text)") }
    }

    /// HID usages, each pressed and let go: kbin's records.
    static func typed(_ usages: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        for u in usages { out += [u, 1, u, 0] }
        return out
    }

    static func keys(_ ns: Namespace) {
        var kbin = open(ns, "/dev/kbin"), cons = open(ns, "/dev/cons")
        // h, x, Backspace, i and Enter, in two writes: a line, once it is whole.
        check((try? kbin.write(offset: 0, typed([0x0B, 0x1B, 0x2A]))) != nil, "keys are written to kbin")
        check((try? kbin.write(offset: 0, typed([0x0C, 0x28]))) != nil, "and more")
        check((try? cons.read(offset: 0, max: 64)) == Array("hi\n".utf8), "cons reads them as a line, edited")
        // kbd: what is held (k, K) and what was typed (c).
        var kbd = open(ns, "/dev/kbd")
        check((try? kbin.write(offset: 0, typed([0x04]))) != nil, "a key while kbd is open")
        let wanted = Array("ka\0ca\0K\0".utf8)
        var got: [UInt8] = []
        while got.count < wanted.count, let more = try? kbd.read(offset: 0, max: 64), !more.isEmpty { got += more }
        check(got == wanted, "kbd says it held, typed and let go")
        _ = consume kbd
        _ = consume cons
        _ = consume kbin
    }

    /// A message's x, y and buttons: `m` and four fields of eleven and a blank.
    static func fields(_ message: [UInt8]?) -> [Int] {
        guard let m = message, m.count == 49, m[0] == UInt8(ascii: "m") else { return [] }
        var out: [Int] = []
        for i in 0..<3 {
            var value = 0
            for b in m[(1 + 12 * i)..<(12 + 12 * i)] where b != 0x20 {
                guard b >= 0x30, b <= 0x39 else { return [] }
                value = value * 10 + Int(b) - 0x30
            }
            out.append(value)
        }
        return out
    }

    /// What mouse says after `record` is written to mousein.
    static func moved(_ mousein: inout NodeIPC.NodeClient, _ mouse: inout NodeIPC.NodeClient, _ record: String) -> [Int] {
        check((try? mousein.writeText(record)) != nil, "a record is written to mousein")
        return fields(try? mouse.read(offset: 0, max: 64))
    }

    static func pointer(_ ns: Namespace) {
        var mousein = open(ns, "/dev/mousein"), mouse = open(ns, "/dev/mouse")
        let start = fields(try? mousein.read(offset: 0, max: 64))
        check(start.count == 3, "mousein says where the pointer is, without waiting")
        check(moved(&mousein, &mouse, "m 3 2 0\n") == [start[0] + 3, start[1] + 2, 0], "mouse says it moved")
        check(moved(&mousein, &mouse, "A 40 30 1\n") == [40, 30, 1], "a place, and a button pressed")
        check(moved(&mousein, &mouse, "A 40 30 0\n") == [40, 30, 0], "and let go")
        // The wheel's notch: pressed and let go by one record.
        check(moved(&mousein, &mouse, "m 0 0 8\n") == [40, 30, 8], "a notch of the wheel")
        check(fields(try? mouse.read(offset: 0, max: 64)) == [40, 30, 0], "is over at once")
        check((try? mousein.writeText("nonsense\n")) == nil, "a record it can't read is refused")
        _ = consume mouse
        _ = consume mousein
    }
}
